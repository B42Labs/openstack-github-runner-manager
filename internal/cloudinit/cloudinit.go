// SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
// SPDX-License-Identifier: BUSL-1.1

// Package cloudinit renders the per-instance user-data that bootstraps a
// freshly booted Ubuntu VM into a self-hosted GitHub Actions runner.
//
// The rendered document is a #cloud-config that, in cloud-init's fixed
// module order:
//
//  1. updates and upgrades every apt package (package_update / package_upgrade),
//  2. writes the embedded install.sh and a root-only env file holding the
//     repository URL, the registration token, the runner name, and the disk
//     guard settings, and, when plexd is wanted, install-plexd.sh, its env
//     file, the bootstrap token, and the control plane's CA,
//  3. runs install-plexd.sh, when plexd is wanted, and then install.sh with
//     their values exported (runcmd), and
//  4. reboots the instance so the upgraded kernel and the freshly installed
//     runner service come up clean (power_state).
//
// Every file is gzipped and base64-encoded into the document, so neither the
// shell quoting in the scripts nor any token character can collide with YAML
// syntax.
package cloudinit

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// scriptPath and envPath are where the document drops the installer and its
// environment on the instance. They live under /opt so they survive the
// post-install reboot for debugging.
const (
	scriptPath = "/opt/ogrm/install.sh"
	envPath    = "/opt/ogrm/runner.env"
)

// Params is the per-instance input to Render. RepoURL and InstallScript are
// identical across a fleet; Token and RunnerName differ per instance.
type Params struct {
	RepoURL       string
	Token         string
	RunnerName    string
	Labels        string // optional; empty falls back to install.sh's own default
	InstallScript []byte

	// DiskGuard turns install.sh's disk guard on: a capped journal, a reclaim
	// pass hooked into every job, and a timer as the safety net. Threshold
	// (percent used), Interval, and BuildCacheMax (GB) shape it and are only
	// read when DiskGuard is true.
	DiskGuard              bool
	DiskGuardThreshold     int
	DiskGuardInterval      time.Duration
	DiskGuardBuildCacheMax int

	// Plexd, when set, installs the plexd agent ahead of the runner and enrols
	// the instance as a Node of a plexsphere Project. Nil installs none.
	Plexd *Plexd
}

// Render returns the user-data document for one instance. It returns an
// error only when a required field is missing, so callers can treat a
// successful return as a ready-to-submit blob.
func Render(p Params) ([]byte, error) {
	if p.RepoURL == "" {
		return nil, fmt.Errorf("cloudinit: repository URL is required")
	}
	if p.Token == "" {
		return nil, fmt.Errorf("cloudinit: token is required")
	}
	if p.RunnerName == "" {
		return nil, fmt.Errorf("cloudinit: runner name is required")
	}
	if len(p.InstallScript) == 0 {
		return nil, fmt.Errorf("cloudinit: install script is empty")
	}
	// install.sh rejects an out-of-range value too, but there it fails on the
	// instance, mid-boot, where nobody is watching. Catch it here instead.
	if p.DiskGuard {
		if p.DiskGuardThreshold < 1 || p.DiskGuardThreshold > 99 {
			return nil, fmt.Errorf("cloudinit: disk guard threshold %d%% out of range (must be 1..99)", p.DiskGuardThreshold)
		}
		if p.DiskGuardInterval < time.Minute {
			return nil, fmt.Errorf("cloudinit: disk guard interval %s is too short (must be >= 1m)", p.DiskGuardInterval)
		}
		if p.DiskGuardBuildCacheMax < 1 {
			return nil, fmt.Errorf("cloudinit: disk guard build cache limit %d GB is too small (must be >= 1)", p.DiskGuardBuildCacheMax)
		}
	}
	if p.Plexd != nil {
		if err := checkPlexd(p.Plexd); err != nil {
			return nil, err
		}
	}

	var b strings.Builder
	b.WriteString("#cloud-config\n")
	// Refresh and upgrade every package before anything else runs. cloud-init
	// executes these in the config stage, strictly before runcmd, so the
	// installer always sees an up-to-date base image.
	b.WriteString("package_update: true\n")
	b.WriteString("package_upgrade: true\n")
	b.WriteString("write_files:\n")
	writeFile(&b, scriptPath, "0755", p.InstallScript)
	writeFile(&b, envPath, "0600", []byte(renderEnv(p)))
	if p.Plexd != nil {
		writeFile(&b, plexdScriptPath, "0755", plexdInstallScript)
		writeFile(&b, plexdEnvPath, "0600", []byte(renderPlexdEnv(p.Plexd, p.RunnerName)))
		writeFile(&b, plexdTokenPath, "0600", []byte(strings.TrimSpace(p.Plexd.Token)+"\n"))
		if len(p.Plexd.CABundle) > 0 {
			writeFile(&b, plexdCAPath, "0644", p.Plexd.CABundle)
		}
	}
	// Source each env file and run its installer. Splitting the env into its
	// own file keeps secrets out of the (process-listed) runcmd line and
	// dodges any shell-quoting hazard in the inline command. cloud-init runs
	// every runcmd entry even when an earlier one fails.
	//
	// DECISION: plexd goes in first. The alternative, after install.sh, would
	// let the runner come up a few minutes sooner, but install.sh is the long
	// and fragile part of the build: with plexd first the instance can be
	// reached while the runner is being installed, and when its install fails,
	// which is when an operator needs to look at it.
	b.WriteString("runcmd:\n")
	if p.Plexd != nil {
		writeRunCmd(&b, plexdEnvPath, plexdScriptPath)
	}
	writeRunCmd(&b, envPath, scriptPath)
	// Reboot once the installer has registered the runner service so the
	// upgraded kernel is active and the systemd unit comes up on a clean boot.
	b.WriteString("power_state:\n")
	b.WriteString("  mode: reboot\n")
	b.WriteString("  condition: true\n")
	b.WriteString("  message: Rebooting after GitHub Actions runner provisioning\n")

	return []byte(b.String()), nil
}

// renderEnv builds the shell-sourced env file. Values are single-quoted and
// any embedded single quote is escaped, so a token or URL can carry shell
// metacharacters without breaking the `. runner.env` that sources it.
func renderEnv(p Params) string {
	var b strings.Builder
	b.WriteString("RUNNER_URL=" + shellSingleQuote(p.RepoURL) + "\n")
	b.WriteString("RUNNER_TOKEN=" + shellSingleQuote(p.Token) + "\n")
	b.WriteString("RUNNER_NAME=" + shellSingleQuote(p.RunnerName) + "\n")
	if p.Labels != "" {
		b.WriteString("RUNNER_LABELS=" + shellSingleQuote(p.Labels) + "\n")
	}
	// Always written, in both states: install.sh defaults the guard to on, so
	// an omitted variable and a disabled guard would look the same.
	b.WriteString("DISK_GUARD_ENABLED=" + shellSingleQuote(strconv.FormatBool(p.DiskGuard)) + "\n")
	if p.DiskGuard {
		b.WriteString("DISK_GUARD_THRESHOLD=" + shellSingleQuote(strconv.Itoa(p.DiskGuardThreshold)) + "\n")
		// Seconds, because the value lands in the timer's OnUnitActiveSec,
		// where a bare integer is unambiguously seconds — unlike Go's "15m0s".
		b.WriteString("DISK_GUARD_INTERVAL=" + shellSingleQuote(strconv.Itoa(int(p.DiskGuardInterval.Seconds()))) + "\n")
		b.WriteString("DISK_GUARD_BUILD_CACHE_MAX=" + shellSingleQuote(strconv.Itoa(p.DiskGuardBuildCacheMax)) + "\n")
	}
	return b.String()
}

// writeRunCmd appends the runcmd entry that sources envFile and runs script.
func writeRunCmd(b *strings.Builder, envFile, script string) {
	fmt.Fprintf(b, "  - [ bash, -c, \"set -a && . %s && set +a && bash %s\" ]\n", envFile, script)
}

// writeFile appends a single gzipped, base64-encoded write_files entry.
//
// DECISION: the content is gzipped before it is base64-encoded. The
// alternative, base64 alone, is what this renderer did before, but nova caps
// the user-data it accepts at 65535 bytes of base64, and the client encodes the
// whole document once more: install.sh alone, base64-encoded twice, comes to
// about 74 KB. Gzipped, the whole document with plexd and a CA bundle comes to
// about 34 KB. cloud-init has decoded gz+b64 in write_files since its early
// releases.
func writeFile(b *strings.Builder, path, perms string, content []byte) {
	fmt.Fprintf(b, "  - path: %s\n", path)
	b.WriteString("    owner: root:root\n")
	fmt.Fprintf(b, "    permissions: '%s'\n", perms)
	b.WriteString("    encoding: gz+b64\n")
	fmt.Fprintf(b, "    content: %s\n", gzipB64(content))
}

// gzipB64 gzips content and base64-encodes the result. The gzip header carries
// no name and no time, so the same content always renders the same document.
func gzipB64(content []byte) string {
	var buf bytes.Buffer
	zw, _ := gzip.NewWriterLevel(&buf, gzip.BestCompression)
	// Writes to a bytes.Buffer do not fail, so neither does the gzip stream.
	_, _ = zw.Write(content)
	_ = zw.Close()
	return base64.StdEncoding.EncodeToString(buf.Bytes())
}

// shellSingleQuote wraps s in single quotes, escaping any single quote using
// the classic '\” idiom so the result is safe to source from /bin/sh.
func shellSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}
