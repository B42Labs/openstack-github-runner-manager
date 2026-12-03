#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
# SPDX-License-Identifier: BUSL-1.1
#
# install-plexd.sh
# ------------------------------------------------------------------------------
# Installs the plexd agent on a runner instance and enrols the instance as a
# Node of a plexsphere Project, so it can be reached through plexsphere
# (`plexctl ssh`, the console's terminal) although it has no floating IP and
# accepts no inbound connection.
#
# ogrm embeds this script in the instance's cloud-init and runs it ahead of
# install.sh: the instance is then reachable while the runner is still being
# installed, and also when that install fails. It follows the cloud-init
# document plexsphere's provisioning broker renders, with two differences: the
# instance redeems a reusable bootstrap token and adopts a Resource of its own
# instead of binding to one the broker created, and it leaves the registration
# to plexd's unit instead of running `plexd join` first (see step 5).
#
#   1. trusts the control plane's CA, when ogrm was given one
#   2. derives the Resource handle <name>-<first 8 characters of the instance id>
#   3. fetches plexd for this machine and checks it against the published
#      checksum list before it lands in /usr/local/bin
#   4. writes /etc/plexd/environment, which plexd's systemd unit reads
#   5. installs plexd's systemd unit, enables it, and queues its start; the
#      unit registers the instance in the background
#
# Required environment:
#   OGRM_PLEXD_API           control plane base URL
#   OGRM_PLEXD_PROJECT       UUID of the Project the instance enrols into
#   OGRM_PLEXD_DOWNLOAD_URL  base URL serving checksums.sha256 and linux-<arch>
#   OGRM_PLEXD_NAME          the instance name, the first part of the handle
#
# Optional environment:
#   OGRM_PLEXD_CA_FILE       CA bundle ogrm dropped into the ca-certificates
#                            directory; update-ca-certificates adds it to the
#                            system trust store, which curl and plexd read
#   OGRM_PLEXD_DIR           (default /etc/plexd)
#   OGRM_PLEXD_BIN           (default /usr/local/bin/plexd)
#   OGRM_INSTANCE_ID_FILE    (default /var/lib/cloud/data/instance-id)
#   OGRM_PLEXD_RETRY_DELAY   seconds between download attempts (default 15)
# ------------------------------------------------------------------------------

set -euo pipefail

PLEXD_DIR="${OGRM_PLEXD_DIR:-/etc/plexd}"
PLEXD_BIN="${OGRM_PLEXD_BIN:-/usr/local/bin/plexd}"
INSTANCE_ID_FILE="${OGRM_INSTANCE_ID_FILE:-/var/lib/cloud/data/instance-id}"
RETRY_DELAY="${OGRM_PLEXD_RETRY_DELAY:-15}"
TOKEN_FILE="${PLEXD_DIR}/bootstrap-token"
ENV_FILE="${PLEXD_DIR}/environment"

log() { printf '[ogrm-plexd] %s\n' "$*"; }
die() { printf '[ogrm-plexd] ERROR: %s\n' "$*" >&2; exit 1; }

for var in OGRM_PLEXD_API OGRM_PLEXD_PROJECT OGRM_PLEXD_DOWNLOAD_URL OGRM_PLEXD_NAME; do
  [[ -n "${!var:-}" ]] || die "${var} is not set"
done
[[ -s "${TOKEN_FILE}" ]] || die "no bootstrap token at ${TOKEN_FILE}"

# --- 1) Trust the control plane's CA -------------------------------------------
# A control plane behind a private CA (the plexsphere lab) is reached only once
# the CA is in the system trust store. update-ca-certificates adds it beside
# the public roots, so a download URL with a public certificate keeps working.
if [[ -n "${OGRM_PLEXD_CA_FILE:-}" ]]; then
  [[ -s "${OGRM_PLEXD_CA_FILE}" ]] || die "CA bundle ${OGRM_PLEXD_CA_FILE} is missing"
  log "Adding the control plane's CA to the system trust store ..."
  update-ca-certificates
fi

# --- 2) The Resource handle ----------------------------------------------------
# plexsphere binds one Node to one Resource, and `ogrm update` rebuilds an
# instance under the same name. A handle of the name alone would resolve to the
# Resource the previous build adopted, whose Node still exists, and plexsphere
# would refuse the registration. The instance id - nova's server UUID on
# OpenStack - tells the builds apart and leads back to the server. ogrm prints
# the same handle after a create (cloudinit.PlexdHandle); keep the two in step.
instance_id="$(tr -d '[:space:]' < "${INSTANCE_ID_FILE}")" \
  || die "cannot read the instance id from ${INSTANCE_ID_FILE}"
suffix="$(printf '%s' "${instance_id}" | tr -d '-' | tr '[:upper:]' '[:lower:]' | cut -c1-8)"
[[ "${suffix}" =~ ^[a-z0-9]{8}$ ]] || die "instance id '${instance_id}' yields no handle suffix"
handle="${OGRM_PLEXD_NAME}-${suffix}"
log "Resource handle: ${handle}"

# --- 3) Install plexd ----------------------------------------------------------
# The machines ogrm builds are amd64 or arm64. The release also has a mipsle
# binary, but `uname -m` reports mips for both byte orders.
machine="$(uname -m)"
case "${machine}" in
  x86_64)  platform=linux-amd64 ;;
  aarch64) platform=linux-arm64 ;;
  *) die "unsupported machine architecture ${machine}" ;;
esac

base="${OGRM_PLEXD_DOWNLOAD_URL%/}"
sums="${PLEXD_DIR}/plexd.sha256"
download="${PLEXD_BIN}.download"
# --retry-all-errors rides out a control-plane mirror whose first answer for a
# platform is a 502 while it fetches the release from GitHub.
fetch() {
  curl -fsSL --retry 10 --retry-delay "${RETRY_DELAY}" --retry-all-errors -o "$2" "$1" \
    || die "cannot download $1"
}

install -d -m 0755 "$(dirname "${PLEXD_BIN}")"
# A binary that does not match the list is fetched again: the two requests can
# reach two API replicas that serve different plexd releases during a rolling
# upgrade of the control plane.
ok=
for attempt in 1 2 3 4 5 6; do
  log "Downloading plexd (${platform}) from ${base} ..."
  fetch "${base}/checksums.sha256" "${sums}"
  fetch "${base}/${platform}" "${download}"
  expected="$(awk -v want="plexd-${platform}" '$2 == want || $2 == "*" want { print $1; exit }' "${sums}")"
  if [[ -n "${expected}" ]] && printf '%s  %s\n' "${expected}" "${download}" | sha256sum -c - >/dev/null 2>&1; then
    ok=1
    break
  fi
  log "attempt ${attempt}: the ${platform} binary does not match the published checksum"
  sleep "${RETRY_DELAY}"
done
if [[ -z "${ok}" ]]; then
  rm -f "${download}"
  die "no ${platform} binary from ${base} matched the published checksum"
fi
chmod 0755 "${download}"
mv -f "${download}" "${PLEXD_BIN}"
log "Installed ${PLEXD_BIN}"

# --- 4) The environment plexd's unit reads -------------------------------------
# plexd's unit starts `plexd up` with EnvironmentFile=-/etc/plexd/environment,
# and `plexd up` registers from it: the control plane, the Project, the handle
# it adopts a Resource under, and the token file. ogrm only passes values that
# need no quoting here (URLs and names without whitespace, quotes, or '$').
(
  umask 077
  cat > "${ENV_FILE}" <<EOF
PLEXD_API=${OGRM_PLEXD_API}
PLEXD_PROJECT_ID=${OGRM_PLEXD_PROJECT}
PLEXD_RESOURCE_HANDLE=${handle}
PLEXD_REQUESTED_RESOURCE_ID=${handle}
PLEXD_BOOTSTRAP_TOKEN_FILE=${TOKEN_FILE}
EOF
)

# --- 5) The resident agent, which registers -------------------------------------
# plexd writes its own unit, so the unit always matches the binary. The unit is
# ordered after network-online.target only, so it starts right away, while
# install.sh runs; --no-block keeps runcmd from waiting on that start. The
# instance reboots at the end of cloud-init, and the enabled unit comes back.
#
# DECISION: the unit registers, not a `plexd join` run here first. join is what
# the broker's document runs, and it prints the node_id into the cloud-init
# output, but it does not return while the control plane answers 429
# token_rate_limited: it waits until the policy's window has room, up to an
# hour with a 20/1h limit, and install.sh would wait behind it. A join cut short by a
# timeout instead can die between the control plane adopting the Resource and
# plexd storing its identity, which leaves the handle bound to a Node no agent
# holds. The unit waits out the limit in the background and retries any other
# failure; `journalctl -u plexd` shows its "registered" line with the node_id.
"${PLEXD_BIN}" install
systemctl enable --now --no-block plexd
log "plexd is enabled; it registers ${handle} with ${OGRM_PLEXD_API} in project ${OGRM_PLEXD_PROJECT} (journalctl -u plexd)"
