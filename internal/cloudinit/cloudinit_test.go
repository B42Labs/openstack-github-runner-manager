// SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
// SPDX-License-Identifier: BUSL-1.1

package cloudinit_test

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"io"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/b42labs/openstack-github-runner-manager/internal/cloudinit"
)

func goodParams() cloudinit.Params {
	return cloudinit.Params{
		RepoURL:                "https://github.com/acme/example",
		Token:                  "TOKEN-A",
		RunnerName:             "ogrm-acme-001",
		InstallScript:          []byte("#!/usr/bin/env bash\necho hi\n"),
		DiskGuard:              true,
		DiskGuardThreshold:     80,
		DiskGuardInterval:      15 * time.Minute,
		DiskGuardBuildCacheMax: 20,
	}
}

func TestRenderProducesCloudConfigHeader(t *testing.T) {
	out, err := cloudinit.Render(goodParams())
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	if !strings.HasPrefix(string(out), "#cloud-config\n") {
		t.Fatalf("user-data must start with the #cloud-config header, got:\n%s", out)
	}
}

func TestRenderUpgradesPackages(t *testing.T) {
	out, _ := cloudinit.Render(goodParams())
	s := string(out)
	for _, want := range []string{"package_update: true", "package_upgrade: true"} {
		if !strings.Contains(s, want) {
			t.Errorf("user-data missing %q", want)
		}
	}
}

func TestRenderRebootsAtTheEnd(t *testing.T) {
	out, _ := cloudinit.Render(goodParams())
	s := string(out)
	if !strings.Contains(s, "power_state:") || !strings.Contains(s, "mode: reboot") {
		t.Errorf("user-data must end the instance with a reboot, got:\n%s", s)
	}
}

func TestRenderEmbedsInstallScriptVerbatim(t *testing.T) {
	p := goodParams()
	out, _ := cloudinit.Render(p)
	if got := fileContent(t, string(out), "/opt/ogrm/install.sh"); got != string(p.InstallScript) {
		t.Fatalf("embedded script does not round-trip to the original, got:\n%s", got)
	}
}

// Every file is gzipped before it is base64-encoded, the form cloud-init calls
// gz+b64: nova caps the user-data at 65535 bytes of base64, which install.sh
// alone would exceed otherwise.
func TestRenderGzipsEveryFile(t *testing.T) {
	out, _ := cloudinit.Render(goodParams())
	doc := string(out)
	if n, gz := strings.Count(doc, "  - path: "), strings.Count(doc, "    encoding: gz+b64\n"); n == 0 || gz != n {
		t.Fatalf("%d of %d write_files entries are gz+b64; want all, got:\n%s", gz, n, doc)
	}
	if strings.Contains(doc, "encoding: b64\n") {
		t.Errorf("no entry may be plain b64 any more")
	}
}

// nova rejects a server whose user-data exceeds 65535 bytes of base64, and the
// client base64-encodes the whole document once more. Render the real
// install.sh, so a growing installer fails here rather than at the first
// create.
func TestRenderWithTheRealInstallScriptFitsNova(t *testing.T) {
	script, err := os.ReadFile("../../install.sh")
	if err != nil {
		t.Fatalf("read install.sh: %v", err)
	}
	p := goodParams()
	p.InstallScript = script
	out, err := cloudinit.Render(p)
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	const novaLimit = 65535
	n := base64.StdEncoding.EncodedLen(len(out))
	t.Logf("user-data: %d bytes of base64 (nova accepts %d)", n, novaLimit)
	if n > novaLimit {
		t.Errorf("the user-data is %d bytes of base64; nova accepts at most %d", n, novaLimit)
	}
}

// The renderer must be a pure function of its input: the same instance renders
// the same document, so a gzip header must not carry a time stamp.
func TestRenderIsDeterministic(t *testing.T) {
	a, _ := cloudinit.Render(goodParams())
	b, _ := cloudinit.Render(goodParams())
	if string(a) != string(b) {
		t.Fatalf("two renders of the same params differ")
	}
}

func TestRenderInjectsRepoTokenAndName(t *testing.T) {
	p := goodParams()
	out, _ := cloudinit.Render(p)
	env := extractEnv(t, string(out))
	for _, want := range []string{
		"RUNNER_URL='https://github.com/acme/example'",
		"RUNNER_TOKEN='TOKEN-A'",
		"RUNNER_NAME='ogrm-acme-001'",
	} {
		if !strings.Contains(env, want) {
			t.Errorf("env file missing line %q; env was:\n%s", want, env)
		}
	}
	if strings.Contains(env, "RUNNER_LABELS") {
		t.Errorf("env should omit RUNNER_LABELS when no labels are set, got:\n%s", env)
	}
}

func TestRenderIncludesLabelsWhenSet(t *testing.T) {
	p := goodParams()
	p.Labels = "self-hosted,linux,kind"
	out, _ := cloudinit.Render(p)
	env := extractEnv(t, string(out))
	if !strings.Contains(env, "RUNNER_LABELS='self-hosted,linux,kind'") {
		t.Errorf("env file missing RUNNER_LABELS line, got:\n%s", env)
	}
}

func TestRenderEscapesSingleQuotesInSecrets(t *testing.T) {
	p := goodParams()
	p.Token = "tok'en"
	out, _ := cloudinit.Render(p)
	env := extractEnv(t, string(out))
	// The classic '\'' idiom must appear so sourcing the file is safe.
	if !strings.Contains(env, `RUNNER_TOKEN='tok'\''en'`) {
		t.Errorf("single quote in token was not escaped, got:\n%s", env)
	}
}

func TestRenderPassesDiskGuardSettings(t *testing.T) {
	p := goodParams()
	p.DiskGuardThreshold = 70
	p.DiskGuardInterval = 20 * time.Minute
	p.DiskGuardBuildCacheMax = 35
	out, err := cloudinit.Render(p)
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	env := extractEnv(t, string(out))
	for _, want := range []string{
		"DISK_GUARD_ENABLED='true'",
		"DISK_GUARD_THRESHOLD='70'",
		// Seconds, not Go's "20m0s": the value lands in OnUnitActiveSec.
		"DISK_GUARD_INTERVAL='1200'",
		"DISK_GUARD_BUILD_CACHE_MAX='35'",
	} {
		if !strings.Contains(env, want) {
			t.Errorf("env file missing line %q; env was:\n%s", want, env)
		}
	}
}

// A disabled guard must be stated explicitly, because install.sh defaults it
// to on: an omitted variable would silently install the guard anyway.
func TestRenderDisablesDiskGuardExplicitly(t *testing.T) {
	p := goodParams()
	p.DiskGuard = false
	out, err := cloudinit.Render(p)
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	env := extractEnv(t, string(out))
	if !strings.Contains(env, "DISK_GUARD_ENABLED='false'") {
		t.Errorf("env file must switch the guard off explicitly, got:\n%s", env)
	}
	if strings.Contains(env, "DISK_GUARD_THRESHOLD") || strings.Contains(env, "DISK_GUARD_INTERVAL") {
		t.Errorf("a disabled guard needs no threshold or interval, got:\n%s", env)
	}
}

// The knobs are validated here rather than on the instance, where install.sh
// would reject them mid-boot with nobody watching.
func TestRenderRejectsImpossibleDiskGuardSettings(t *testing.T) {
	cases := map[string]func(*cloudinit.Params){
		"threshold zero":     func(p *cloudinit.Params) { p.DiskGuardThreshold = 0 },
		"threshold negative": func(p *cloudinit.Params) { p.DiskGuardThreshold = -1 },
		"threshold full":     func(p *cloudinit.Params) { p.DiskGuardThreshold = 100 },
		"interval too short": func(p *cloudinit.Params) { p.DiskGuardInterval = 30 * time.Second },
		"build cache zero":   func(p *cloudinit.Params) { p.DiskGuardBuildCacheMax = 0 },
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			p := goodParams()
			mutate(&p)
			if _, err := cloudinit.Render(p); err == nil {
				t.Fatalf("Render accepted params with %s", name)
			}
		})
	}
}

// With the guard off, its knobs are ignored rather than rejected — nothing on
// the instance reads them.
func TestRenderIgnoresDiskGuardSettingsWhenDisabled(t *testing.T) {
	p := goodParams()
	p.DiskGuard = false
	p.DiskGuardThreshold = 0
	p.DiskGuardInterval = 0
	p.DiskGuardBuildCacheMax = 0
	if _, err := cloudinit.Render(p); err != nil {
		t.Fatalf("Render: %v", err)
	}
}

func TestRenderRequiresFields(t *testing.T) {
	cases := map[string]func(*cloudinit.Params){
		"no repo":   func(p *cloudinit.Params) { p.RepoURL = "" },
		"no token":  func(p *cloudinit.Params) { p.Token = "" },
		"no name":   func(p *cloudinit.Params) { p.RunnerName = "" },
		"no script": func(p *cloudinit.Params) { p.InstallScript = nil },
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			p := goodParams()
			mutate(&p)
			if _, err := cloudinit.Render(p); err == nil {
				t.Fatalf("Render accepted params with %s", name)
			}
		})
	}
}

// extractEnv returns the runner's env file out of the rendered document.
func extractEnv(t *testing.T, doc string) string {
	t.Helper()
	return fileContent(t, doc, "/opt/ogrm/runner.env")
}

// files decodes every write_files entry of the rendered document, keyed by
// path, and records each one's permissions under "<path>#perm".
func files(t *testing.T, doc string) map[string]string {
	t.Helper()
	out := map[string]string{}
	var path string
	for _, line := range strings.Split(doc, "\n") {
		line = strings.TrimSpace(line)
		if after, ok := strings.CutPrefix(line, "- path: "); ok {
			path = after
		}
		if after, ok := strings.CutPrefix(line, "permissions: "); ok {
			out[path+"#perm"] = strings.Trim(after, "'")
		}
		after, ok := strings.CutPrefix(line, "content: ")
		if !ok {
			continue
		}
		raw, err := base64.StdEncoding.DecodeString(after)
		if err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
		zr, err := gzip.NewReader(bytes.NewReader(raw))
		if err != nil {
			t.Fatalf("gunzip %s: %v", path, err)
		}
		content, err := io.ReadAll(zr)
		if err != nil {
			t.Fatalf("gunzip %s: %v", path, err)
		}
		out[path] = string(content)
	}
	return out
}

// fileContent returns the decoded content of one write_files entry.
func fileContent(t *testing.T, doc, path string) string {
	t.Helper()
	content, ok := files(t, doc)[path]
	if !ok {
		t.Fatalf("the document writes no %s", path)
	}
	return content
}
