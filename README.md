# OpenStack GitHub Runner Manager (`ogrm`)

Provision a fleet of self-hosted GitHub Actions runners on **OpenStack**, roll
a fresh build through it, and tear it down again, with a single Go binary. The command is called `ogrm`,
short for *openstack-github-runner-manager*.

`install.sh` (in this repository) does the *in-VM* work: it turns a fresh Ubuntu
host into a KinD-capable GitHub Actions runner, and installs a disk guard that
keeps it from filling up. `ogrm` does the *cloud* work around it: it creates the
network, router, keypair, boot volumes, and instances, and then runs
`install.sh` on every instance through cloud-init.

The bootstrap script is embedded into the binary at build time (`//go:embed
install.sh`), so the tool stays self-contained — there is nothing to copy onto
the instances by hand.

The repository is a single standalone Go module
(`github.com/b42labs/openstack-github-runner-manager`) built with the
[gophercloud](https://github.com/gophercloud/gophercloud) OpenStack SDK. Run
every `go`/`make` command from the repository root.

## What it creates

`create` is **convergent**: it reconciles a deployment toward the instance
count you ask for rather than assuming a clean slate. Run against an empty
project it provisions everything from scratch; run against one where some
resources already exist it reuses them and only fills in what is missing; run
with a different `-count` it grows or shrinks the fleet to match. See
[Reconcile semantics](#reconcile-semantics) below for the exact rules.

For a deployment named `acme` reconciled to a fleet of `N` instances,
`create` ensures the following exist:

1. a private **network** and **subnet** (DHCP on, with DNS nameservers),
2. a **router** connected to the external network (`public` by default), with
   the subnet attached as an internal interface,
3. an SSH **keypair** (the private key is written to `ogrm-acme-key.pem`),
4. one **boot volume** per instance, created from the source image
   (Ubuntu 24.04 by default) with the `ssd` volume type,
5. `N` **instances** (flavor `SCS-4V-8` by default) that boot from those
   volumes.

Each instance receives cloud-init user-data that, in order:

1. updates and upgrades all apt packages,
2. writes the embedded `install.sh` plus a root-only env file holding the
   repository URL, that instance's registration token, the runner name, and the
   disk guard settings,
3. with `-plexd-api` only, installs plexd and enrols the instance into a
   plexsphere Project, so it can be
   [reached through plexd](#reaching-the-instances-through-plexd),
4. runs `install.sh`, which installs the [runner toolbox](#what-is-preinstalled),
   turns [unattended upgrades off](#package-upgrades-on-the-instances),
   registers the GitHub Actions runner as a systemd service, and installs the
   [disk guard](#keeping-the-disk-from-filling-up),
5. reboots, so the upgraded kernel is active and the runner service comes up
   clean.

Every file the user-data writes is gzipped and base64-encoded (cloud-init's
`gz+b64`): nova accepts at most 65535 bytes of base64 user-data, which
`install.sh` alone would exceed otherwise.

The instances are attached to the private network only and reach GitHub and
the package mirrors *outbound* through the router's gateway. They get **no
floating IP** and accept no inbound connections — which is all a self-hosted
runner needs, since it registers with and long-polls GitHub from the inside.
For debugging, reach an instance over the tenant network (e.g. a jump host)
using its private IP and the generated key, or
[through plexd](#reaching-the-instances-through-plexd).

## What is preinstalled

A workflow that moves from `ubuntu-latest` to one of these runners inherits a
much thinner machine: an Ubuntu cloud image ships neither the tool versions a
hosted runner image bakes in nor most of the command-line utilities workflows
assume. A missing binary surfaces as `command not found` and exit code 127 in
whichever step touches it first — often deep into a long job. `install.sh`
therefore provisions:

| Group | What | Why it is not left to the workflow |
| --- | --- | --- |
| Container runtime | Docker CE from `download.docker.com` (engine, CLI, containerd, buildx, compose), held on the classic image store | The Ubuntu `docker.io` package lags and omits buildx. Engine 29 defaults to the containerd image store, where `docker save` exports an image's whole manifest index — and `kind load docker-image`, which imports it with `--all-platforms`, then fails on every multi-arch image over the platforms this host never pulled |
| Kubernetes | `kubectl`, `kind`, `helm` (latest release each) | KinD-based e2e suites shell out to all three; `helm` in particular is rarely installed by an action |
| YAML | `yq` — the **mikefarah/yq** Go binary, *not* the `yq` apt package | Workflows use v4 syntax (`yq eval`, `yq -i`, `yq 'keys \| .[]'`). The apt package is kislyuk/yq, a jq wrapper that would misparse those expressions instead of failing cleanly |
| Build | `build-essential`, `make`, `jq`, `curl`, `tar`, `gnupg` | `go test -race` and any cgo build need a C toolchain |
| Source & scripting | `git`, `python3` | `actions/checkout` clones with git (without it it falls back to a REST tarball and later `git describe`/`rev-parse` steps break); repository codegen runs `python3 hack/*.py` |
| Archives | `unzip`, `zip`, `xz-utils`, `zstd` | Actions unpack tool downloads and artifacts from these; `actions/cache` uses zstd when present and silently degrades to gzip when absent |
| Shell lint | `shellcheck` | The shell-lint make targets call it directly |
| Chaos testing | `ipset`, `iptables`, plus the `ip_set*`, `xt_set`, `sch_netem` and `sch_tbf` kernel modules from `linux-modules-extra` | chaos-mesh NetworkChaos drives ipset/tc inside the target pod's netns against *this host's* kernel. Loading them up front means a suite does not have to apt-install a kernel package mid-run, out of its own timeout and needing passwordless sudo |

The kernel modules are pinned in `/etc/modules-load.d/99-ogrm-chaos.conf` so a
reboot does not undo them, and `linux-modules-extra` is installed for every
kernel present under `/lib/modules` rather than just the running one — cloud-init
upgrades the kernel *before* `install.sh` runs and reboots *after* it, so the
kernel that will actually run jobs is not the one `uname -r` reports here.

### DNS that survives a lost packet

The runner subnet is IPv4-only, yet jobs kept dying on registries and module
proxies with

```
dial tcp [2a00:1450:400c:c07::52]:443: connect: network is unreachable
```

That is not an IPv6 problem, although it reads like one. Go (dockerd,
BuildKit, kind, `go mod download`) resolves a name by sending the A and the
AAAA query in parallel, each with its own timeout, and dials whatever came
back. When the A reply is lost to packet loss on the egress path and the AAAA
reply is not, the job dials the IPv6 address and fails exactly like this, about
ten seconds after the lookup began, on a host that has no IPv6 route and was
never going to use one. The failures cluster across runners of different
deployments within seconds, which is the shared egress path dropping UDP under
load, not any one host. Disabling IPv6 on the host changes nothing: the dial
fails identically, and systemd-networkd re-enables IPv6 on the links it manages
regardless of `net.ipv6.conf.*` anyway.

`install.sh` therefore configures systemd-resolved
(`/etc/systemd/resolved.conf.d/99-ogrm-dns.conf`) to send upstream queries
over TLS (`DNSOverTLS=opportunistic`) and to keep expired records usable while
the upstream is unreachable (`StaleRetentionSec=1h`). TLS means TCP: a lost
segment is retransmitted within a fraction of a second instead of after a
five-second DNS timeout, both queries share one connection, and the router's
NAT no longer sees a flood of short-lived UDP flows. `opportunistic` falls back
to plain DNS for a resolver without TLS; the default nameservers (Quad9) and
Cloudflare and Google all offer it. The stale cache keeps a name that resolved
once resolving, with both record types, through a hiccup.

Everything a workflow pins itself stays the workflow's job: Go comes from
`actions/setup-go`, Node from `actions/setup-node`, and version-pinned test
tooling (chainsaw, flux, a specific kubectl) from the repository's own install
scripts. Preinstalling those would only mask a pin the workflow already owns.

## Reconcile semantics

`create` compares the desired `-count` against what the deployment already owns
and converges the two. The desired instance set is exactly `001..count`:

- **Shared infrastructure** (network, subnet, router, keypair) is created when
  absent and **reused** when present. A `create` that died half-way — say after
  the network but before the router — is finished by simply re-running `create`.
- **Growing** the fleet (a higher `-count`, or filling a gap left by a partial
  run) **adds** the missing instances. If `001` and `003` exist and you ask for
  three, the missing `002` is created.
- **Shrinking** the fleet (a lower `-count`) **removes the surplus from the
  top**: reconciling `001..005` down to two deletes `005`, then `004`, then
  `003`, and keeps the lowest-numbered instances.
- **Replacing a broken instance**: an instance discovered in nova's `ERROR`
  state does **not** count as occupying its slot. On the next `create`, the
  failed instance **and its boot volume are deleted, then the slot is rebuilt
  from a fresh volume** — so re-running `create` heals a runner that failed to
  build instead of leaving the count looking full while no runner registers. A
  broken instance *above* the desired count is plain surplus and is removed
  without a rebuild.
- A `-count` that already matches **and every instance is healthy** is a
  **no-op**: the command reports there is nothing to do and changes nothing. A
  matching count with an instance in `ERROR` is not a no-op — that instance is
  replaced.

Only the instances that are actually **created** need a registration token, so
`create` mints one token per *new* instance through the GitHub CLI and never for
the ones that already exist (a pure scale-down mints none — and needs no `-repo`
either). Pass `-token` once per new instance to supply your own instead of
minting. The command always prints the plan — what it will reuse, add, and
remove — and asks for confirmation before it changes anything (skip with `-yes`).

`create` never replaces an instance that is healthy. To roll a fresh image or a
newer `install.sh` through instances that are running fine, use
[`update`](#update), which rebuilds them one at a time once their runner is idle.

Because existing shared infrastructure is reused as-is, flags that shape it
(`-subnet-cidr`, `-dns`, `-external`) have **no effect** once the resource
exists; the command warns when you pass one that cannot apply. Per-instance
flags (`-flavor`, `-image`, `-volume-size`, `-volume-type`, `-disk-guard-*`)
apply only to the instances being created; instances already running are left
untouched.

> **Scaling down leaves the GitHub runner registered.** When `create` deletes an
> instance, the corresponding self-hosted runner stays registered with GitHub
> and simply shows as *offline*. Remove it under *Settings → Actions → Runners*;
> the command prints a reminder naming the instances it removed. `delete`, by
> contrast, [deregisters the runners](#delete) with the deployment, these
> offline leftovers included.

To take out one particular instance rather than the highest-numbered one, say
`002` of five because its disk is full, use [`delete -only 2`](#delete): it
removes that instance with its boot volume and deregisters its runner, and
leaves the rest of the deployment running.

## Keeping the disk from filling up

A self-hosted runner fills its disk because nothing between two jobs removes
what the previous one left behind: KinD clusters that outlived their job, every
image pulled or built, the BuildKit cache, and the runner's own `_work` tree.
GitHub's hosted runners sidestep this by throwing the whole VM away after every
job; a persistent runner has to reclaim explicitly, and a KinD workload reaches
a full `/var/lib/docker` within a few dozen jobs.

Every instance therefore gets a **disk guard**, installed by `install.sh` and on
by default. It works on three levels.

**1. Bounded logs.** Container logs are the one thing `docker system prune`
never reclaims — the log of a running container belongs to a container that
still exists. `/etc/docker/daemon.json` caps them at 3 × 10 MiB per container,
which matters most under KinD, where every node is a long-lived container
logging kubelet and containerd chatter. That cap is written with the rest of the
Docker daemon config, so it holds even with the guard off; the journal is capped
the same way (`SystemMaxUse=500M`), and that one is the guard's. An existing
`daemon.json` is never rewritten — a broken one keeps `dockerd` from starting at
all, which is worse than an uncapped log — so the script says it left yours
alone.

**2. Reclaim after every job.** The runner itself invokes the guard through its
job hooks (`ACTIONS_RUNNER_HOOK_JOB_STARTED` / `_COMPLETED`, registered in the
runner's `.env`). The post-job pass runs when the job's containers are garbage
by definition, so it deletes every KinD cluster, exited containers, and dangling
images without ever racing a live workload. It keeps tagged images, the tool
cache, and the Docker build cache up to `-disk-guard-build-cache-max` (20 GB by
default), so the next job stays fast; see
[What a job finds cached](#what-a-job-finds-cached). The pre-job pass
normally only looks: if the instance is *already* at the threshold before the
job starts, it reclaims first and warns in the job log — a job about to run out
of disk says so at the top of its own log instead of failing obscurely halfway
through. Neither hook can fail a job: both report what they did and exit zero.

**3. Escalation at the threshold.** Once usage of the filesystem holding
`/var/lib/docker` reaches `-disk-guard-threshold` (80% by default), the guard
stops being gentle. It first deletes the Go build cache entries no build has
used for two days. If that does not bring the usage below the threshold, it also
drops every unused image and volume, the whole build cache, the runner's
`_actions`/`_tool` caches, and purgeable packages. The next job re-downloads
them; that is the point where being slow beats being full.

In a job hook, that escalation stops after 60 seconds. A hook runs on the job's
clock: the runner counts it against the job's `timeout-minutes`, and GitHub has
no separate limit for hooks. Pruning a backlog of about 100 GB takes more than
ten minutes, enough to cancel a job whose steps all passed. When the time is up
the guard cancels the prune. Docker stops it between two objects, what is already
removed stays removed, and the next hook or the timer takes the rest. The runner
caches are cleared only by a pass that still has time left. Deleting the
finished job's KinD clusters is never cut short, because a half-deleted cluster
would fail the next job's `kind create cluster`. The cost is that a busy runner
with a large backlog can stay above the threshold for several jobs. Each of
them then gives up at most about a minute at its start and another at its end,
and the pre-job warning says so in the job log.

A systemd timer (`ogrm-disk-guard.timer`, firing every `-disk-guard-interval`,
15m by default) is the safety net for jobs whose completed hook never ran — a
cancelled job, a runner crash, a reboot — for a disk that fills during one
long job, and for the backlog a hook ran out of time for. While a job is in
flight the timer only takes what cannot belong to that job (entries older than
two hours, no cluster deletions); with the runner idle it does the full pass,
without a time limit, since no job waits on it. Below the threshold it reclaims
nothing.

**Where the space is.** The usage line says how full the filesystem is, not
what fills it, so the guard also keeps a breakdown: the largest directories on
the filesystem that holds `/var/lib/docker`, down to four levels below its
mount point, and Docker's own accounting from `docker system df`. The pre-job
hook prints the stored breakdown into every job's log, right after the usage
line. An example, with invented numbers:

```text
[ogrm-disk-guard] /var/lib/docker: 118G of 193G used (62%), 75G free
[ogrm-disk-guard] breakdown of /, measured 2026-11-18T03:12:07Z with no job running: 118G used, 116.2G in files
[ogrm-disk-guard]   109.3G /var
[ogrm-disk-guard]   108.9G /var/lib
[ogrm-disk-guard]   108.1G /var/lib/docker
[ogrm-disk-guard]   71.0G /var/lib/docker/volumes
[ogrm-disk-guard] docker: Images 14.2GB (13.1GB (92%) reclaimable), Containers 0B (0B (0%) reclaimable), Local Volumes 71GB (71GB (100%) reclaimable), Build Cache 0B (0B reclaimable)
```

Walking the filesystem takes minutes and competes with a job for IO, so a hook
never measures; it only prints what is stored, and the header line carries the
time it was measured. The timer measures, and only while no job runs: after
every full reclaim, and otherwise once the stored breakdown is more than six
hours old. `du` and `docker system df` run at idle CPU and IO priority and are
each cut off after ten minutes, and the breakdown then says so instead of
listing directories. A runner that is busy at every timer tick keeps its last
breakdown. The breakdown lives on the `/run` tmpfs, so after a reboot the hook
prints `breakdown: not measured yet` until the timer's first pass, five minutes
after boot.

The directory sizes are `du`'s, in GiB; Docker's figures are its own, in
decimal GB. The header puts the used space `df` reports next to what `du`
found in files. A gap between the two is space no directory accounts for, such
as files deleted while a process still holds them open. Directory names are
written by jobs and printed into another job's log, so every character outside
letters, digits, and `._/+@=,-` is shown as `?`. A job step can measure a fresh
breakdown at the moment it fails, with its job still running:

```yaml
- if: failure()
  run: sudo -n /opt/ogrm/disk-guard.sh breakdown
```

That step runs on the job's clock, for up to twice ten minutes on a filesystem
too large to walk.

On an instance:

```shell
sudo /opt/ogrm/disk-guard.sh report      # what the guard sees right now
sudo /opt/ogrm/disk-guard.sh breakdown   # measure where the space is, now
sudo /opt/ogrm/disk-guard.sh timer       # force a check instead of waiting
journalctl -u ogrm-disk-guard            # what it has reclaimed and measured
```

`-no-disk-guard` skips all of it — no log caps, no hooks, no timer — for when
you manage the runner's disk yourself. The guard runs as root (it vacuums the
journal and the apt cache) and the hooks run as the runner user, so a sudoers
drop-in lets that one user call exactly the one root-owned guard script.

If the guard reclaims after every job and the disk *still* runs out, read the
breakdown in the failed job's log first: it shows what holds the space the
guard does not reclaim. When that space belongs to the workload, the workload
needs more room than the volume has: raise `-volume-size` for the instances you
create next. Existing instances keep the volume they were built with, so
replacing them (or growing the fleet) is what changes it.

### What a job finds cached

An instance lives on between jobs, so a job finds what earlier jobs on the same
instance left behind. Nothing is shared between instances, and a rebuild
(`ogrm update`) starts empty.

| Cache | Kept between jobs | Dropped |
| --- | --- | --- |
| Go modules (`~/go/pkg/mod`) | yes | never by the guard |
| Go build cache (`~/.cache/go-build`) | yes | by Go after five days without use; at the threshold after two |
| Tagged Docker images | yes | at the threshold, when unused |
| Docker build cache, with its `RUN --mount=type=cache` mounts | up to `-disk-guard-build-cache-max` | beyond that limit after every job; all of it at the threshold |
| Toolchains from `setup-go` and the like (`_tool`) | yes | at the threshold |
| Images inside a KinD cluster | no | with the cluster |

The build cache limit covers Docker's built-in builder. A builder that
`docker/setup-buildx-action` creates with its default `docker-container` driver
keeps its cache in a container of its own and deletes it at the end of the job;
set `driver: docker` in that step to build with the cache the instance keeps.

## Package upgrades on the instances

Unattended upgrades are off on every instance, because a package upgrade under
a running job can stop that job. Ubuntu runs needrestart after every dpkg run,
and under APT it restarts each service that still uses an upgraded library, the
runner service among them. On 2026-11-17 the runner service was stopped under
two running jobs, on two hosts eight minutes apart, inside the 06:00 to 07:00
UTC window of Ubuntu's daily upgrade (`apt-daily-upgrade.timer`). The host logs
that would prove the upgrade was the trigger were never read. With the upgrade
off and the runner exempt from needrestart, the cause is gone either way.

`install.sh` writes two files for this, before its own first `apt-get`, with
the disk guard on or off:

- `/etc/apt/apt.conf.d/99-ogrm-no-unattended-upgrades` sets
  `APT::Periodic::Unattended-Upgrade "0"`. It sorts after the image's
  `20auto-upgrades`, so its value wins. `APT::Periodic::Update-Package-Lists`
  stays on: the package lists keep refreshing, so a job's own `apt-get install`
  does not meet stale ones.
- `/etc/needrestart/conf.d/99-ogrm-runner.conf` tells needrestart never to
  restart a unit matching `actions.runner.*`. That covers the dpkg runs that
  remain: the disk guard's `apt-get autoremove` after a job, and a job's own
  `sudo apt-get install`.

An instance has its packages upgraded when it is built (step 1 under
[What it creates](#what-it-creates)) and again every time
[`ogrm update`](#update) rebuilds it. Its patch level is as old as its last
rebuild, so rolling `update` through the fleet is how it gets patched. There is
no flag to keep unattended upgrades on; removing the apt file on a host turns
them back on there.

Instances built before this change keep unattended upgrades until they are
rebuilt.

## Reaching the instances through plexd

The instances have a private IP only, so without more the way onto one is a
jump host on the tenant network. With `-plexd-api`, `create` and `update`
install [plexd](https://github.com/plexsphere/plexd) on every instance they
build and enrol it as a Node of a plexsphere Project. The instance is then
reachable through the plexsphere control plane — `plexctl ssh`, or the
console's terminal — with no floating IP, no inbound rule, and no jump host:
plexd connects out to the control plane, and a session runs over that
connection.

cloud-init runs the embedded `install-plexd.sh` ahead of `install.sh`, so an
instance can be reached while its runner is still being installed, and also
when that install fails. The script follows the cloud-init document
plexsphere's provisioning broker renders for the machines it provisions:

1. it adds the control plane's CA to the system trust store, when
   `-plexd-ca-file` gave one,
2. downloads plexd for the instance's architecture from the control plane's
   mirror (`<plexd-api>/downloads/plexd`) and installs it only when it matches
   the published checksum,
3. installs plexd's own systemd unit and starts it. The unit registers the
   instance with the bootstrap token in the background, and empties the token
   file once the token is spent. It is enabled, so plexd runs again after the
   reboot that ends cloud-init.

Unlike the broker's document, the script does not run `plexd join` itself:
join does not return while the token is over its rate limit, and the runner's
install would wait behind it.

Each instance adopts a Resource of its own in the Project. Its handle, which is
also the Node's name, is the instance name followed by the first eight
characters of its nova server id: `ogrm-acme-001-3f2a9c1b`. The suffix is
needed because plexsphere binds one Node to one Resource and `update` rebuilds
an instance under the same name: a handle of the name alone would resolve to
the Resource of the previous build, whose Node still exists, and plexsphere
would refuse the registration. `create` and `update` print the handle of every
instance they build.

### A permanent bootstrap token

One token serves the whole fleet, every later scale-up, and every rebuild, so
it must never run out: issue it under a bootstrap token policy without a
redemption limit and without a maximum lifetime, and without an expiry. The
policy needs `manage` on the Project, the token `deploy`:

```shell
plexctl bootstrap-token policy create --project <project-uuid>   --name ogrm-runners   --max-redemptions unlimited --max-lifetime unlimited   --rate-limit 20/1h
plexctl bootstrap-token issue --project <project-uuid>   --kind node --env-prefix lab --policy ogrm-runners --never-expires   --description "ogrm runner fleet acme"
```

The rate limit bounds what a leaked token can enrol before it is revoked (see
the [security note](#security-note-tokens-in-user-data)); keep it above the
number of instances one run builds. A registration over the limit is not lost:
plexd waits in the background until the window has room and registers then,
while the runner installs and comes up regardless. The command shows the
`psb_…` plaintext once; keep it in a file only you can read:

```shell
(umask 077 && cat > ~/.ogrm-plexd-token)   # paste the token, then Ctrl-D
```

### Usage

```shell
bin/ogrm create -name acme -count 2   -plexd-api https://plexsphere.example.org   -plexd-project <project-uuid>   -plexd-token-file ~/.ogrm-plexd-token
```

| Flag                  | Default                         | Meaning                                    |
| --------------------- | ------------------------------- | ------------------------------------------ |
| `-plexd-api`          | *(none: no plexd)*              | base URL of the plexsphere control plane (`https`); turns plexd on |
| `-plexd-project`      | *(required with `-plexd-api`)*  | UUID of the Project the instances enrol into |
| `-plexd-token-file`   | `$OGRM_PLEXD_TOKEN`             | file holding the bootstrap token           |
| `-plexd-ca-file`      | *(public roots only)*           | PEM file with the CA the control plane's certificate chains to |
| `-plexd-download-url` | `<plexd-api>/downloads/plexd`   | where the instances download plexd from    |

The token is read from the file, or from `OGRM_PLEXD_TOKEN` without one, never
from the command line, and ogrm never prints it. Every value is checked before
the first cloud call: both URLs `https`, the Project a UUID, the token one plexd
accepts, and the CA file certificates only (no private key), at most 16 KiB.
A plexd flag without `-plexd-api` is an error rather than ignored.

The plexd flags apply to the instances a run builds, like the disk guard flags.
`update` cannot read them back from an instance, since the token and the CA are
recorded nowhere, so pass them to every `update` that should keep plexd. When
an instance it rebuilds was enrolled and `-plexd-api` is missing, the plan says
so before anything happens:

```
  ! ogrm-acme-001 enrolled with plexd (project 019a0816-…); without -plexd-api its rebuild does not
```

### Logging in

```shell
plexctl node list --project <project-uuid>    # NAME ogrm-acme-001-3f2a9c1b, its RESOURCE_ID, REACHABILITY
plexctl ssh --project <project-uuid> --resource-id <resource-id> --login-user ubuntu
```

The console's Project page lists the same Nodes and opens a terminal on them.
On the instance, the `[ogrm-plexd]` lines in `/var/log/cloud-init-output.log`
trace the install; `journalctl -u plexd` shows the registration, as a
`registered` line with the `node_id` and `mesh_ip`, or the wait on the rate
limit.

### Nodes left behind

ogrm holds no plexsphere credentials, so it never removes a Node. Every
instance that goes away — `delete`, a scale-down, an `ERROR` instance `create`
replaces, every instance `update` rebuilds — leaves its Node enrolled and
unreachable. Instances record their Project in the `ogrm:plexd-project`
[metadata](#labels), so these commands print the handles of the Nodes they
leave behind. Remove each one together with the Resource it adopted:

```shell
plexctl node list --project <project-uuid>
plexctl resource delete <resource-id> --yes
```

### In the plexsphere lab

The lab's control plane sits behind the lab's private CA, under a nip.io host
name. Fetch the CA, compare its fingerprint with the one the lab's bootstrap
printed, and pass it along; plexctl on your own machine needs it too:

```shell
curl -fsSLo lab-ca.crt http://ca.<ip-dashed>.nip.io/lab-ca.crt
openssl x509 -in lab-ca.crt -noout -fingerprint -sha256
SSL_CERT_FILE=lab-ca.crt plexctl login --server https://plexsphere.<ip-dashed>.nip.io --domain lab
# ... the policy and the token as above, each plexctl call with SSL_CERT_FILE=lab-ca.crt ...

bin/ogrm create -name lab -count 1   -plexd-api https://plexsphere.<ip-dashed>.nip.io   -plexd-project <project-uuid>   -plexd-ca-file lab-ca.crt   -plexd-token-file ~/.ogrm-plexd-token

SSL_CERT_FILE=lab-ca.crt plexctl node list --project <project-uuid>
```

A Project of its own keeps the runners' Nodes and their token apart from the
lab's other machines: `plexctl project create --slug ogrm-runners
--display-name "ogrm runners" --sub-range-cidr <free /24 in 10.64.0.0/16>`. The
instances need outbound TCP 443 to the lab's address, which the router's
gateway gives them.

## Naming scheme

Every resource shares the prefix `ogrm-<name>-`, which together with the
[labels](#labels) below is how `delete` and `list` discover what a deployment
owns. `<name>` is the value of `-name` — `acme` in the examples below.

| Resource              | Name                |
| --------------------- | ------------------- |
| Network               | `ogrm-acme-net`     |
| Subnet                | `ogrm-acme-subnet`  |
| Router                | `ogrm-acme-router`  |
| Keypair               | `ogrm-acme-key`     |
| Instance *n* + volume | `ogrm-acme-NNN`     |

Shared infrastructure exists once per deployment and is named by role; the
per-instance instances and their boot volumes carry a zero-padded counter
(`001`, `002`, …). A server and its boot volume share the same name.

The leading `ogrm` token is configurable with `-prefix` (default `ogrm`). Pass
the same `-prefix` to `list` and `delete` that you used for `create`, since it
is part of the prefix those commands match on.

## Labels

Beyond its name, every resource `create` builds is stamped with four labels, so
a resource can be traced back to its deployment without anyone parsing a name:

| Label          | Value                                       |
| -------------- | ------------------------------------------- |
| `ogrm:fleet`   | the `-prefix` token, e.g. `ogrm`            |
| `ogrm:cluster` | the `-name` token, e.g. `acme`              |
| `ogrm:role`    | `network`, `subnet`, `router`, `server`, or `volume` |
| `ogrm:index`   | the instance counter (`004`), on instances and boot volumes only |

The key namespace is always `ogrm:`, whatever `-prefix` you use: a project-wide
scan has to name one key up front, so the fleet prefix travels in the value.

OpenStack has no single labelling mechanism, so each resource carries the set
through whatever its API offers.

| Resource                  | Carried as              | Visible with                          |
| ------------------------- | ----------------------- | ------------------------------------- |
| Network, subnet, router   | Neutron tags            | `openstack network show ogrm-acme-net` |
| Instance                  | Nova server tags        | `openstack server show ogrm-acme-001` |
| Boot volume               | Cinder volume metadata  | `openstack volume show ogrm-acme-001` |
| Keypair                   | *(nothing)*             | name only                             |

Nova keypairs support neither tags nor metadata, so a keypair stays identified
by its name alone.

Instances carry up to three more entries as Nova server metadata rather than
tags, because each value easily overflows the 60-character tag limit:

| Metadata             | Value                                                     |
| -------------------- | --------------------------------------------------------- |
| `ogrm:repo`          | the GitHub URL the instance's runner registered against   |
| `ogrm:labels`        | the extra runner labels it was created with (`-labels`), if any |
| `ogrm:plexd-project` | the plexsphere Project its plexd enrolled into (`-plexd-project`), if any |

The repository is what lets `delete` [deregister the runners](#delete) without
being told where they live; both are what lets [`update`](#update) rebuild an
instance as it was. The plexd Project is what lets `delete`, `create`, and
`update` name the [plexd Nodes they leave behind](#nodes-left-behind). Instances created by an older `ogrm` have neither; pass
`-repo` to `delete` for those, and `-labels` to `update` if they had any.

Instances and volumes get their labels in the create call itself. Networks,
subnets, and routers are tagged by a second call right after they are created,
because Neutron takes no tags at create time. Discovery is therefore the union
of both anchors — labels *and* name prefix — so a run interrupted between those
two calls still leaves a network `delete` can find and remove. The same union is
why a deployment created before labelling existed keeps working unchanged.

Nothing labels a resource after the run that created it. A deployment from
before this scheme, or one whose tag call failed, stays fully usable through
`-name` but does not appear in `list -all`; recreating it labels it.

Because the name prefix stays an anchor, a resource someone created by hand
under a matching name is still discovered, and still deleted. `list` and the
`delete` preview mark anything they matched on the name alone, so you see it
before confirming:

```
  ! matched by name only, not by label: ogrm-acme-007
    Either older than labelling, or created by hand under a colliding name.
    delete removes them with the rest; re-creating the deployment labels them.
```

Tagging instances at create time needs **Nova microversion 2.52** (available
since Queens, 2018). `ogrm` checks the compute service's version document when
it connects and fails with a message naming the requirement if the cloud cannot
serve it.

## Prerequisites

- **Docker** to build: `make` runs Go in a `golang` container. With
  `LOCAL=1` it uses a host **Go 1.26** toolchain instead.
- **OpenStack credentials** for a project with quota for the resources above
  and access to the external network (`public`). The tool authenticates with
  the ambient credentials, exactly like `python-openstackclient`:
  - a `clouds.yaml` entry selected with `OS_CLOUD` (or `-cloud <name>`), or
  - the `OS_*` environment variables (`OS_AUTH_URL`, `OS_USERNAME`, …).

  With none of those set, the tool defaults to the `clouds.yaml` entry named
  `openstack`, so a single-entry `clouds.yaml` works without `OS_CLOUD`.
- **GitHub CLI (`gh`)** authenticated with `gh auth login`, using a token that
  can administer the repository's (or org's) self-hosted runners. `create` mints
  one short-lived registration token per instance it *creates* through `gh api`,
  so you never fetch a token by hand. (A fresh fleet of `N` mints `N`; growing an
  existing fleet mints one per added instance; shrinking mints none.) To skip
  `gh` entirely, supply the tokens yourself with `-token` (one per new instance);
  fetch those under *Settings → Actions → Runners → New self-hosted runner*. Each
  token is short-lived (about an hour), so the fleet is created right after.
  `delete` uses the same session to [deregister the runners](#delete) again;
  `-keep-runners` skips that, and with it `gh`. [`update`](#update) needs
  `gh` for all three: to see whether a runner is busy, to deregister it, and to
  mint the token for its replacement.

## Build

```shell
make build                # -> bin/ogrm
make test                 # every unit test (Go, the disk guard, the upgrade config)
make test-go              # only the Go tests
make test-disk-guard      # only the disk guard's decision table
make test-upgrade-config  # only the parse of the needrestart and apt files
make vet
```

Every `go` call runs in a throw-away `golang` container whose tag follows the
`go` directive in `go.mod`, so the host needs Docker, but no Go toolchain.
The module and build caches live in the Docker volume `ogrm-go-cache`, so only
the first build downloads and compiles everything. `make build` builds for the
operating system and architecture it runs on, with cgo off, so `bin/ogrm` is a
static binary that runs on the machine that built it, macOS included.

```shell
make build LOCAL=1                     # use the host's Go instead
make build GOOS=linux GOARCH=arm64     # cross-compile
make build CONTAINER_ENGINE=podman     # Podman instead of Docker
docker volume rm ogrm-go-cache         # drop the caches
```

Rootless Podman also needs `CONTAINER_RUN_ARGS=--userns=keep-id`, so the
container writes into the checkout as you. `make lint` and the shell tests
still run on the host.

Or install the command straight into your Go bin directory. Note that `go
install` names the binary after the last element of the module path, so rename
it to `ogrm` afterwards if you want the short name on your `PATH`:

```shell
go install github.com/b42labs/openstack-github-runner-manager@latest
mv "$(go env GOPATH)/bin/openstack-github-runner-manager" "$(go env GOPATH)/bin/ogrm"
```

## Usage

### Create

```shell
# Provision a fresh two-instance fleet (prompts for the repo URL, mints one
# token per instance via gh):
bin/ogrm create -name acme -count 2

# Grow it to three later — only the one new instance (ogrm-acme-003) gets a
# freshly minted token; the existing two are reused untouched:
bin/ogrm create -name acme -count 3

# Shrink it back to one — ogrm-acme-003 then -002 are removed from the top;
# no repo or token is needed:
bin/ogrm create -name acme -count 1

# Bypass gh and supply your own tokens (one per instance being created):
bin/ogrm create \
  -name acme \
  -count 2 \
  -repo https://github.com/acme/example \
  -token <TOKEN_1> -token <TOKEN_2> \
  -yes
```

The repository URL is prompted for if `-repo` is omitted. Registration tokens
are minted automatically through `gh` — one per instance being created — unless
you pass them with `-token` (one per new instance), which skips `gh` entirely.
The command first discovers the current state, prints the reconcile plan — what
it will reuse, add, and remove — and asks for confirmation before it changes
anything (skip with `-yes`). See [Reconcile semantics](#reconcile-semantics) for
how the plan is computed.

Key flags (`create -h` for the full list):

| Flag                  | Default              | Meaning                                    |
| --------------------- | -------------------- | ------------------------------------------ |
| `-name`               | *(required)*         | deployment name (e.g. `acme`)        |
| `-prefix`             | `ogrm`                | leading token of every resource name       |
| `-count`              | `1`                  | desired number of runner instances (the fleet is grown or shrunk to match) |
| `-image`              | `Ubuntu 24.04`       | source image for the boot volume of new instances |
| `-flavor`             | `SCS-4V-8`           | instance flavor for new instances          |
| `-external`           | `public`             | external network for the router gateway    |
| `-subnet-cidr`        | `192.168.200.0/24`   | private subnet CIDR                        |
| `-dns`                | `9.9.9.9,149.112.112.112` | subnet DNS nameservers                |
| `-volume-size`        | `100`                | boot volume size in GiB                    |
| `-volume-type`        | `ssd`                | Cinder volume type for the boot volume     |
| `-labels`             | *(none)*             | extra runner labels, comma-separated       |
| `-keep-volumes`       | `false`              | keep boot volumes when an instance is deleted |
| `-no-disk-guard`      | `false`              | do not install the [disk guard](#keeping-the-disk-from-filling-up) on the new instances |
| `-disk-guard-threshold` | `80`               | percent used at which the guard also discards image, build, and tool caches |
| `-disk-guard-build-cache-max` | `20`         | Docker build cache in GB the guard leaves for the next job |
| `-disk-guard-interval`  | `15m`              | how often the guard's timer re-checks (the per-job hooks run regardless) |
| `-plexd-api`, `-plexd-project`, `-plexd-token-file`, `-plexd-ca-file`, `-plexd-download-url` | *(no plexd)* | install plexd on the new instances, see [Reaching the instances through plexd](#reaching-the-instances-through-plexd) |
| `-availability-zone`  | *(cloud default)*    | AZ for volumes and instances               |
| `-cloud`              | `OS_CLOUD`, else `openstack` | `clouds.yaml` entry to use          |
| `-connect-timeout`    | `10s`                | per-attempt timeout for connecting to OpenStack |
| `-connect-attempts`   | `3`                  | connection attempts before giving up on a timeout |
| `-yes`                | `false`              | skip the confirmation prompt               |

The `-connect-timeout` / `-connect-attempts` flags are honoured by `create`,
`list`, and `delete`. Establishing the connection is bounded by
`-connect-timeout`; if an attempt times out it is retried up to
`-connect-attempts` times, after which the command exits with an error. A
non-timeout failure (bad credentials, unknown cloud) is not retried — it fails
immediately.

### List

```shell
bin/ogrm list -name acme     # one deployment
bin/ogrm list -all           # every deployment in the project
```

With `-name`, shows every resource that deployment owns, including which ones
are missing — useful to inspect a partial create, or to spot an instance stuck
in `ERROR`, before re-running `create` (which replaces it) or deleting. Each
instance is shown with its flavor, zone, and labels, and each boot volume with
its size, type, and source image, which is the shape [`update`](#update) keeps.

With `-all`, asks the cloud which deployments carry the `ogrm:fleet` label (see
[Labels](#labels)) and prints each one in the same shape. This is how you find
deployments whose names nobody wrote down; `-name` cannot, because it needs the
name before it can look. Pass `-prefix` if the deployments were created with a
non-default one. The two flags are mutually exclusive.

`-all` sees only labelled resources, so a deployment created before labelling
existed is not listed. Reach it with `-name`.

| Flag                | Default              | Meaning                                    |
| ------------------- | -------------------- | ------------------------------------------ |
| `-name`             | *(none)*             | deployment to list; required unless `-all` |
| `-all`              | `false`              | list every labelled deployment under `-prefix` |
| `-prefix`           | `ogrm`               | leading token the resources were created with |
| `-cloud`            | `OS_CLOUD`, else `openstack` | `clouds.yaml` entry to use          |

### Update

```shell
bin/ogrm update -name acme                       # rebuild every instance, one at a time
bin/ogrm update -name acme -image "Ubuntu 24.04" # same, from a named image
bin/ogrm update -name acme -only 2,3             # only ogrm-acme-002 and -003
bin/ogrm update -name acme -idle-timeout 2h -yes # unattended, bounded wait
```

`update` rolls a fresh build through an existing deployment without changing
its size. It rebuilds the instances **one at a time, in ascending order**, and
for each one:

1. **waits until the runner is idle** — it polls GitHub every `-poll-interval`
   (30s) until the runner named like the instance reports not busy. A running
   job is never interrupted; by default the wait has no limit (`-idle-timeout`
   bounds it). A name GitHub does not know at all (a build that never
   registered, or an earlier update that died half-way) needs no wait;
2. **deregisters the runner** from GitHub. This happens *before* the instance
   is deleted: GitHub refuses to remove a runner that is busy, so a job that
   starts between the idle check and the deregistration is caught rather than
   killed, and the loop goes back to waiting;
3. **deletes the instance and its boot volume**, then **creates the same
   index again** from a fresh boot volume, with a registration token minted at
   that moment (a token minted up front would expire during a long wait);
4. **waits for the new runner to come online**, up to `-ready-timeout` (30m),
   before moving on. So at most one runner is out of service at any time, and
   an image that fails to boot into a working runner stops the rollout on the
   first instance instead of being rolled through the whole fleet
   (`-ready-timeout 0` skips this wait).

Each rebuilt instance **keeps the shape of the one it replaces**: its flavor
and availability zone (read from nova), its boot volume's size, type, and
source image (read from cinder), and its extra runner labels (recorded on the
instance at create time, see [Labels](#labels)). So an update with no further
flags means exactly "the same machine, freshly built": the current state of
that image name, the current `install.sh`, and the latest release of every
tool it installs. The same per-instance flags `create` takes (`-image`,
`-flavor`, `-volume-size`, `-volume-type`, `-labels`, `-availability-zone`)
override one property on every instance being rebuilt and leave the others as
each instance had them; a property that can be read from neither the instance
nor a flag — an instance created before ogrm recorded its labels, or a
counter in `-only` whose instance is gone — falls back to `create`'s default.
The disk guard settings are not read back from an instance and follow the
`-disk-guard-*` flags, on by default as for `create`. The plexd settings follow
the `-plexd-*` flags the same way, off without them; the plan warns about every
instance that was enrolled with plexd and whose rebuild will not be (see
[Reaching the instances through plexd](#reaching-the-instances-through-plexd)). The command prints the
plan — which instances, in which order, and the exact shape each one is
rebuilt with — and asks for confirmation before it starts (skip with `-yes`).

The runners are looked up in, and the rebuilt ones registered against, the
repository the instances recorded when they were created (the `ogrm:repo`
[metadata](#labels)); `-repo` overrides it. Instances that recorded different
repositories cannot be updated as one batch without `-repo` saying which one
wins, and instances that recorded none prompt for it.

An update that stops part-way — a rebuild that fails, a runner that never
comes online, Ctrl-C — leaves the instances it finished updated and the rest
untouched, and the error names how to continue: `update -name acme -only N,…`
with the outstanding counters. A counter named in `-only` whose instance is
already gone (the update died between the delete and the rebuild) is created
again rather than skipped, so that resume works; a leftover volume under its
name is deleted, never reused. `update` needs the deployment's network, subnet,
and router to exist; a deployment missing one of them is repaired with
`create` first.

| Flag              | Default                       | Meaning                                    |
| ----------------- | ----------------------------- | ------------------------------------------ |
| `-name`           | *(required)*                  | deployment to update                       |
| `-only`           | *(every instance)*            | comma-separated instance counters to rebuild (`2,3` or `002,003`) |
| `-repo`           | *(recorded on the instances)* | GitHub repository the runners belong to    |
| `-poll-interval`  | `30s`                         | how often GitHub is asked whether a runner is idle or online |
| `-idle-timeout`   | `0` (no limit)                | give up on an instance whose runner stays busy this long |
| `-ready-timeout`  | `30m`                         | how long to wait for a rebuilt runner to come online (`0` = do not wait) |
| `-image`, `-flavor`, `-volume-size`, `-volume-type`, `-labels`, `-availability-zone` | *(kept from each instance)* | override that one property on every rebuilt instance |
| `-disk-guard-*`, `-no-disk-guard` | *(as for `create`)*  | disk guard settings for the rebuilt instances |
| `-plexd-*`        | *(no plexd)*                  | install plexd on the rebuilt instances, as for `create` |
| `-prefix`         | `ogrm`                        | leading token the resources were created with |
| `-cloud`          | `OS_CLOUD`, else `openstack`  | `clouds.yaml` entry to use                 |
| `-yes`            | `false`                       | skip the confirmation prompt               |

### Delete

```shell
bin/ogrm delete -name acme        # confirms first
bin/ogrm delete -name acme -yes    # no prompt
bin/ogrm delete -name acme -repo https://github.com/acme/example  # older deployment
bin/ogrm delete -name acme -keep-runners                          # cloud side only
bin/ogrm delete -name acme -only 2        # just ogrm-acme-002 and its runner; the rest stays
```

`delete` discovers resources by their labels and their name prefix, then removes
them in reverse dependency order: instances → boot volumes → router (interfaces
detached) → subnet → network → keypair. It waits for each instance to disappear and then for its
boot volume to detach and become `available` (or to vanish, when
`delete_on_termination` removed it with the instance) before deleting the
volume — otherwise Cinder rejects the delete while the volume is still
attached. Each step tolerates an already-missing resource, so a failed or
partial `create` is cleaned up by re-running `delete`. If `create` fails midway
it prints exactly this hint.

After the teardown, `delete` also deregisters the deployment's runners from
GitHub through `gh`. It looks in the repository each instance recorded when it
was created (the `ogrm:repo` [metadata](#labels)) and removes every runner
there named exactly `ogrm-<name>-NNN`. That includes runners an earlier
scale-down left behind offline; a sibling deployment's runners and ones
registered by hand are never touched. The preview lists the runners next to the
cloud resources, so one confirmation covers both.

- **Older deployments** recorded no repository, so their runners stay
  registered unless you name it with `-repo`. When given, `-repo` is the only
  repository `delete` looks in.
- **Runners mid-job**: GitHub may refuse to remove a runner it still counts as
  busy with the job its instance was killed in. `delete` deregisters the rest,
  names the refused ones, and exits non-zero. Once their jobs have ended,
  re-run `delete -name acme -repo <url>` (it works even when the cloud side is
  already gone), or remove them under *Settings → Actions → Runners*.
- **No GitHub access**: the runners are looked up before anything is deleted,
  because the instances' metadata is the only record of where they live. If
  `gh` cannot list them, `delete` stops with nothing deleted; pass
  `-keep-runners` to delete the cloud side only.

#### Deleting single instances

`delete -only 2,3` removes just the named instances instead of the whole
deployment: each one's instance and boot volume are deleted and its runner is
deregistered, in the same order as above, while the network, subnet, router,
keypair, and every other instance stay exactly as they are. Counters take the
same forms as for `update` (`2`, `002`, or `ogrm-acme-002`). The preview lists
what is under each counter; a counter whose instance is already gone still
sweeps a runner left registered under its name, and one with nothing anywhere
is a no-op. `-repo` and `-keep-runners` apply as for a whole delete.

Unlike a scale-down, which only ever removes from the top, `-only` leaves a gap
in the numbering. The desired instance set of `create` is always `001..count`,
so the next `create -name acme -count 5` rebuilds `002` from a fresh volume,
which is also the way to bring the instance back; `update -name acme -only 2`
does the same right away. A `create` whose `-count` is below the gap does not
fill it, and removes every instance above the count as surplus, as always.

The runner is not waited for: a job running on the instance dies with it,
exactly as in a whole delete. To replace an instance without interrupting its
job, use [`update`](#update), which waits until the runner is idle.

| Flag            | Default                       | Meaning                                    |
| --------------- | ----------------------------- | ------------------------------------------ |
| `-name`         | *(required)*                  | deployment to delete                       |
| `-only`         | *(the whole deployment)*      | comma-separated instance counters to delete instead (`2,3` or `002,003`); the rest of the deployment stays |
| `-repo`         | *(recorded on the instances)* | GitHub repository to deregister the runners from |
| `-keep-runners` | `false`                       | leave the runners registered with GitHub   |
| `-prefix`       | `ogrm`                        | leading token the resources were created with |
| `-cloud`        | `OS_CLOUD`, else `openstack`  | `clouds.yaml` entry to use                 |
| `-yes`          | `false`                       | skip the confirmation prompt               |

## Security note: tokens in user-data

The per-instance registration token is written into the instance's cloud-init
user-data (in a root-only env file). User-data is readable from inside the
instance via the metadata service, so treat the token as exposed to anything
running on that VM. This is acceptable in practice because GitHub registration
tokens are single-use and expire within roughly an hour — they are spent during
`install.sh` and useless afterwards. Apart from the plexd token below, do
**not** repurpose this tool to inject long-lived secrets the same way.

The plexd bootstrap token is that exception, deliberately: it is long-lived and
shared by the whole fleet. It sits in every enrolled instance's user-data
(gzipped, in a root-only file plexd empties once the token is spent), and
the user-data stays readable from the metadata service for as long as the
instance lives — by every process on it, every workflow job included, no root
needed. Whoever can run a job on these runners can therefore read the token and
enrol machines of their own into the Project until the token is revoked. Use
plexd only on runners that run trusted code (no pull requests from forks), give
the fleet a Project of its own, keep the policy's rate limit, and revoke the
token when it is no longer needed
(`plexctl bootstrap-token revoke --project <project-uuid> --token-id <token-uuid>`).
A revoked token leaves the Nodes it enrolled enrolled; only new registrations
are refused.

The generated SSH private key is written to `ogrm-acme-key.pem` with `0600`
permissions and is git-ignored. Keep it safe; OpenStack returns the private key
only once, at creation time.

## Testing

The pure logic — the naming scheme, config validation, cloud-init rendering,
the reconcile diff (`PlanReconcile`), the GitHub token minting and runner
listing/deregistration (with a stubbed `gh`), and the prompt/flag handling — is
covered by unit tests. The create flow's decision logic (grow, shrink, gap-fill,
replace-broken, no-op, auto-mint) is covered by an integration test that drives
the command against a fake cloud, the delete flow's (which runners it
deregisters, from where, and only after the teardown) by one that adds a fake
GitHub, and the update flow's (waiting for a busy runner, retrying a
deregistration GitHub refused, rebuilding in order, stopping on a failed
rebuild or a runner that never comes online, resuming with `-only`) by one
whose fake cloud and fake GitHub change state as the loop acts on them.

The disk guard is shell, so it has its own test (`hack/test-disk-guard.sh`): it
extracts the guard body out of `install.sh`, points it at a throw-away
directory, and drives every subcommand with
`docker`/`kind`/`journalctl`/`apt-get`/`du` stubbed out, asserting which reclaim
steps run — and, just as importantly, which do not (no cluster deletions while a
job is in flight; no cache purge in the pre-job hook; no hook pruning past its
time budget; no image dropped when trimming the Go build cache was enough). Its
breakdown cases check that only an idle timer and the `breakdown` subcommand
measure, that the hooks print the stored result or say there is none, that a
failing `df`, `du`, or Docker is reported in words, and that a directory name
cannot carry a workflow command into the job log. It needs neither root nor
Docker.

The two package-management files `install.sh` writes have a test of their own
(`hack/test-upgrade-config.sh`). It extracts both from `install.sh`, evaluates
the needrestart snippet the way needrestart's own configuration loads it,
checks that the runner service is never selected for a restart while `docker`
keeps its stock exemption and other services do not gain one, and parses the
apt file with `apt-config` where the machine has it. It needs `perl`.

`install-plexd.sh` has one too (`hack/test-install-plexd.sh`). It runs the real
script against a throw-away directory with `curl`, `uname`,
`update-ca-certificates`, and `systemctl` stubbed out and a stand-in plexd
release, and checks the Resource handle it derives from the instance id, the
environment it leaves for plexd's unit to register with, that a binary failing
its checksum never lands, and that it never registers in the foreground, where
a rate-limited token would hold up the runner's install. It needs neither root
nor network. All three tests run as part of `make test`:

```shell
make test
```

The OpenStack adapter talks to a live cloud and is therefore exercised by a
manual smoke run rather than in CI. The run below provisions a fleet, grows it,
replaces an instance left in `ERROR`, shrinks it from the top, and tears it
down — exercising the full reconcile lifecycle end to end:

```shell
export OS_CLOUD=your-cloud
bin/ogrm create -name acme -count 1   # fresh: prompts for repo, mints 1 token via gh
bin/ogrm list   -name acme
# ... verify ogrm-acme-001 appears under Settings → Actions → Runners ...

bin/ogrm create -name acme -count 3   # grow: mints 2 new tokens via gh
bin/ogrm list   -name acme            # ... 001..003 present ...

# ... if any instance shows ERROR (e.g. ogrm-acme-002 failed to build) ...
bin/ogrm list   -name acme            # ... confirm the ERROR status ...
bin/ogrm create -name acme -count 3   # replace: deletes the ERROR instance + its
                                      # volume, then rebuilds that slot from a fresh volume

bin/ogrm update -name acme            # roll a fresh build through 001..003, one at a
                                      # time, each once its runner is idle
# ... every runner shows online again under Settings → Actions → Runners ...

bin/ogrm create -name acme -count 1   # shrink: removes 003, 002 from the top
# ... the two removed runners now show as offline in GitHub ...

bin/ogrm delete -name acme -yes       # also deregisters 001 and the two offline runners
# ... verify Settings → Actions → Runners lists no ogrm-acme-NNN any more ...
```
