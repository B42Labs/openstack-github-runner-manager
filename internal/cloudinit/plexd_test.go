// SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
// SPDX-License-Identifier: BUSL-1.1

package cloudinit_test

import (
	"encoding/base64"
	"os"
	"strings"
	"testing"

	"github.com/b42labs/openstack-github-runner-manager/internal/cloudinit"
)

const (
	testPlexdToken   = "psb_lab_aebagbafaydqqbrhibbsa3kqaq_node_abcdefghijklmnopqrstuvwx"
	testPlexdProject = "019a0816-0000-7000-8000-000000000001"
	testPlexdCA      = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"
)

func plexdParams() cloudinit.Params {
	p := goodParams()
	p.Plexd = &cloudinit.Plexd{
		APIURL:      "https://plexsphere.192-0-2-10.nip.io",
		DownloadURL: "https://plexsphere.192-0-2-10.nip.io/downloads/plexd",
		ProjectID:   testPlexdProject,
		Token:       testPlexdToken,
	}
	return p
}

func TestRenderWithoutPlexdInstallsNone(t *testing.T) {
	out, err := cloudinit.Render(goodParams())
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	doc := string(out)
	for path := range files(t, doc) {
		if strings.Contains(path, "plexd") {
			t.Errorf("a document without plexd writes %s", path)
		}
	}
	if strings.Contains(doc, "install-plexd.sh") {
		t.Errorf("a document without plexd runs install-plexd.sh:\n%s", doc)
	}
}

func TestRenderWithPlexdWritesTheInstallerTokenAndEnv(t *testing.T) {
	out, err := cloudinit.Render(plexdParams())
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	got := files(t, string(out))

	script := got["/opt/ogrm/install-plexd.sh"]
	for _, want := range []string{"PLEXD_REQUESTED_RESOURCE_ID=", "PLEXD_BOOTSTRAP_TOKEN_FILE=", "systemctl enable --now --no-block plexd"} {
		if !strings.Contains(script, want) {
			t.Errorf("install-plexd.sh lacks %q", want)
		}
	}
	if got["/opt/ogrm/install-plexd.sh#perm"] != "0755" {
		t.Errorf("install-plexd.sh mode = %s; want 0755", got["/opt/ogrm/install-plexd.sh#perm"])
	}

	if tok := got["/etc/plexd/bootstrap-token"]; tok != testPlexdToken+"\n" {
		t.Errorf("token file = %q; want the token and a newline", tok)
	}
	if got["/etc/plexd/bootstrap-token#perm"] != "0600" {
		t.Errorf("token file mode = %s; want 0600", got["/etc/plexd/bootstrap-token#perm"])
	}

	env := got["/opt/ogrm/plexd.env"]
	for _, want := range []string{
		"OGRM_PLEXD_API='https://plexsphere.192-0-2-10.nip.io'",
		"OGRM_PLEXD_PROJECT='" + testPlexdProject + "'",
		"OGRM_PLEXD_DOWNLOAD_URL='https://plexsphere.192-0-2-10.nip.io/downloads/plexd'",
		"OGRM_PLEXD_NAME='ogrm-acme-001'",
	} {
		if !strings.Contains(env, want) {
			t.Errorf("plexd.env lacks %q; it was:\n%s", want, env)
		}
	}
	if strings.Contains(env, "OGRM_PLEXD_CA_FILE") {
		t.Errorf("plexd.env names a CA file although none was given:\n%s", env)
	}
	if got["/opt/ogrm/plexd.env#perm"] != "0600" {
		t.Errorf("plexd.env mode = %s; want 0600", got["/opt/ogrm/plexd.env#perm"])
	}
}

// The token is a long-lived credential: it lives in its root-only file and
// nowhere else in the document, neither in an env file nor on a command line.
func TestRenderKeepsThePlexdTokenInItsOwnFile(t *testing.T) {
	out, _ := cloudinit.Render(plexdParams())
	doc := string(out)
	if strings.Contains(doc, testPlexdToken) || strings.Contains(doc, base64.StdEncoding.EncodeToString([]byte(testPlexdToken))) {
		t.Errorf("the token appears in the document outside its gzipped file")
	}
	for path, content := range files(t, doc) {
		if path != "/etc/plexd/bootstrap-token" && strings.Contains(content, testPlexdToken) {
			t.Errorf("%s carries the token", path)
		}
	}
}

// plexd runs ahead of install.sh, so the instance is reachable while the
// runner is being installed and when that install fails.
func TestRenderRunsPlexdBeforeTheRunner(t *testing.T) {
	out, _ := cloudinit.Render(plexdParams())
	doc := string(out)
	plexd := strings.Index(doc, "bash /opt/ogrm/install-plexd.sh")
	runner := strings.Index(doc, "bash /opt/ogrm/install.sh")
	if plexd < 0 || runner < 0 {
		t.Fatalf("runcmd must run both installers, got:\n%s", doc)
	}
	if plexd > runner {
		t.Errorf("install-plexd.sh runs after install.sh")
	}
	if !strings.Contains(doc, `"set -a && . /opt/ogrm/plexd.env && set +a && bash /opt/ogrm/install-plexd.sh"`) {
		t.Errorf("install-plexd.sh is not run with its env file exported, got:\n%s", doc)
	}
}

func TestRenderWritesTheCAOnlyWhenGiven(t *testing.T) {
	p := plexdParams()
	p.Plexd.CABundle = []byte(testPlexdCA)
	out, err := cloudinit.Render(p)
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	got := files(t, string(out))
	const caPath = "/usr/local/share/ca-certificates/ogrm-plexd.crt"
	if got[caPath] != testPlexdCA {
		t.Errorf("CA file = %q; want the bundle verbatim", got[caPath])
	}
	if got[caPath+"#perm"] != "0644" {
		t.Errorf("CA file mode = %s; want 0644", got[caPath+"#perm"])
	}
	if env := got["/opt/ogrm/plexd.env"]; !strings.Contains(env, "OGRM_PLEXD_CA_FILE='"+caPath+"'") {
		t.Errorf("plexd.env does not point the installer at the CA:\n%s", env)
	}

	out, _ = cloudinit.Render(plexdParams())
	if _, ok := files(t, string(out))[caPath]; ok {
		t.Errorf("a document without a CA bundle writes %s", caPath)
	}
}

func TestRenderRejectsIncompletePlexd(t *testing.T) {
	cases := map[string]func(*cloudinit.Plexd){
		"no api":      func(p *cloudinit.Plexd) { p.APIURL = "" },
		"no download": func(p *cloudinit.Plexd) { p.DownloadURL = "" },
		"no project":  func(p *cloudinit.Plexd) { p.ProjectID = "" },
		"no token":    func(p *cloudinit.Plexd) { p.Token = "  " },
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			p := plexdParams()
			mutate(p.Plexd)
			_, err := cloudinit.Render(p)
			if err == nil {
				t.Fatalf("Render accepted plexd params with %s", name)
			}
			if strings.Contains(err.Error(), testPlexdToken) {
				t.Errorf("the error quotes the token: %v", err)
			}
		})
	}
}

// Nova accepts at most 65535 bytes of base64 user-data, and the client
// base64-encodes the document once more. The real install.sh with plexd and a
// CA bundle has to fit with room to spare.
func TestRenderWithPlexdAndTheRealInstallScriptFitsNova(t *testing.T) {
	script, err := os.ReadFile("../../install.sh")
	if err != nil {
		t.Fatalf("read install.sh: %v", err)
	}
	p := plexdParams()
	p.InstallScript = script
	p.Plexd.CABundle = []byte(strings.Repeat(testPlexdCA, 4))
	out, err := cloudinit.Render(p)
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	const novaLimit = 65535
	n := base64.StdEncoding.EncodedLen(len(out))
	t.Logf("user-data with plexd: %d bytes of base64 (nova accepts %d)", n, novaLimit)
	if n > novaLimit {
		t.Errorf("the user-data is %d bytes of base64; nova accepts at most %d", n, novaLimit)
	}
}

func TestPlexdHandle(t *testing.T) {
	cases := []struct{ name, id, want string }{
		{"ogrm-acme-001", "3f2a9c1b-4d5e-4f60-8a7b-1c2d3e4f5a6b", "ogrm-acme-001-3f2a9c1b"},
		{"ogrm-acme-001", "3F2A9C1B-4D5E-4F60-8A7B-1C2D3E4F5A6B", "ogrm-acme-001-3f2a9c1b"},
		{"ogrm-acme-002", "3f2a-9c1b4d5e", "ogrm-acme-002-3f2a9c1b"},
		{"ogrm-acme-001", "new-1", ""},
		{"ogrm-acme-001", "", ""},
		{"ogrm-acme-001", "3f2a9c1_-4d5e", ""},
	}
	for _, c := range cases {
		if got := cloudinit.PlexdHandle(c.name, c.id); got != c.want {
			t.Errorf("PlexdHandle(%q, %q) = %q; want %q", c.name, c.id, got, c.want)
		}
	}
}
