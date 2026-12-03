// SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
// SPDX-License-Identifier: BUSL-1.1

package cli

import (
	"flag"
	"fmt"
	"io"
	"maps"
	"slices"
	"strings"

	"github.com/b42labs/openstack-github-runner-manager/internal/cloudinit"
	"github.com/b42labs/openstack-github-runner-manager/internal/config"
	"github.com/b42labs/openstack-github-runner-manager/internal/openstack"
)

// envPlexdToken is the environment variable the bootstrap token is read from
// when -plexd-token-file is not given. Either keeps the token off the command
// line, where every local user could read it in the process list.
const envPlexdToken = "OGRM_PLEXD_TOKEN"

// plexdLoginUser is the account plexctl ssh logs in as on an Ubuntu cloud
// image, the one the runner runs as too.
const plexdLoginUser = "ubuntu"

// plexdSettings is the plexd part of the create and update command lines.
type plexdSettings struct {
	api         string
	project     string
	tokenFile   string
	caFile      string
	downloadURL string
}

// bindPlexdFlags registers the plexd flags on a command's FlagSet. They are
// shared by create and update, which both build instances.
func bindPlexdFlags(fs *flag.FlagSet, s *plexdSettings) {
	fs.StringVar(&s.api, "plexd-api", "", "install plexd on the instances built and enrol them with this plexsphere control plane, e.g. https://plexsphere.example.org (default: no plexd)")
	fs.StringVar(&s.project, "plexd-project", "", "UUID of the plexsphere Project the instances enrol into (required with -plexd-api)")
	fs.StringVar(&s.tokenFile, "plexd-token-file", "", "file holding the reusable bootstrap token the instances enrol with (default: $"+envPlexdToken+")")
	fs.StringVar(&s.caFile, "plexd-ca-file", "", "PEM file with the CA the control plane's certificate chains to, when that is a private CA (optional)")
	fs.StringVar(&s.downloadURL, "plexd-download-url", "", "base URL the instances download plexd from (default: <plexd-api>"+config.PlexdDownloadPath+")")
}

// resolve turns the plexd flags into the plexd configuration, reading the
// token and the CA bundle through the given functions. It returns nil when
// -plexd-api is not set; any other plexd flag without it is an error rather
// than silently ignored. Validation of the values is the config package's.
func (s plexdSettings) resolve(getenv func(string) string, readFile func(string) ([]byte, error)) (*config.Plexd, error) {
	if strings.TrimSpace(s.api) == "" {
		var set []string
		for flagName, v := range map[string]string{
			"-plexd-project": s.project, "-plexd-token-file": s.tokenFile,
			"-plexd-ca-file": s.caFile, "-plexd-download-url": s.downloadURL,
		} {
			if v != "" {
				set = append(set, flagName)
			}
		}
		if len(set) > 0 {
			slices.Sort(set)
			return nil, fmt.Errorf("%s given without -plexd-api, which turns plexd on", strings.Join(set, ", "))
		}
		return nil, nil
	}
	if strings.TrimSpace(s.project) == "" {
		return nil, fmt.Errorf("-plexd-api needs -plexd-project, the UUID of the plexsphere Project the instances enrol into")
	}

	p := &config.Plexd{APIURL: s.api, ProjectID: s.project, DownloadURL: s.downloadURL}
	if s.tokenFile != "" {
		b, err := readFile(s.tokenFile)
		if err != nil {
			return nil, fmt.Errorf("read -plexd-token-file: %w", err)
		}
		if strings.TrimSpace(string(b)) == "" {
			return nil, fmt.Errorf("-plexd-token-file %s is empty", s.tokenFile)
		}
		p.Token = string(b)
	} else {
		p.Token = getenv(envPlexdToken)
		if strings.TrimSpace(p.Token) == "" {
			return nil, fmt.Errorf("plexd needs a bootstrap token: pass -plexd-token-file or set %s", envPlexdToken)
		}
	}
	if s.caFile != "" {
		b, err := readFile(s.caFile)
		if err != nil {
			return nil, fmt.Errorf("read -plexd-ca-file: %w", err)
		}
		p.CABundle = b
	}
	return p, nil
}

// cloudInitPlexd hands the validated plexd configuration to the renderer, or
// nil for none.
func cloudInitPlexd(p *config.Plexd) *cloudinit.Plexd {
	if p == nil {
		return nil
	}
	return &cloudinit.Plexd{
		APIURL:      p.APIURL,
		DownloadURL: p.DownloadURL,
		ProjectID:   p.ProjectID,
		Token:       p.Token,
		CABundle:    p.CABundle,
	}
}

// plexdProject is the Project a new instance records in its metadata: the
// plexd Project, or nothing without plexd.
func plexdProject(p *config.Plexd) string {
	if p == nil {
		return ""
	}
	return p.ProjectID
}

// plexdSummary renders the plexd setting on a plan line.
func plexdSummary(p *config.Plexd) string {
	if p == nil {
		return "off"
	}
	s := fmt.Sprintf("on - enrols into project %s at %s", p.ProjectID, p.APIURL)
	if len(p.CABundle) > 0 {
		s += ", trusting the given CA"
	}
	return s
}

// printPlexdAccess tells the operator under which handles the new instances
// enrol and how to reach one through plexsphere.
func printPlexdAccess(out io.Writer, p *config.Plexd, created []openstack.ServerRef) {
	if p == nil || len(created) == 0 {
		return
	}
	fmt.Fprintf(out, "plexd enrols each new instance into plexsphere project %s (%s) as a Node named:\n", p.ProjectID, p.APIURL)
	for _, s := range created {
		handle := cloudinit.PlexdHandle(s.Name, s.ID)
		if handle == "" {
			handle = s.Name + "-<first 8 characters of its server id>"
		}
		fmt.Fprintf(out, "  %-16s -> %s\n", s.Name, handle)
	}
	fmt.Fprintln(out, "Once a Node shows up, log in to it through the control plane:")
	fmt.Fprintf(out, "  plexctl node list --project %s        # RESOURCE_ID of the Node\n", p.ProjectID)
	fmt.Fprintf(out, "  plexctl ssh --project %s --resource-id <resource-id> --login-user %s\n", p.ProjectID, plexdLoginUser)
}

// printPlexdLeftovers names the plexsphere Nodes of instances that are gone.
// ogrm holds no plexsphere credentials, so those Nodes stay enrolled, and
// unreachable, until somebody removes them there. Instances built without
// plexd are skipped.
func printPlexdLeftovers(out io.Writer, gone []openstack.ServerRef) {
	var lines []string
	projects := map[string]bool{}
	for _, s := range gone {
		if s.PlexdProject == "" {
			continue
		}
		handle := cloudinit.PlexdHandle(s.Name, s.ID)
		if handle == "" {
			handle = s.Name + "-..."
		}
		lines = append(lines, fmt.Sprintf("  %-28s (project %s)", handle, s.PlexdProject))
		projects[s.PlexdProject] = true
	}
	if len(lines) == 0 {
		return
	}
	fmt.Fprintln(out, "plexd Nodes left enrolled in plexsphere, unreachable from now on (ogrm does not remove them):")
	for _, l := range lines {
		fmt.Fprintln(out, l)
	}
	for _, project := range slices.Sorted(maps.Keys(projects)) {
		fmt.Fprintf(out, "Remove each with its Resource: plexctl node list --project %s, then plexctl resource delete <resource-id> --yes\n", project)
	}
}
