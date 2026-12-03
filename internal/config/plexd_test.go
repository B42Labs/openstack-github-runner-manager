// SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
// SPDX-License-Identifier: BUSL-1.1

package config_test

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"strings"
	"testing"
	"time"

	"github.com/b42labs/openstack-github-runner-manager/internal/config"
)

const (
	testToken   = "psb_lab_aebagbafaydqqbrhibbsa3kqaq_node_abcdefghijklmnopqrstuvwx"
	testProject = "019a0816-0000-7000-8000-000000000001"
)

func validPlexd() *config.Plexd {
	return &config.Plexd{
		APIURL:    "https://plexsphere.192-0-2-10.nip.io",
		ProjectID: testProject,
		Token:     testToken,
	}
}

// testCA returns a freshly generated self-signed CA certificate and its key,
// both PEM-encoded.
func testCA(t *testing.T) (certPEM, keyPEM []byte) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate key: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "plexsphere lab CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatalf("create certificate: %v", err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatalf("marshal key: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
		pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
}

func TestPlexdApplyDefaults(t *testing.T) {
	p := &config.Plexd{
		APIURL:    "  https://plexsphere.example.org/ ",
		ProjectID: " 019A0816-0000-7000-8000-000000000001 ",
		Token:     testToken + "\n",
	}
	p.ApplyDefaults()
	if p.APIURL != "https://plexsphere.example.org" {
		t.Errorf("APIURL = %q; want it trimmed of spaces and the trailing slash", p.APIURL)
	}
	if p.DownloadURL != "https://plexsphere.example.org/downloads/plexd" {
		t.Errorf("DownloadURL = %q; want the control plane's own mirror", p.DownloadURL)
	}
	if p.ProjectID != testProject {
		t.Errorf("ProjectID = %q; want it trimmed and lowercased", p.ProjectID)
	}
	if p.Token != testToken {
		t.Errorf("the token keeps its trailing newline")
	}

	// An explicit download URL is kept, and a second pass changes nothing.
	p.DownloadURL = "https://mirror.example.org/plexd/"
	p.ApplyDefaults()
	p.ApplyDefaults()
	if p.DownloadURL != "https://mirror.example.org/plexd" {
		t.Errorf("DownloadURL = %q; want the explicit mirror", p.DownloadURL)
	}
}

func TestPlexdValidateAcceptsAGoodConfig(t *testing.T) {
	cert, _ := testCA(t)
	p := validPlexd()
	p.CABundle = append([]byte("# plexsphere lab CA\n"), cert...)
	p.ApplyDefaults()
	if err := p.Validate(); err != nil {
		t.Fatalf("Validate: %v", err)
	}
}

func TestPlexdValidateRejects(t *testing.T) {
	cert, key := testCA(t)
	cases := map[string]func(*config.Plexd){
		"http api":               func(p *config.Plexd) { p.APIURL = "http://plexsphere.example.org" },
		"api without host":       func(p *config.Plexd) { p.APIURL = "https:///v1" },
		"api with query":         func(p *config.Plexd) { p.APIURL = "https://plexsphere.example.org?x=1" },
		"api with a quote":       func(p *config.Plexd) { p.APIURL = "https://plexsphere.example.org/'x" },
		"api with a dollar":      func(p *config.Plexd) { p.APIURL = "https://plexsphere.example.org/$HOME" },
		"http download":          func(p *config.Plexd) { p.DownloadURL = "http://mirror.example.org/plexd" },
		"project not a uuid":     func(p *config.Plexd) { p.ProjectID = "lab-nodes" },
		"empty token":            func(p *config.Plexd) { p.Token = "" },
		"token with whitespace":  func(p *config.Plexd) { p.Token = "psb_lab_x node" },
		"token not ascii":        func(p *config.Plexd) { p.Token = "psb_läb" },
		"token too long":         func(p *config.Plexd) { p.Token = strings.Repeat("a", 513) },
		"ca with a private key":  func(p *config.Plexd) { p.CABundle = append(append([]byte{}, cert...), key...) },
		"ca without certificate": func(p *config.Plexd) { p.CABundle = []byte("not a certificate\n") },
		"ca that does not parse": func(p *config.Plexd) {
			p.CABundle = pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte("garbage")})
		},
		"ca too large": func(p *config.Plexd) { p.CABundle = []byte(strings.Repeat(string(cert), 40)) },
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			p := validPlexd()
			p.ApplyDefaults()
			mutate(p)
			err := p.Validate()
			if err == nil {
				t.Fatalf("Validate accepted a plexd config with %s", name)
			}
			if strings.Contains(err.Error(), testToken) {
				t.Errorf("the error quotes the token: %v", err)
			}
		})
	}
}

// Config.Validate checks the plexd settings too, so a bad one fails before any
// cloud call, and leaves them alone when plexd is off.
func TestConfigValidateChecksPlexd(t *testing.T) {
	c := validConfig()
	c.Plexd = validPlexd()
	c.ApplyDefaults()
	if err := c.Validate(); err != nil {
		t.Fatalf("Validate: %v", err)
	}
	if c.Plexd.DownloadURL == "" {
		t.Errorf("Config.ApplyDefaults does not fill the plexd download URL")
	}
	c.Plexd.ProjectID = "not-a-uuid"
	if err := c.Validate(); err == nil {
		t.Errorf("Config.Validate accepted a bad plexd project")
	}
}
