#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
# SPDX-License-Identifier: BUSL-1.1
#
# install.sh
# ------------------------------------------------------------------------------
# Provisions a self-hosted GitHub Actions runner on a fresh Ubuntu VM that is
# capable of running KinD (Kubernetes in Docker).
#
#   - Docker CE *upstream* (download.docker.com), NOT the Ubuntu repo package
#   - kubectl + kind + helm + yq (latest releases each)
#   - The command-line toolbox a GitHub-hosted runner image ships and an Ubuntu
#     cloud image does not (git, python3, shellcheck, the archive formats)
#   - KinD-relevant kernel limits (inotify) and the chaos-mesh NetworkChaos
#     kernel modules, both set persistently
#   - DNS resolution that survives a lost packet: upstream queries over TLS and
#     a stale cache, so a job never ends up with an AAAA-only answer on a host
#     that has no IPv6 path (see section 8)
#   - A disk guard that reclaims space between jobs, so the runner does not
#     fill its filesystem with leftover KinD clusters and Docker layers
#   - No package management under a running job: unattended upgrades are off,
#     and needrestart never restarts the runner service (see section 1)
#   - Runner installed as a systemd service running as user "ubuntu"
#
# Usage (as root / via sudo):
#
#   sudo RUNNER_URL="https://github.com/<org>/<repo>" \
#        RUNNER_TOKEN="<REGISTRATION_TOKEN>" \
#        ./install.sh
#
# Get the REGISTRATION_TOKEN at:
#   Repo: Settings > Actions > Runners > New self-hosted runner
#   Org : Settings > Actions > Runners > New runner
# Note: the token is only valid for ~1 hour.
#
# Optional variables:
#   RUNNER_NAME    (default: hostname)
#   RUNNER_LABELS  (default: "self-hosted,linux,docker,kind")
#   RUNNER_GROUP   (default: "Default")
#   RUNNER_USER    (default: "ubuntu")
#   RUNNER_DIR     (default: /home/$RUNNER_USER/actions-runner)
#
#   DISK_GUARD_ENABLED    "true"/"false" (default: true) - install the disk
#                         guard, the log-size caps, and the job hooks
#   DISK_GUARD_THRESHOLD  1..99 (default: 80) - filesystem usage in percent at
#                         or above which the guard reclaims aggressively
#   DISK_GUARD_INTERVAL   seconds (default: 900) - how often the guard's
#                         systemd timer re-checks the filesystem
#   DISK_GUARD_PATH       (default: /var/lib/docker) - the path whose
#                         filesystem is watched
#   DISK_GUARD_BUILD_CACHE_MAX
#                         GB, >= 1 (default: 20) - how much Docker build cache
#                         the guard leaves for the next job
# ------------------------------------------------------------------------------

set -euo pipefail

# --- Configuration ------------------------------------------------------------
RUNNER_USER="${RUNNER_USER:-ubuntu}"
RUNNER_DIR="${RUNNER_DIR:-/home/${RUNNER_USER}/actions-runner}"
RUNNER_NAME="${RUNNER_NAME:-$(hostname)}"
RUNNER_LABELS="${RUNNER_LABELS:-self-hosted,linux,docker,kind}"
RUNNER_GROUP="${RUNNER_GROUP:-Default}"

# Where this script keeps everything it installs outside the runner directory:
# the disk guard and its job hooks.
OGRM_DIR="/opt/ogrm"

DISK_GUARD_ENABLED="${DISK_GUARD_ENABLED:-true}"
DISK_GUARD_THRESHOLD="${DISK_GUARD_THRESHOLD:-80}"
DISK_GUARD_INTERVAL="${DISK_GUARD_INTERVAL:-900}"
# The guard watches the filesystem that holds Docker's data root, because that
# is where a KinD runner's space actually goes. On a stock cloud image this is
# the root filesystem; with a separate Docker volume it follows that volume.
DISK_GUARD_PATH="${DISK_GUARD_PATH:-/var/lib/docker}"
DISK_GUARD_BUILD_CACHE_MAX="${DISK_GUARD_BUILD_CACHE_MAX:-20}"

# --- Preconditions ------------------------------------------------------------
if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Please run as root or via sudo." >&2
  exit 1
fi

if ! id "${RUNNER_USER}" &>/dev/null; then
  echo "ERROR: User '${RUNNER_USER}' does not exist." >&2
  exit 1
fi

: "${RUNNER_URL:?RUNNER_URL is not set (e.g. https://github.com/<org>/<repo>)}"
: "${RUNNER_TOKEN:?RUNNER_TOKEN is not set (registration token from the runner settings)}"

case "${DISK_GUARD_ENABLED}" in
  true|false) ;;
  *) echo "ERROR: DISK_GUARD_ENABLED must be 'true' or 'false' (got '${DISK_GUARD_ENABLED}')." >&2; exit 1 ;;
esac

if [[ "${DISK_GUARD_ENABLED}" == "true" ]]; then
  if [[ ! "${DISK_GUARD_THRESHOLD}" =~ ^[0-9]+$ ]] || (( DISK_GUARD_THRESHOLD < 1 || DISK_GUARD_THRESHOLD > 99 )); then
    echo "ERROR: DISK_GUARD_THRESHOLD must be an integer in 1..99 (got '${DISK_GUARD_THRESHOLD}')." >&2
    exit 1
  fi
  if [[ ! "${DISK_GUARD_INTERVAL}" =~ ^[0-9]+$ ]] || (( DISK_GUARD_INTERVAL < 60 )); then
    echo "ERROR: DISK_GUARD_INTERVAL must be an integer >= 60 seconds (got '${DISK_GUARD_INTERVAL}')." >&2
    exit 1
  fi
  if [[ ! "${DISK_GUARD_BUILD_CACHE_MAX}" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: DISK_GUARD_BUILD_CACHE_MAX must be an integer >= 1 GB (got '${DISK_GUARD_BUILD_CACHE_MAX}')." >&2
    exit 1
  fi
fi

# Detect architecture
case "$(uname -m)" in
  x86_64)  DEB_ARCH="amd64"; RUNNER_ARCH="x64" ;;
  aarch64) DEB_ARCH="arm64"; RUNNER_ARCH="arm64" ;;
  *) echo "ERROR: Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

echo "==> Starting setup for user '${RUNNER_USER}' (arch=${DEB_ARCH}) ..."

# --- 1) Base packages ---------------------------------------------------------
# build-essential supplies the C toolchain (gcc + libc headers). The
# Signing-Service pkcs11 KeyProvider links the cgo-based
# github.com/miekg/pkcs11 SDK under `-tags=pkcs11`; with no host C
# compiler in PATH, Go silently defaults to CGO_ENABLED=0, that adapter
# compiles to an empty package, and the workspace build-tag drift gate
# fails the `lint` job with `undefined: miekg.Ctx`.
#
# The rest is the toolbox a GitHub-hosted `ubuntu-latest` image ships and an
# Ubuntu cloud image does not. A workflow moved from a hosted runner to this one
# assumes these are simply on PATH and dies with exit code 127 when they are
# not:
#
#   git                 actions/checkout clones with it; without it the action
#                       falls back to a REST tarball and every later step that
#                       reads git state (describe, rev-parse, diff) breaks
#   python3             repository codegen and fixture checks invoke
#                       `python3 hack/*.py` directly (stdlib only - no pip/venv)
#   unzip zip xz-utils  the archive formats actions unpack their tool downloads
#                       and artifacts from
#   zstd                actions/cache compresses with zstd when it finds it on
#                       PATH and silently degrades to gzip when it does not
#   shell linting       the shell-lint make targets call shellcheck directly
#   ipset iptables      chaos-mesh NetworkChaos drives both inside the target
#                       pod's netns; section 7 loads the matching kernel modules
export DEBIAN_FRONTEND=noninteractive

# Package management must never stop a running job. Ubuntu runs needrestart
# after every dpkg run, and under APT it restarts each service that still maps
# an upgraded library - the runner service among them, which takes its job
# down with it. A dpkg run can land under a job three ways: the daily
# unattended upgrade, the disk guard's autoremove in the post-job hook, and a
# job's own `sudo apt-get install`. The first one is turned off: every instance
# is upgraded when it is built and again by every `ogrm update`. The runner unit
# is exempted from needrestart for the other two.
#
# Both files are written before this script's own first apt-get, so a re-run on
# a live host is covered too, and with the disk guard on or off.
# hack/test-upgrade-config.sh parses both, because a syntax error in either
# one breaks every later dpkg or apt-get run.
install -d -m 0755 /etc/needrestart/conf.d
cat > /etc/needrestart/conf.d/99-ogrm-runner.conf <<'NEEDRESTART'
# Generated by ogrm install.sh - do not edit; re-run install.sh instead.
# Restarting the runner service kills the job it is running. Never select it
# for a restart; it picks up upgraded libraries with the next rebuild.
$nrconf{override_rc}{qr(^actions\.runner\.)} = 0;
NEEDRESTART
cat > /etc/apt/apt.conf.d/99-ogrm-no-unattended-upgrades <<'APTCONF'
// Generated by ogrm install.sh - do not edit; re-run install.sh instead.
// A package upgrade under a running job can stop it. Instances are patched
// when they are built and again by every "ogrm update".
APT::Periodic::Unattended-Upgrade "0";
APTCONF

apt-get update -y
apt-get install -y \
  build-essential ca-certificates curl gnupg jq make tar \
  git python3 shellcheck unzip zip xz-utils zstd \
  ipset iptables

# --- 2) Install Docker CE upstream -------------------------------------------
echo "==> Installing Docker CE (upstream) ..."

# Remove any distro Docker packages that might exist (avoid conflicts)
for pkg in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
  apt-get remove -y "${pkg}" 2>/dev/null || true
done

# Set up the official Docker GPG key + repo (idempotent)
install -m 0755 -d /etc/apt/keyrings
if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
fi

UBUNTU_CODENAME="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"
echo \
  "deb [arch=${DEB_ARCH} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${UBUNTU_CODENAME} stable" \
  > /etc/apt/sources.list.d/docker.list

apt-get update -y
apt-get install -y \
  docker-ce docker-ce-cli containerd.io \
  docker-buildx-plugin docker-compose-plugin

# Docker Engine 29 makes the containerd image store the default on a fresh
# install, and there `docker save` exports an image's whole manifest index -
# including the platforms this host never pulled. `kind load docker-image`
# pipes that into `ctr images import --all-platforms`, which then dies on the
# first foreign manifest of every multi-arch image a job loads:
#
#   ctr: content digest sha256:<the arm64 manifest>: not found
#
# A runner meant to stand in for a GitHub-hosted one therefore stays on the
# classic image store, where `docker save` exports the one platform that is
# actually here.
#
# The log caps ride along in the same file: dockerd reads a single config, so
# writing it once here saves a second restart later. They matter most under
# KinD - container logs are the one thing `docker system prune` can never
# reclaim, because the log of a running container belongs to a container that
# still exists, and every KinD node is a long-lived container logging kubelet
# and containerd chatter.
if [[ -f /etc/docker/daemon.json ]]; then
  # Never merge into an operator's own daemon config: a broken daemon.json
  # keeps dockerd from starting at all, which is worse than either default.
  echo "    /etc/docker/daemon.json already exists; leaving it untouched."
  if ! jq -e '.features."containerd-snapshotter" == false' /etc/docker/daemon.json >/dev/null 2>&1; then
    echo "    WARNING: it does not set features.containerd-snapshotter to false."
    echo "    WARNING: 'kind load docker-image' then fails on every multi-arch image."
  fi
  echo "    Ensure it sets log-opts max-size/max-file, or container logs stay unbounded."
else
  install -d -m 0755 /etc/docker
  cat > /etc/docker/daemon.json <<'JSON'
{
  "features": {
    "containerd-snapshotter": false
  },
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
JSON
fi

# apt has already started dockerd, without the config above - so restart it
# rather than start it, and enable it for the reboot cloud-init does at the end.
systemctl enable docker
systemctl restart docker

# Add the user to the docker group
usermod -aG docker "${RUNNER_USER}"

echo "==> Docker version: $(docker --version)"

# --- 3) Install kubectl -------------------------------------------------------
echo "==> Installing kubectl ..."
KUBECTL_VERSION="$(curl -fsSL https://dl.k8s.io/release/stable.txt)"
curl -fsSL -o /usr/local/bin/kubectl \
  "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${DEB_ARCH}/kubectl"
chmod +x /usr/local/bin/kubectl
echo "==> kubectl: $(kubectl version --client --output=yaml | grep gitVersion | head -1 | tr -d ' ')"

# --- 4) Install kind ----------------------------------------------------------
echo "==> Installing kind ..."
KIND_VERSION="$(curl -fsSL https://api.github.com/repos/kubernetes-sigs/kind/releases/latest | jq -r .tag_name)"
curl -fsSL -o /usr/local/bin/kind \
  "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${DEB_ARCH}"
chmod +x /usr/local/bin/kind
echo "==> kind: $(kind version)"

# --- 5) Install helm ----------------------------------------------------------
# The provisioning e2e suites (tests/e2e/provisioning/*) install their
# Crossplane / External-Secrets substrate from the upstream Helm charts
# (`helm repo add` + `helm upgrade --install`) and hard-require helm on PATH:
# their kind-load.sh aborts with "required command 'helm' not found" — and so
# does `make e2e` — when it is absent. The CI workflow installs kind (via
# helm/kind-action) and chainsaw itself, but never helm, so it must be baked
# into the runner image here alongside kubectl and kind.
echo "==> Installing helm ..."
HELM_VERSION="$(curl -fsSL https://api.github.com/repos/helm/helm/releases/latest | jq -r .tag_name)"
HELM_TMP="$(mktemp -d)"
curl -fsSL -o "${HELM_TMP}/helm.tar.gz" \
  "https://get.helm.sh/helm-${HELM_VERSION}-linux-${DEB_ARCH}.tar.gz"
tar -xzf "${HELM_TMP}/helm.tar.gz" -C "${HELM_TMP}"
install -m 0755 "${HELM_TMP}/linux-${DEB_ARCH}/helm" /usr/local/bin/helm
rm -rf "${HELM_TMP}"
echo "==> helm: $(helm version --short)"

# --- 6) Install yq ------------------------------------------------------------
# Pipelines read their own YAML with yq: resolving a service ref out of a
# release manifest (`yq -r '.["<service>"]' source-refs.yaml`), generating a
# build matrix (`yq 'keys | .[]'`), and editing kind configs and kustomize
# output in place (`yq -i`, `yq eval`). A job that hits a missing yq fails with
# exit code 127 in whichever hack/ script touches YAML first.
#
# Deliberately NOT the Ubuntu `yq` package: that one is kislyuk/yq, a jq wrapper
# with a different command surface (no `eval` subcommand, no `-i`). Installing
# it would turn a clean "command not found" into expressions that parse as
# something else - a far worse failure mode. Take the upstream Go binary.
echo "==> Installing yq ..."
YQ_VERSION="$(curl -fsSL https://api.github.com/repos/mikefarah/yq/releases/latest | jq -r .tag_name)"
curl -fsSL -o /usr/local/bin/yq \
  "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${DEB_ARCH}"
chmod +x /usr/local/bin/yq
echo "==> yq: $(yq --version)"

# --- 7) Kernel settings for KinD and chaos testing ----------------------------
# Multiple KinD nodes (containerd/kubelet per node) consume a lot of inotify
# watches/instances. Without these limits the cluster dies with "too many open
# files". Set persistently + apply immediately.
echo "==> Setting inotify limits for KinD ..."
cat > /etc/sysctl.d/99-kind.conf <<'EOF'
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 512
EOF

# --- 8) DNS that survives a lost packet ---------------------------------------
# Jobs kept dying on registries and module proxies with
#
#   dial tcp [2a00:1450:400c:c07::52]:443: connect: network is unreachable
#
# which reads like an IPv6 problem and is not one: the runner subnet is
# IPv4-only, so an IPv6 dial always fails that way - the question is why a
# job dialled IPv6 at all. Go (dockerd, BuildKit, kind, `go mod download`)
# resolves a name by sending the A and the AAAA query in parallel, each with
# its own 5 s timeout and two attempts, and dials whatever came back. Lose the
# A reply to upstream packet loss and the AAAA reply alone decides: the job
# dials the IPv6 address and dies 10 s after the lookup began, on a host that
# was never going to use IPv6. Lose the AAAA reply instead and nothing is
# visible. The failures cluster across runners within seconds, which is the
# egress path dropping UDP under load, not any one host.
#
# Two settings on systemd-resolved take the asymmetry away. Upstream queries
# go over TLS, i.e. TCP: a lost segment is retransmitted by the transport in
# a fraction of a second instead of after a 5 s DNS timeout, one connection
# carries both queries, and the flood of short-lived UDP flows through the
# router's NAT is gone. `opportunistic` falls back to plain DNS for a server
# that does not offer TLS (Quad9, Cloudflare and Google all do). And expired
# records stay usable for an hour while the upstream is unreachable, so a
# name that resolved once keeps resolving - with both record types - through
# a hiccup instead of coming back half-answered.
#
# Note on IPv6 itself: a sysctl that disables it on the host does not touch
# this - the dial fails identically with IPv6 off - and systemd-networkd
# re-enables IPv6 on the links it manages regardless of net.ipv6.conf.*.
echo "==> Hardening DNS resolution: upstream over TLS, stale cache while the upstream is unreachable ..."
install -d -m 0755 /etc/systemd/resolved.conf.d
cat > /etc/systemd/resolved.conf.d/99-ogrm-dns.conf <<'EOF'
[Resolve]
DNSOverTLS=opportunistic
StaleRetentionSec=1h
EOF
rm -f /etc/sysctl.d/99-ogrm-ipv4.conf
systemctl restart systemd-resolved

# chaos-mesh's NetworkChaos enters the target pod's network namespace and drives
# ipset/iptables/tc there. KinD nodes share this host's kernel, so the modules
# have to exist here. A suite that finds them missing either apt-installs
# linux-modules-extra mid-run - which needs passwordless sudo and spends a
# package install out of the job's own timeout - or degrades to failing
# NetworkChaos cases. Load them at provisioning time instead, and persist the
# list so a reboot does not undo it.
echo "==> Loading kernel modules for chaos-mesh NetworkChaos ..."

# ip_set, xt_set and the sch_* qdiscs ship in linux-modules-extra, which the
# Ubuntu cloud images leave out. That package is tied to one exact kernel
# version, and `uname -r` is the wrong one to key it on here: cloud-init runs
# package_upgrade *before* this script and reboots *after* it, so the kernel
# running right now is the pre-upgrade one and the kernel the runner will
# actually execute jobs under is merely installed, not booted. Cover every
# kernel unpacked under /lib/modules (the running one included) so the set is
# complete whichever one comes up.
#
# A miss is a warning, not a failure: only the NetworkChaos suites need these,
# and they degrade on their own when the modules are absent.
KERNEL_VERSIONS="$(ls -1 /lib/modules 2>/dev/null; uname -r)"
MODULES_EXTRA_OK=false
while read -r kver; do
  [[ -z "${kver}" ]] && continue
  if apt-get install -y "linux-modules-extra-${kver}"; then
    MODULES_EXTRA_OK=true
  else
    echo "    NOTE: linux-modules-extra-${kver} unavailable."
  fi
done < <(printf '%s\n' "${KERNEL_VERSIONS}" | sort -u)

if [[ "${MODULES_EXTRA_OK}" != "true" ]]; then
  echo "    WARNING: no linux-modules-extra package installed; NetworkChaos suites may fail."
fi

CHAOS_MODULES=(ip_set ip_set_hash_ip ip_set_hash_net xt_set sch_netem sch_tbf)
{
  echo "# Generated by ogrm install.sh - chaos-mesh NetworkChaos (ipset/tc) modules."
  printf '%s\n' "${CHAOS_MODULES[@]}"
} > /etc/modules-load.d/99-ogrm-chaos.conf

for mod in "${CHAOS_MODULES[@]}"; do
  modprobe "${mod}" 2>/dev/null \
    || echo "    WARNING: modprobe ${mod} failed; NetworkChaos suites may fail."
done

# --- 9) Cap the journal growth -------------------------------------------------
# A long-lived runner fills its disk from three directions: container logs that
# grow without any bound, the systemd journal, and the Docker/KinD state a job
# leaves behind. The first is capped with the rest of the daemon config in
# section 2, because dockerd has only one config file to write; the journal is
# bounded here; the third is what the disk guard in section 11 reclaims.
if [[ "${DISK_GUARD_ENABLED}" == "true" ]]; then
  echo "==> Capping journal growth ..."

  install -d -m 0755 /etc/systemd/journald.conf.d
  cat > /etc/systemd/journald.conf.d/99-ogrm.conf <<'CONF'
# Bound the journal so a chatty job cannot spend the disk on its own logs.
[Journal]
SystemMaxUse=500M
SystemKeepFree=2G
CONF
  systemctl restart systemd-journald
fi

# --- 10) Set up the GitHub Actions runner -------------------------------------
echo "==> Installing GitHub Actions runner ..."

# Determine the latest runner version
RUNNER_VERSION="$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest | jq -r .tag_name | sed 's/^v//')"
RUNNER_TARBALL="actions-runner-linux-${RUNNER_ARCH}-${RUNNER_VERSION}.tar.gz"

# Create the runner directory and hand it to the user
mkdir -p "${RUNNER_DIR}"
chown -R "${RUNNER_USER}:${RUNNER_USER}" "${RUNNER_DIR}"

# Download + extract as the runner user
sudo -u "${RUNNER_USER}" bash -c "
  set -euo pipefail
  cd '${RUNNER_DIR}'
  if [[ ! -f './config.sh' ]]; then
    curl -fsSL -o '${RUNNER_TARBALL}' \
      'https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${RUNNER_TARBALL}'
    tar xzf '${RUNNER_TARBALL}'
    rm -f '${RUNNER_TARBALL}'
  fi
"

# Configuration (config.sh MUST run as non-root) - idempotent
if [[ -f "${RUNNER_DIR}/.runner" ]]; then
  echo "==> Runner is already configured, skipping config.sh."
else
  sudo -u "${RUNNER_USER}" bash -c "
    set -euo pipefail
    cd '${RUNNER_DIR}'
    ./config.sh \
      --unattended \
      --url '${RUNNER_URL}' \
      --token '${RUNNER_TOKEN}' \
      --name '${RUNNER_NAME}' \
      --labels '${RUNNER_LABELS}' \
      --runnergroup '${RUNNER_GROUP}' \
      --replace
  "
fi

# --- 11) Disk guard ------------------------------------------------------------
# A self-hosted runner fills up because nothing between two jobs removes what
# the previous one left behind: KinD clusters that outlived their job, every
# image pulled or built, the BuildKit cache, and the runner's own _work tree.
# GitHub's hosted runners sidestep this by throwing the whole VM away after each
# job; a persistent runner has to reclaim explicitly, so this installs three
# things that do it:
#
#   * job hooks   - the runner itself invokes the guard before and after every
#                   job (ACTIONS_RUNNER_HOOK_JOB_STARTED / _COMPLETED, read from
#                   the runner's .env). Reclaiming from the completed hook is
#                   the important one: it runs when the job's containers are
#                   garbage by definition, so it cannot race a live workload.
#   * a timer     - the safety net for the jobs whose completed hook never ran
#                   (cancelled job, runner crash, reboot), for a disk that
#                   fills while a long job is in flight, and for the backlog a
#                   hook ran out of time for.
#   * escalation  - the routine post-job pass keeps tagged images, the build
#                   cache up to DISK_GUARD_BUILD_CACHE_MAX, and tool caches so
#                   the next job stays fast; only once usage reaches
#                   DISK_GUARD_THRESHOLD does the guard trim the Go build
#                   cache and, if that is not enough, throw the rest away too.
#                   A hook runs on the job's clock, so there the escalation
#                   stops after a fixed time budget; the timer has no limit.
#
# The guard runs as root (it vacuums the journal and the apt cache), the hooks
# run as ${RUNNER_USER}, so a sudoers drop-in lets that one user call exactly
# this one root-owned script.

# set_runner_env writes KEY=VALUE into the runner's .env, replacing any earlier
# value. The runner reads that file when the service starts, which is why this
# section runs before svc.sh install/start below.
set_runner_env() {
  local key="$1" value="$2" file="${RUNNER_DIR}/.env"
  touch "${file}"
  if grep -q "^${key}=" "${file}"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "${file}"
  else
    printf '%s=%s\n' "${key}" "${value}" >> "${file}"
  fi
  chown "${RUNNER_USER}:${RUNNER_USER}" "${file}"
}

unset_runner_env() {
  local key="$1" file="${RUNNER_DIR}/.env"
  [[ -f "${file}" ]] || return 0
  sed -i "/^${key}=/d" "${file}"
}

if [[ "${DISK_GUARD_ENABLED}" != "true" ]]; then
  echo "==> Disk guard disabled (DISK_GUARD_ENABLED=false); removing any earlier install ..."
  systemctl disable --now ogrm-disk-guard.timer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/ogrm-disk-guard.timer /etc/systemd/system/ogrm-disk-guard.service
  rm -f /etc/sudoers.d/99-ogrm-disk-guard
  systemctl daemon-reload
  unset_runner_env ACTIONS_RUNNER_HOOK_JOB_STARTED
  unset_runner_env ACTIONS_RUNNER_HOOK_JOB_COMPLETED
else
  echo "==> Installing the disk guard (reclaim at ${DISK_GUARD_THRESHOLD}% of ${DISK_GUARD_PATH}, checked every ${DISK_GUARD_INTERVAL}s) ..."

  install -d -m 0755 "${OGRM_DIR}"

  # Go's default GOCACHE. A job that moves its GOCACHE elsewhere looks after
  # that directory itself.
  RUNNER_HOME="$(getent passwd "${RUNNER_USER}" | cut -d: -f6)"

  # The guard is generated in two parts: a header carrying this instance's
  # values, then the body verbatim (quoted heredoc), so nothing in the script
  # is expanded by this installer.
  cat > "${OGRM_DIR}/disk-guard.sh" <<EOF
#!/usr/bin/env bash
# Generated by ogrm install.sh - do not edit; re-run install.sh instead.
RUNNER_USER='${RUNNER_USER}'
RUNNER_DIR='${RUNNER_DIR}'
THRESHOLD=${DISK_GUARD_THRESHOLD}
GUARD_PATH='${DISK_GUARD_PATH}'
BUILD_CACHE_MAX='${DISK_GUARD_BUILD_CACHE_MAX}GB'
GO_BUILD_CACHE='${RUNNER_HOME}/.cache/go-build'
EOF

  cat >> "${OGRM_DIR}/disk-guard.sh" <<'GUARD'
#
# disk-guard.sh - reclaim disk space on a self-hosted GitHub Actions runner.
#
#   disk-guard.sh pre-job    invoked by the runner before a job starts
#   disk-guard.sh post-job   invoked by the runner after a job finished
#   disk-guard.sh timer      invoked by ogrm-disk-guard.timer
#   disk-guard.sh report     print the current usage and the stored breakdown
#                            (for humans)
#   disk-guard.sh breakdown  measure where the used space is, store it, and
#                            print it
#
# The levels below are ordered by how much they cost the *next* job, and each
# is only ever called where it is safe:
#
#   reclaim_safe           cannot disturb a running job: journal, apt cache,
#                          /tmp per the tmpfiles policy, exited containers,
#                          dangling images, and the build cache beyond
#                          BUILD_CACHE_MAX. While a job is in flight the Docker
#                          data is filtered to entries older than 2h instead,
#                          so nothing the job just created is taken away from
#                          it.
#   reclaim_clusters       deletes every KinD cluster. The biggest single win
#                          on a KinD runner - each node is a container with its
#                          own image store - and safe whenever the job that
#                          created a cluster is over.
#   reclaim_go_build       the Go build cache entries no build has used for two
#                          days. Only at the threshold and never under a job's
#                          steps; it comes before reclaim_docker, because the
#                          next job hardly misses what it takes.
#   reclaim_docker         every unused image, volume and the whole build
#                          cache. Correct but expensive: the next job re-pulls.
#                          In a job hook it stops once the hook's time budget
#                          is spent and leaves the rest to a later pass.
#   reclaim_runner_caches  the runner's _actions/_tool caches and purgeable
#                          packages. Never touches _work/_temp, which holds the
#                          file-command state of the job *and of the hook that
#                          is calling this script*.
#   purge_work_temp        _work/_temp, only from the timer with no job in
#                          flight - never from a hook, for the reason above.
set -uo pipefail

MARKER=/run/ogrm/job-active
# A marker this old means the job that wrote it died without its completed
# hook; it must not block reclaiming forever. /run is a tmpfs, so a reboot
# clears the marker anyway.
MARKER_STALE_MINUTES=360

# What the used space on the guarded filesystem consists of, as last measured
# by measure_breakdown. On the tmpfs too: after a reboot the hooks say it is
# not measured yet until the timer's first pass.
BREAKDOWN=/run/ogrm/breakdown
# An idle timer measures again once the stored breakdown is this old, and
# after every full reclaim.
BREAKDOWN_MAX_AGE_MINUTES=360
# du and docker system df are each cut off after this long.
BREAKDOWN_TIMEOUT_SECONDS=600
# From /, depth 4 reaches /var/lib/docker/overlay2, /var/lib/docker/volumes,
# /home/ubuntu/actions-runner/_work and /home/ubuntu/go/pkg.
BREAKDOWN_DEPTH=4
BREAKDOWN_TOP=12

# A job hook runs on the job's clock: the runner counts it against the job's
# timeout-minutes, and GitHub has no separate limit for hooks. Pruning a large
# backlog takes minutes, and charging all of it to the one job that pushed the
# disk over the threshold can cancel a job whose steps all passed. So a hook
# stops pruning after this many seconds and leaves the rest to the next pass or
# to the timer, which no job waits on.
HOOK_BUDGET_SECONDS=60
# Go deletes a build cache entry once no build has used it for five days and
# knows no size limit, so on a busy runner the cache grows to tens of GB. At
# the threshold the guard shortens the five days to this.
GO_BUILD_CACHE_MAX_AGE_MINUTES=2880
# The value of $SECONDS at which the current hook's budget runs out; empty
# (the timer, a report) means no limit.
DEADLINE=

log() { printf '[ogrm-disk-guard] %s\n' "$*"; }

usage_percent() {
  df -P "${GUARD_PATH}" 2>/dev/null | awk 'NR==2 { gsub(/%/, "", $5); print $5+0 }'
}

report() {
  local line
  line="$(df -Ph "${GUARD_PATH}" 2>/dev/null | awk 'NR==2 { printf "%s of %s used (%s), %s free", $3, $2, $5, $4 }')"
  log "${GUARD_PATH}: ${line:-usage unknown}"
}

above_threshold() {
  local pct
  pct="$(usage_percent)"
  [[ -n "${pct}" ]] && (( pct >= THRESHOLD ))
}

job_active() {
  [[ -e "${MARKER}" ]] || return 1
  if [[ -n "$(find "${MARKER}" -mmin "+${MARKER_STALE_MINUTES}" 2>/dev/null)" ]]; then
    log "ignoring a job marker older than ${MARKER_STALE_MINUTES} minutes (its job never finished)"
    rm -f "${MARKER}"
    return 1
  fi
  return 0
}

mark_job_active()   { install -d -m 0755 /run/ogrm && : > "${MARKER}"; }
mark_job_inactive() { rm -f "${MARKER}"; }

docker_up() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }

budget_spent() { [[ -n "${DEADLINE}" ]] && (( SECONDS >= DEADLINE )); }

# in_budget runs a Docker prune or the trim of the Go build cache, cut off when
# the hook's budget runs out. Only these two go through here, because only they
# are safe to cut off: the daemon stops a prune between two objects once its
# client is gone, the entries of the Go build cache do not depend on each
# other, and what is already removed stays removed. An interrupted apt-get
# leaves dpkg broken, an interrupted rm can leave a tool cache marked complete
# with half its files gone, and a half-deleted KinD cluster fails the next
# job's `kind create`.
in_budget() {
  [[ -n "${DEADLINE}" ]] || { "$@"; return; }
  local left=$(( DEADLINE - SECONDS ))
  (( left > 0 )) || return 124
  timeout -k 5 "${left}" "$@"
}

reclaim_safe() {
  log "reclaiming: logs, package cache, dangling Docker data, old build cache"
  journalctl --vacuum-size=200M >/dev/null 2>&1
  apt-get clean >/dev/null 2>&1
  systemd-tmpfiles --clean >/dev/null 2>&1
  find "${RUNNER_DIR}/_diag" -type f -name '*.log' -mtime +2 -delete 2>/dev/null
  docker_up || return 0
  # With a job in flight, spare anything it may have created itself.
  #
  # DECISION: between jobs the build cache is capped, not pruned. A plain
  # `docker builder prune -f` deletes every entry no image holds, the
  # `RUN --mount=type=cache` mounts included, so each job compiled and
  # downloaded from nothing what the one before it had just cached. The age
  # filter stays for a job in flight: this then runs only at the threshold,
  # where space counts for more than the next build.
  local filter=() build_cache=(--max-used-space "${BUILD_CACHE_MAX}")
  if job_active; then
    filter=(--filter until=2h)
    build_cache=("${filter[@]}")
  fi
  in_budget docker container prune -f "${filter[@]}" >/dev/null 2>&1
  in_budget docker image prune -f "${filter[@]}" >/dev/null 2>&1
  in_budget docker builder prune -f "${build_cache[@]}" >/dev/null 2>&1
}

# reclaim_go_build deletes what Go's own trim would: the <hash>-a and <hash>-d
# files in the cache's two-digit directories. Go rebuilds an entry it misses.
# The fuzz corpus lies deeper and stays, and so do cached executables, which
# are directories. Go renews an entry's mtime when a build uses it, at most
# once an hour, so the mtime is the time of the last use. It runs as the runner
# user, because jobs write that directory and root must not follow them.
reclaim_go_build() {
  [[ -d "${GO_BUILD_CACHE}" ]] || return 0
  log "reclaiming: Go build cache entries unused for $(( GO_BUILD_CACHE_MAX_AGE_MINUTES / 1440 )) days"
  in_budget sudo -u "${RUNNER_USER}" find "${GO_BUILD_CACHE}" -mindepth 2 -maxdepth 2 -type f \
    -path '*/[0-9a-f][0-9a-f]/*' '(' -name '*-a' -o -name '*-d' ')' \
    -mmin "+${GO_BUILD_CACHE_MAX_AGE_MINUTES}" -delete >/dev/null 2>&1
}

reclaim_clusters() {
  docker_up || return 0
  command -v kind >/dev/null 2>&1 || return 0
  local clusters
  clusters="$(sudo -u "${RUNNER_USER}" kind get clusters 2>/dev/null | grep -v 'No kind clusters' || true)"
  [[ -z "${clusters}" ]] && return 0
  log "deleting leftover KinD cluster(s): $(tr '\n' ' ' <<< "${clusters}")"
  sudo -u "${RUNNER_USER}" kind delete clusters --all >/dev/null 2>&1
}

reclaim_docker() {
  docker_up || return 0
  log "reclaiming hard: every unused image and volume, the whole build cache"
  in_budget docker system prune -af --volumes >/dev/null 2>&1
  in_budget docker builder prune -af >/dev/null 2>&1
  if budget_spent; then
    log "out of time after ${HOOK_BUDGET_SECONDS}s, the most a hook may add to its job; the next pass or the timer reclaims the rest"
  fi
}

reclaim_runner_caches() {
  log "reclaiming hard: runner action/tool caches, purgeable packages"
  rm -rf "${RUNNER_DIR}/_work/_actions"/* "${RUNNER_DIR}/_work/_tool"/* 2>/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get -y autoremove --purge >/dev/null 2>&1
  journalctl --vacuum-size=50M >/dev/null 2>&1
}

purge_work_temp() {
  rm -rf "${RUNNER_DIR}/_work/_temp"/* 2>/dev/null
}

# The breakdown names what holds the used space: the largest directories on the
# guarded filesystem and Docker's own accounting. A walk of the whole
# filesystem can take minutes and competes with a job for IO, so only an idle
# timer measures it on its own, and a hook only prints what is stored.
breakdown_stale() {
  [[ ! -e "${BREAKDOWN}" ]] \
    || [[ -n "$(find "${BREAKDOWN}" -mmin "+${BREAKDOWN_MAX_AGE_MINUTES}" 2>/dev/null)" ]]
}

measure_breakdown() {
  local mount used when job sizes status total header largest="" docker_line rows tmp
  mount="$(df -P "${GUARD_PATH}" 2>/dev/null | awk 'NR==2 { print $6 }')"
  if [[ -z "${mount}" ]]; then
    log "breakdown: cannot find the filesystem of ${GUARD_PATH}"
    return 0
  fi
  used="$(df -Ph "${GUARD_PATH}" 2>/dev/null | awk 'NR==2 { print $3 }')"
  when="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if job_active; then job="a job"; else job="no job"; fi

  sizes="$(nice -n 19 ionice -c 3 timeout -k 5 "${BREAKDOWN_TIMEOUT_SECONDS}" \
    du -x -m --max-depth="${BREAKDOWN_DEPTH}" "${mount}" 2>/dev/null)"
  status=$?
  # du prints the filesystem's own line last, so a walk that was cut off lacks
  # it. A non-zero exit alone proves nothing: a file that vanishes during the
  # walk makes du exit 1 with complete output.
  total="$(awk -F'\t' -v mount="${mount}" '$1 ~ /^[0-9]+$/ && $2 == mount { printf "%.1f", $1 / 1024; exit }' <<< "${sizes}")"

  header="breakdown of ${mount}, measured ${when} with ${job} running: ${used} used, "
  if [[ -n "${total}" ]]; then
    header+="${total}G in files"
    # Directory names are written by jobs, and these lines are printed into
    # another job's log, where the runner acts on ::command:: and ##[command]
    # sequences. So every character outside a harmless set becomes '?', and a
    # line that is no "<MiB><TAB>/<path>" - the second half of a name with a
    # newline in it - is dropped.
    largest="$(sort -rn <<< "${sizes}" | awk -F'\t' -v mount="${mount}" -v top="${BREAKDOWN_TOP}" '
      $1 !~ /^[0-9]+$/ || $2 !~ /^\// || $2 == mount { next }
      n < top { p = $2; gsub(/[^A-Za-z0-9._\/+@=,-]/, "?", p); printf "  %.1fG %s\n", $1 / 1024, p; n++ }')"
  elif (( status == 124 || status == 137 )); then
    header+="no directory sizes (du ran out of time after ${BREAKDOWN_TIMEOUT_SECONDS}s)"
  else
    header+="no directory sizes (du reported nothing)"
  fi

  docker_line="not reachable"
  if docker_up; then
    if rows="$(timeout -k 5 "${BREAKDOWN_TIMEOUT_SECONDS}" docker system df \
         --format '{{.Type}} {{.Size}} ({{.Reclaimable}} reclaimable)' 2>/dev/null)" \
       && [[ -n "${rows}" ]]; then
      docker_line="${rows//$'\n'/, }"
    else
      docker_line="system df failed"
    fi
  fi

  # Written beside the stored file and moved over it, so a reader never sees
  # half of it and two runs at once cannot mix their lines.
  install -d -m 0755 "$(dirname "${BREAKDOWN}")" || return 0
  tmp="$(mktemp "${BREAKDOWN}.XXXXXX" 2>/dev/null)" || return 0
  {
    printf '%s\n' "${header}"
    [[ -n "${largest}" ]] && printf '%s\n' "${largest}"
    printf 'docker: %s\n' "${docker_line}"
  } > "${tmp}"
  chmod 0644 "${tmp}"
  mv -f "${tmp}" "${BREAKDOWN}"
}

print_breakdown() {
  local line
  if [[ ! -f "${BREAKDOWN}" ]]; then
    log "breakdown: not measured yet (the timer measures it while no job runs)"
    return 0
  fi
  while IFS= read -r line; do
    log "${line}"
  done < "${BREAKDOWN}"
}

case "${1:-report}" in
  pre-job)
    DEADLINE=$(( SECONDS + HOOK_BUDGET_SECONDS ))
    mark_job_active
    report
    print_breakdown
    if above_threshold; then
      log "at or above ${THRESHOLD}% before the job starts; reclaiming now"
      reclaim_safe
      # Nothing of this job is running yet, so its clusters and images cannot
      # exist - but its actions are already downloaded into _work/_actions,
      # which is why reclaim_runner_caches stays out of this path.
      if above_threshold; then
        reclaim_clusters
        reclaim_go_build
      fi
      if above_threshold; then
        reclaim_docker
      fi
      report
    fi
    if above_threshold; then
      log "WARNING: still at or above ${THRESHOLD}% after reclaiming - this job may run out of disk."
      log "WARNING: give the runners a bigger boot volume (ogrm create -volume-size ...) or split the workload."
    fi
    ;;
  post-job)
    # Clear the marker first: no container of the finished job is live any
    # more. Its clock still runs until this hook exits, though, so the pass
    # keeps to the hook's budget like the pre-job one.
    DEADLINE=$(( SECONDS + HOOK_BUDGET_SECONDS ))
    mark_job_inactive
    reclaim_clusters
    reclaim_safe
    if above_threshold; then
      log "still at or above ${THRESHOLD}% after the routine sweep"
      reclaim_go_build
    fi
    if above_threshold; then
      reclaim_docker
      # Removing the caches cannot be cut off half-way, so it only starts
      # while there is time left.
      budget_spent || reclaim_runner_caches
    fi
    report
    ;;
  timer)
    reclaimed=false
    if above_threshold; then
      reclaimed=true
      if job_active; then
        log "at or above ${THRESHOLD}% while a job is running; safe reclaim only"
        reclaim_safe
      else
        log "at or above ${THRESHOLD}% with no job running; full reclaim"
        reclaim_safe
        reclaim_clusters
        purge_work_temp
        reclaim_go_build
        # What is left costs the next job its images and caches, so it only
        # goes when the steps above were not enough.
        if above_threshold; then
          reclaim_docker
          reclaim_runner_caches
        fi
      fi
      report
    fi
    # Below the threshold with a recent breakdown stored, a pass runs no
    # command and prints nothing.
    if ! job_active && { [[ "${reclaimed}" == true ]] || breakdown_stale; }; then
      measure_breakdown
      print_breakdown
    fi
    ;;
  report)
    report
    print_breakdown
    ;;
  breakdown)
    # Measures even with a job running: a job step may call this to see where
    # its space went at the moment it fails.
    report
    measure_breakdown
    print_breakdown
    ;;
  *)
    echo "usage: $0 <pre-job|post-job|timer|report|breakdown>" >&2
    exit 2
    ;;
esac

# Never propagate a failure: called from a job hook, a non-zero exit fails the
# job, and a job that ran fine must not be failed by its own housekeeping.
exit 0
GUARD

  chown root:root "${OGRM_DIR}/disk-guard.sh"
  chmod 0755 "${OGRM_DIR}/disk-guard.sh"

  # The hooks run as ${RUNNER_USER} and their exit code is the job's, so they
  # report a failed reclaim and swallow it.
  for hook in started:pre-job completed:post-job; do
    phase="${hook%%:*}"
    action="${hook##*:}"
    cat > "${OGRM_DIR}/hook-job-${phase}.sh" <<EOF
#!/usr/bin/env bash
# Generated by ogrm install.sh - ACTIONS_RUNNER_HOOK_JOB_${phase^^}.
sudo -n ${OGRM_DIR}/disk-guard.sh ${action} || echo "[ogrm-disk-guard] ${action} reclaim failed (ignored)"
exit 0
EOF
    chown root:root "${OGRM_DIR}/hook-job-${phase}.sh"
    chmod 0755 "${OGRM_DIR}/hook-job-${phase}.sh"
  done

  # Exactly one command, no arguments beyond the guard's own. The script is
  # root-owned and not writable by ${RUNNER_USER}, so this grants no more than
  # the guard itself does.
  sudoers_tmp="$(mktemp)"
  cat > "${sudoers_tmp}" <<EOF
${RUNNER_USER} ALL=(root) NOPASSWD: ${OGRM_DIR}/disk-guard.sh
EOF
  visudo -cf "${sudoers_tmp}" >/dev/null
  install -m 0440 -o root -g root "${sudoers_tmp}" /etc/sudoers.d/99-ogrm-disk-guard
  rm -f "${sudoers_tmp}"

  set_runner_env ACTIONS_RUNNER_HOOK_JOB_STARTED "${OGRM_DIR}/hook-job-started.sh"
  set_runner_env ACTIONS_RUNNER_HOOK_JOB_COMPLETED "${OGRM_DIR}/hook-job-completed.sh"

  cat > /etc/systemd/system/ogrm-disk-guard.service <<EOF
[Unit]
Description=Reclaim disk space on the GitHub Actions runner
After=docker.service

[Service]
Type=oneshot
ExecStart=${OGRM_DIR}/disk-guard.sh timer
EOF

  cat > /etc/systemd/system/ogrm-disk-guard.timer <<EOF
[Unit]
Description=Check the runner filesystem every ${DISK_GUARD_INTERVAL}s and reclaim space

[Timer]
OnBootSec=300
OnUnitActiveSec=${DISK_GUARD_INTERVAL}
AccuracySec=60

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now ogrm-disk-guard.timer
fi

# --- 12) Install as a systemd service (runs as ${RUNNER_USER}) ----------------
echo "==> Installing runner as a systemd service ..."
cd "${RUNNER_DIR}"
./svc.sh install "${RUNNER_USER}"
./svc.sh start

echo
echo "=============================================================="
echo " Done."
echo "   Runner name : ${RUNNER_NAME}"
echo "   Labels      : ${RUNNER_LABELS}"
echo "   Directory   : ${RUNNER_DIR}"
echo "   Service     : $(${RUNNER_DIR}/svc.sh status 2>/dev/null | head -1 || echo 'see svc.sh status')"
echo "   Upgrades    : unattended upgrades off - instances are patched by rebuilding (ogrm update)"
if [[ "${DISK_GUARD_ENABLED}" == "true" ]]; then
  echo "   Disk guard  : on - reclaims after every job, and at ${DISK_GUARD_THRESHOLD}% of ${DISK_GUARD_PATH}"
  echo "                 (check now: sudo ${OGRM_DIR}/disk-guard.sh report)"
else
  echo "   Disk guard  : off - nothing reclaims leftover Docker/KinD state"
fi
echo
echo " Note: For '${RUNNER_USER}' to use Docker without sudo interactively,"
echo " a new login session is required. The systemd service already has the"
echo " group, since it was (re)started after this script ran."
echo "=============================================================="
