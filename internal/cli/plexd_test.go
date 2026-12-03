// SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
// SPDX-License-Identifier: BUSL-1.1

package cli

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"strings"
	"testing"

	"github.com/b42labs/openstack-github-runner-manager/internal/config"
	"github.com/b42labs/openstack-github-runner-manager/internal/naming"
	"github.com/b42labs/openstack-github-runner-manager/internal/openstack"
)

const (
	itPlexdAPI     = "https://plexsphere.192-0-2-10.nip.io"
	itPlexdProject = "019a0816-0000-7000-8000-000000000001"
	itPlexdToken   = "psb_lab_aebagbafaydqqbrhibbsa3kqaq_node_abcdefghijklmnopqrstuvwx"
)

// fakeFiles serves the files resolve reads from a map.
func fakeFiles(files map[string]string) func(string) ([]byte, error) {
	return func(path string) ([]byte, error) {
		content, ok := files[path]
		if !ok {
			return nil, fmt.Errorf("open %s: %w", path, fs.ErrNotExist)
		}
		return []byte(content), nil
	}
}

func fakeEnv(vars map[string]string) func(string) string {
	return func(name string) string { return vars[name] }
}

func TestPlexdSettingsResolve(t *testing.T) {
	files := fakeFiles(map[string]string{
		"token":       itPlexdToken + "\n",
		"empty-token": "\n",
		"ca.pem":      "-----BEGIN CERTIFICATE-----\n",
	})
	full := plexdSettings{api: itPlexdAPI, project: itPlexdProject, tokenFile: "token"}

	t.Run("no plexd-api means no plexd", func(t *testing.T) {
		p, err := plexdSettings{}.resolve(fakeEnv(map[string]string{envPlexdToken: itPlexdToken}), files)
		if err != nil || p != nil {
			t.Fatalf("resolve = %v, %v; want nil, nil", p, err)
		}
	})
	t.Run("other plexd flags need plexd-api", func(t *testing.T) {
		_, err := plexdSettings{project: itPlexdProject, caFile: "ca.pem"}.resolve(fakeEnv(nil), files)
		if err == nil || !strings.Contains(err.Error(), "-plexd-ca-file, -plexd-project") || !strings.Contains(err.Error(), "-plexd-api") {
			t.Fatalf("resolve error = %v; want the stray flags named", err)
		}
	})
	t.Run("plexd-api needs a project", func(t *testing.T) {
		s := full
		s.project = ""
		if _, err := s.resolve(fakeEnv(nil), files); err == nil || !strings.Contains(err.Error(), "-plexd-project") {
			t.Fatalf("resolve error = %v; want -plexd-project asked for", err)
		}
	})
	t.Run("token from the file", func(t *testing.T) {
		p, err := full.resolve(fakeEnv(map[string]string{envPlexdToken: "from-env"}), files)
		if err != nil {
			t.Fatalf("resolve: %v", err)
		}
		if strings.TrimSpace(p.Token) != itPlexdToken {
			t.Errorf("token = %q; want the file's, which wins over the environment", p.Token)
		}
		if p.APIURL != itPlexdAPI || p.ProjectID != itPlexdProject {
			t.Errorf("resolve = %+v; want the flags carried over", p)
		}
	})
	t.Run("token from the environment", func(t *testing.T) {
		s := full
		s.tokenFile = ""
		p, err := s.resolve(fakeEnv(map[string]string{envPlexdToken: itPlexdToken}), files)
		if err != nil {
			t.Fatalf("resolve: %v", err)
		}
		if p.Token != itPlexdToken {
			t.Errorf("token = %q; want $%s", p.Token, envPlexdToken)
		}
	})
	t.Run("no token at all", func(t *testing.T) {
		s := full
		s.tokenFile = ""
		if _, err := s.resolve(fakeEnv(nil), files); err == nil || !strings.Contains(err.Error(), envPlexdToken) {
			t.Fatalf("resolve error = %v; want both token sources named", err)
		}
	})
	t.Run("empty token file", func(t *testing.T) {
		s := full
		s.tokenFile = "empty-token"
		if _, err := s.resolve(fakeEnv(nil), files); err == nil || !strings.Contains(err.Error(), "empty") {
			t.Fatalf("resolve error = %v; want the empty file reported", err)
		}
	})
	t.Run("missing token file", func(t *testing.T) {
		s := full
		s.tokenFile = "nope"
		if _, err := s.resolve(fakeEnv(nil), files); !errors.Is(err, fs.ErrNotExist) {
			t.Fatalf("resolve error = %v; want the read error", err)
		}
	})
	t.Run("ca bundle", func(t *testing.T) {
		s := full
		s.caFile = "ca.pem"
		p, err := s.resolve(fakeEnv(nil), files)
		if err != nil {
			t.Fatalf("resolve: %v", err)
		}
		if string(p.CABundle) != "-----BEGIN CERTIFICATE-----\n" {
			t.Errorf("CABundle = %q; want the file's content", p.CABundle)
		}
	})
}

func TestCreateAndUpdateTakeThePlexdFlags(t *testing.T) {
	args := []string{
		"-name", "acme", "-plexd-api", itPlexdAPI, "-plexd-project", itPlexdProject,
		"-plexd-token-file", "/run/token", "-plexd-ca-file", "/run/ca.pem",
		"-plexd-download-url", "https://mirror.example.org/plexd",
	}
	want := plexdSettings{
		api: itPlexdAPI, project: itPlexdProject, tokenFile: "/run/token",
		caFile: "/run/ca.pem", downloadURL: "https://mirror.example.org/plexd",
	}
	c, err := parseCreateFlags(args, io.Discard)
	if err != nil {
		t.Fatalf("parse create: %v", err)
	}
	if c.plexd != want {
		t.Errorf("create plexd flags = %+v; want %+v", c.plexd, want)
	}
	u, err := parseUpdateFlags(args, io.Discard)
	if err != nil {
		t.Fatalf("parse update: %v", err)
	}
	if u.plexd != want {
		t.Errorf("update plexd flags = %+v; want %+v", u.plexd, want)
	}
}

func itPlexd() *config.Plexd {
	return &config.Plexd{APIURL: itPlexdAPI, ProjectID: itPlexdProject, Token: itPlexdToken}
}

// The plexd settings must survive the flag -> Config -> cloud-init hand-off,
// and the new instances must record their Project, which is how delete and
// update later name the Nodes they leave behind.
func TestCreateWithPlexdEnrolsTheNewInstances(t *testing.T) {
	f := baseFlags()
	f.count = 2
	f.tokens = multiString{"tok-1", "tok-2"}
	fake := &fakeReconciler{listFleet: &openstack.Fleet{}}
	env, out := itEnv("")
	cfg := configFromFlags(f)
	cfg.Plexd = itPlexd()
	cfg.ApplyDefaults()
	if err := cfg.Validate(); err != nil {
		t.Fatalf("Validate: %v", err)
	}
	if err := createWith(context.Background(), f, cfg, naming.New(f.prefix, f.name), fake, newAsker(env.Stdin, env.Stderr), mustNotMint(t), env); err != nil {
		t.Fatalf("createWith: %v", err)
	}

	if fake.gotSpec.PlexdProject != itPlexdProject {
		t.Errorf("Spec.PlexdProject = %q; want %q", fake.gotSpec.PlexdProject, itPlexdProject)
	}
	for _, idx := range []int{1, 2} {
		files := userDataFiles(t, fake.gotSpec.UserData[idx])
		if strings.TrimSpace(files["/etc/plexd/bootstrap-token"]) != itPlexdToken {
			t.Errorf("instance %d does not get the bootstrap token", idx)
		}
		wantName := "OGRM_PLEXD_NAME='" + itNames.Server(idx) + "'"
		if env := files["/opt/ogrm/plexd.env"]; !strings.Contains(env, wantName) || !strings.Contains(env, "OGRM_PLEXD_DOWNLOAD_URL='"+itPlexdAPI+"/downloads/plexd'") {
			t.Errorf("instance %d's plexd.env lacks its name or the default mirror:\n%s", idx, env)
		}
	}
	for _, want := range []string{
		"(plexd on - enrols into project " + itPlexdProject + " at " + itPlexdAPI + ")",
		"plexctl ssh --project " + itPlexdProject + " --resource-id <resource-id> --login-user ubuntu",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("output lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out.String(), itPlexdToken) {
		t.Errorf("the output prints the bootstrap token")
	}
}

func TestCreateWithoutPlexdRecordsNone(t *testing.T) {
	f := baseFlags()
	f.count = 1
	f.tokens = multiString{"tok-1"}
	fake := &fakeReconciler{listFleet: &openstack.Fleet{}}

	out := runCreateWith(t, f, fake, "", mustNotMint(t))

	if fake.gotSpec.PlexdProject != "" {
		t.Errorf("Spec.PlexdProject = %q; want none", fake.gotSpec.PlexdProject)
	}
	if _, ok := userDataFiles(t, fake.gotSpec.UserData[1])["/etc/plexd/bootstrap-token"]; ok {
		t.Errorf("an instance without plexd gets a bootstrap token")
	}
	if !strings.Contains(out, "(plexd off)") || strings.Contains(out, "plexctl") {
		t.Errorf("the plan must say plexd is off and print no plexctl hint:\n%s", out)
	}
}

func TestPrintPlexdAccessNamesTheHandles(t *testing.T) {
	var out bytes.Buffer
	printPlexdAccess(&out, itPlexd(), []openstack.ServerRef{
		{ID: "3f2a9c1b-4d5e-4f60-8a7b-1c2d3e4f5a6b", Name: "ogrm-acme-001"},
		{ID: "unknown", Name: "ogrm-acme-002"},
	})
	for _, want := range []string{
		"ogrm-acme-001    -> ogrm-acme-001-3f2a9c1b",
		"ogrm-acme-002    -> ogrm-acme-002-<first 8 characters of its server id>",
		"plexctl node list --project " + itPlexdProject,
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("output lacks %q:\n%s", want, out.String())
		}
	}

	out.Reset()
	printPlexdAccess(&out, nil, []openstack.ServerRef{{ID: "x", Name: "ogrm-acme-001"}})
	if out.Len() != 0 {
		t.Errorf("without plexd nothing is printed, got:\n%s", out.String())
	}
}

// plexdFleet is a deployment whose instances enrolled with plexd and carry
// nova-style UUIDs, so their handles can be checked exactly.
func plexdFleet(idx ...int) *openstack.Fleet {
	fl := recordedFleet(itRepo, idx...)
	for i := range fl.Servers {
		fl.Servers[i].ID = fmt.Sprintf("0000000%d-aaaa-bbbb-cccc-dddddddddddd", i+1)
		fl.Servers[i].PlexdProject = itPlexdProject
	}
	return fl
}

func TestDeleteNamesThePlexdNodesItLeaves(t *testing.T) {
	mgr, gh, _ := deleteFixture(plexdFleet(1, 2), nil)

	out, err := runDeleteWith(baseDeleteFlags(), mgr, gh, "")
	if err != nil {
		t.Fatalf("delete: %v", err)
	}
	for _, want := range []string{
		"ogrm-acme-001-00000001",
		"ogrm-acme-002-00000002",
		"plexctl resource delete <resource-id> --yes",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("output lacks %q:\n%s", want, out)
		}
	}
}

func TestDeleteWithoutPlexdSaysNothingAboutIt(t *testing.T) {
	mgr, gh, _ := deleteFixture(recordedFleet(itRepo, 1), nil)

	out, err := runDeleteWith(baseDeleteFlags(), mgr, gh, "")
	if err != nil {
		t.Fatalf("delete: %v", err)
	}
	if strings.Contains(out, "plexd") || strings.Contains(out, "plexctl") {
		t.Errorf("a deployment without plexd gets a plexd note:\n%s", out)
	}
}

// An update without -plexd-api would rebuild an enrolled instance without
// plexd; the plan says so before anything is touched.
func TestUpdateWarnsWhenItDropsPlexd(t *testing.T) {
	mgr, gh, events := updateFixture(1)
	mgr.fleet = plexdFleet(1)

	out, err := runUpdateWith(baseUpdateFlags(), mgr, gh, "", countingMint(events))
	if err != nil {
		t.Fatalf("update: %v", err)
	}
	if !strings.Contains(out, "! ogrm-acme-001 enrolled with plexd (project "+itPlexdProject+"); without -plexd-api its rebuild does not") {
		t.Errorf("the plan does not warn that plexd is dropped:\n%s", out)
	}
	if mgr.specs[0].PlexdProject != "" {
		t.Errorf("the rebuild records a plexd project although it installs none")
	}
	// The old instance's Node is left behind either way.
	if !strings.Contains(out, "ogrm-acme-001-00000001") {
		t.Errorf("the output does not name the Node the rebuild leaves behind:\n%s", out)
	}
}

func TestUpdateWithPlexdEnrolsTheRebuild(t *testing.T) {
	mgr, gh, events := updateFixture(1)
	mgr.fleet = plexdFleet(1)
	f := baseUpdateFlags()
	env, outBuf := itEnv("")
	cfg := configFromUpdateFlags(f)
	cfg.Plexd = itPlexd()

	if err := updateWith(context.Background(), f, cfg, naming.New(f.prefix, f.name), mgr, gh, newAsker(env.Stdin, env.Stderr), countingMint(events), env); err != nil {
		t.Fatalf("update: %v", err)
	}
	out := outBuf.String()
	if strings.Contains(out, "without -plexd-api") {
		t.Errorf("an update with plexd warns that it drops it:\n%s", out)
	}
	if mgr.specs[0].PlexdProject != itPlexdProject {
		t.Errorf("Spec.PlexdProject = %q; want %q", mgr.specs[0].PlexdProject, itPlexdProject)
	}
	if strings.TrimSpace(fileFromUserData(t, mgr.specs[0].UserData[1], "/etc/plexd/bootstrap-token")) != itPlexdToken {
		t.Errorf("the rebuilt instance does not get the bootstrap token")
	}
	for _, want := range []string{"ogrm-acme-001-00000001", "plexctl ssh --project " + itPlexdProject} {
		if !strings.Contains(out, want) {
			t.Errorf("output lacks %q:\n%s", want, out)
		}
	}
}
