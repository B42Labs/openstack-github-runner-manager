// SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
// SPDX-License-Identifier: BUSL-1.1

package cloudinit

import (
	_ "embed"
	"fmt"
	"strings"
)

// plexdInstallScript installs plexd on the instance and enrols it into a
// plexsphere Project. It is embedded here rather than passed in like
// install.sh: it has no use outside the cloud-init document this package
// renders.
//
//go:embed install-plexd.sh
var plexdInstallScript []byte

// Where the document drops the plexd installer, its environment, the bootstrap
// token, and the control plane's CA on the instance. The token path is the one
// plexd reads by default; the CA path is in the directory update-ca-certificates
// collects from.
const (
	plexdScriptPath = "/opt/ogrm/install-plexd.sh"
	plexdEnvPath    = "/opt/ogrm/plexd.env"
	plexdTokenPath  = "/etc/plexd/bootstrap-token"
	plexdCAPath     = "/usr/local/share/ca-certificates/ogrm-plexd.crt"
)

// plexdHandleSuffixLen is how many characters of the instance id the Resource
// handle carries.
const plexdHandleSuffixLen = 8

// Plexd is the per-fleet input that installs the plexd agent on an instance and
// enrols the instance as a Node of a plexsphere Project. The config package
// validates it; Render only checks that it is complete.
type Plexd struct {
	// APIURL is the base URL of the plexsphere control plane.
	APIURL string

	// DownloadURL is the base the instance fetches checksums.sha256 and
	// linux-<arch> from; plexsphere serves it at <APIURL>/downloads/plexd.
	DownloadURL string

	// ProjectID is the UUID of the Project the instance enrols into.
	ProjectID string

	// Token is the bootstrap token the instance registers with. It is written
	// to a root-only file of its own and never into an env file or a command
	// line.
	Token string

	// CABundle holds PEM certificates the instance adds to its system trust
	// store before it talks to the control plane. Empty adds none.
	CABundle []byte
}

// PlexdHandle returns the Resource handle the instance with the given name and
// instance id enrols under: the name, a hyphen, and the first eight letters and
// digits of the id, lowercased. For a nova server UUID that is the first group
// of the UUID. It returns "" for an id that has fewer than eight of them.
//
// install-plexd.sh derives the handle on the instance, from the instance id
// cloud-init recorded; this function is how ogrm prints the same handle after
// a create. The two must agree.
func PlexdHandle(name, instanceID string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(instanceID) {
		if b.Len() == plexdHandleSuffixLen {
			break
		}
		switch {
		case r == '-':
			continue
		case 'a' <= r && r <= 'z', '0' <= r && r <= '9':
			b.WriteRune(r)
		default:
			return ""
		}
	}
	if b.Len() < plexdHandleSuffixLen {
		return ""
	}
	return name + "-" + b.String()
}

// checkPlexd reports the first missing field of a plexd input.
func checkPlexd(p *Plexd) error {
	switch {
	case p.APIURL == "":
		return fmt.Errorf("cloudinit: plexd API URL is required")
	case p.DownloadURL == "":
		return fmt.Errorf("cloudinit: plexd download URL is required")
	case p.ProjectID == "":
		return fmt.Errorf("cloudinit: plexd project ID is required")
	case strings.TrimSpace(p.Token) == "":
		return fmt.Errorf("cloudinit: plexd bootstrap token is required")
	}
	return nil
}

// renderPlexdEnv builds the env file install-plexd.sh is run with. It holds no
// secret: the token stays in its own file.
func renderPlexdEnv(p *Plexd, name string) string {
	var b strings.Builder
	b.WriteString("OGRM_PLEXD_API=" + shellSingleQuote(p.APIURL) + "\n")
	b.WriteString("OGRM_PLEXD_PROJECT=" + shellSingleQuote(p.ProjectID) + "\n")
	b.WriteString("OGRM_PLEXD_DOWNLOAD_URL=" + shellSingleQuote(p.DownloadURL) + "\n")
	b.WriteString("OGRM_PLEXD_NAME=" + shellSingleQuote(name) + "\n")
	if len(p.CABundle) > 0 {
		b.WriteString("OGRM_PLEXD_CA_FILE=" + shellSingleQuote(plexdCAPath) + "\n")
	}
	return b.String()
}
