// SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
// SPDX-License-Identifier: BUSL-1.1

package config

import (
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"net/url"
	"regexp"
	"strings"
)

// PlexdDownloadPath is where a plexsphere control plane serves the plexd
// release it pins, relative to its base URL.
const PlexdDownloadPath = "/downloads/plexd"

// maxPlexdTokenLen is the longest bootstrap token plexd accepts.
const maxPlexdTokenLen = 512

// maxPlexdCABundle bounds the CA bundle every instance carries in its
// user-data, which nova caps at 64 KiB. A control plane's chain is a CA or two;
// a bundle this large is almost always a whole system trust store passed by
// mistake.
const maxPlexdCABundle = 16 * 1024

// uuidPattern is the canonical textual UUID form plexsphere's API uses for a
// Project id.
var uuidPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// Plexd describes the plexd agent every new instance installs to enrol as a
// Node of a plexsphere Project, which makes the instance reachable through
// plexsphere (plexctl ssh, the console's terminal) without a floating IP.
type Plexd struct {
	// APIURL is the base URL of the plexsphere control plane, e.g.
	// https://plexsphere.example.org.
	APIURL string

	// ProjectID is the UUID of the Project the instances enrol into.
	ProjectID string

	// DownloadURL is the base URL the instances fetch plexd and its checksum
	// list from. ApplyDefaults sets it to the control plane's own mirror.
	DownloadURL string

	// Token is the bootstrap token every instance registers with. One token
	// serves the whole fleet and every later rebuild, so it has to be issued
	// under a bootstrap token policy without a redemption limit and without
	// an expiry. It is a credential: it is never printed.
	Token string

	// CABundle holds the PEM certificates the instances trust for the control
	// plane, in addition to the public roots. Empty means the public roots
	// alone.
	CABundle []byte
}

// ApplyDefaults trims the fields and fills the download URL from the API URL.
// It is idempotent.
func (p *Plexd) ApplyDefaults() {
	p.APIURL = strings.TrimRight(strings.TrimSpace(p.APIURL), "/")
	p.ProjectID = strings.ToLower(strings.TrimSpace(p.ProjectID))
	p.DownloadURL = strings.TrimRight(strings.TrimSpace(p.DownloadURL), "/")
	p.Token = strings.TrimSpace(p.Token)
	if p.DownloadURL == "" && p.APIURL != "" {
		p.DownloadURL = p.APIURL + PlexdDownloadPath
	}
}

// Validate checks the plexd settings and returns the first problem it finds.
// No message quotes the token.
func (p *Plexd) Validate() error {
	if err := validatePlexdURL("plexd API URL", p.APIURL); err != nil {
		return err
	}
	if err := validatePlexdURL("plexd download URL", p.DownloadURL); err != nil {
		return err
	}
	if !uuidPattern.MatchString(p.ProjectID) {
		return fmt.Errorf("plexd project %q is not a UUID (plexctl project list shows the Project ids)", p.ProjectID)
	}
	if err := validatePlexdToken(p.Token); err != nil {
		return err
	}
	if len(p.CABundle) > 0 {
		if err := validateCABundle(p.CABundle); err != nil {
			return err
		}
	}
	return nil
}

// validatePlexdURL accepts an absolute https URL with a host and without a
// query or fragment.
//
// DECISION: https only. plexd itself also talks to an http control plane, but
// an instance sends the fleet's long-lived bootstrap token to this URL and
// trusts the plexd binary it downloads from the other only as far as the
// checksum list served next to it: over http, anyone on the path could take
// the token or swap both files.
//
// The URL also lands unquoted in /etc/plexd/environment, the EnvironmentFile
// of plexd's unit, so a character that file would interpret is refused rather
// than quoted.
func validatePlexdURL(what, raw string) error {
	if raw == "" {
		return fmt.Errorf("%s is required", what)
	}
	if strings.ContainsAny(raw, " \t\r\n'\"\\$`") {
		return fmt.Errorf("%s %q must not contain whitespace, quotes, backslashes, '$', or '`'", what, raw)
	}
	u, err := url.Parse(raw)
	if err != nil {
		return fmt.Errorf("%s %q is not valid: %w", what, raw, err)
	}
	if u.Scheme != "https" {
		return fmt.Errorf("%s %q must use https: the instances send the bootstrap token to the control plane and download plexd", what, raw)
	}
	if u.Host == "" {
		return fmt.Errorf("%s %q is missing a host", what, raw)
	}
	if u.RawQuery != "" || u.Fragment != "" {
		return fmt.Errorf("%s %q must not carry a query or a fragment", what, raw)
	}
	return nil
}

// validatePlexdToken applies plexd's own rules for a bootstrap token, so a
// token plexd would refuse fails here, before an instance is built, rather than
// on every instance in the middle of its first boot. A token has no
// whitespace inside either; that is most often a file holding something else.
func validatePlexdToken(token string) error {
	if token == "" {
		return fmt.Errorf("plexd bootstrap token is empty")
	}
	if len(token) > maxPlexdTokenLen {
		return fmt.Errorf("plexd bootstrap token is %d bytes (max %d)", len(token), maxPlexdTokenLen)
	}
	for i := 0; i < len(token); i++ {
		if c := token[i]; c <= ' ' || c > '~' {
			return fmt.Errorf("plexd bootstrap token must be printable ASCII without whitespace (byte %d is not)", i+1)
		}
	}
	return nil
}

// validateCABundle accepts PEM certificates and no other PEM block: every
// instance's user-data carries the bundle, and anyone who reaches the
// instance's metadata service reads it, so a private key that slipped into the
// file must not ride along. Text around the blocks, such as the comment lines
// of a distribution's bundle, is left alone.
func validateCABundle(bundle []byte) error {
	if len(bundle) > maxPlexdCABundle {
		return fmt.Errorf("plexd CA bundle is %d bytes (max %d); pass only the CA the control plane's certificate chains to", len(bundle), maxPlexdCABundle)
	}
	rest := bundle
	n := 0
	for {
		var block *pem.Block
		block, rest = pem.Decode(rest)
		if block == nil {
			break
		}
		if block.Type != "CERTIFICATE" {
			return fmt.Errorf("plexd CA bundle holds a %q block; it may hold certificates only", block.Type)
		}
		if _, err := x509.ParseCertificate(block.Bytes); err != nil {
			return fmt.Errorf("plexd CA bundle: certificate %d does not parse: %w", n+1, err)
		}
		n++
	}
	if n == 0 {
		return fmt.Errorf("plexd CA bundle holds no PEM certificate")
	}
	return nil
}
