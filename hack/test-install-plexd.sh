#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright 2026 B42Labs contributors
# SPDX-License-Identifier: BUSL-1.1
#
# test-install-plexd.sh
# ------------------------------------------------------------------------------
# Exercises install-plexd.sh, the script ogrm runs from cloud-init to install
# plexd on a runner instance and enrol the instance into a plexsphere Project.
#
# The script runs once, on first boot, where nobody watches, so what it does
# on the way is checked here: the Resource handle it derives from the instance
# id (which `ogrm create` prints as well), the environment it leaves for plexd's
# unit to register from, that a binary failing its checksum never lands, and
# that it never waits for the registration itself, which would hold up the
# runner's install behind a rate-limited token.
#
# It runs the real script against a throw-away directory with curl, uname,
# update-ca-certificates, and systemctl stubbed out, and with a stand-in plexd
# "release" that records how it is called. Nothing here needs root or network.
#
#   ./hack/test-install-plexd.sh       # from the repository root
#   make test-install-plexd
# ------------------------------------------------------------------------------

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT}/internal/cloudinit/install-plexd.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ogrm-install-plexd-test.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

bash -n "${SCRIPT}"

CALLS="${WORK}/calls"
RELEASE="${WORK}/release"
mkdir -p "${WORK}/bin" "${RELEASE}"
export CALLS

# --- the stand-in plexd release ------------------------------------------------
# The "binary" records every invocation.
cat > "${RELEASE}/linux-amd64" <<'EOF'
#!/usr/bin/env bash
echo "plexd $*" >> "${CALLS}"
EOF
good_sums() {
  (cd "${RELEASE}" && printf '%s  plexd-linux-amd64\n' "$(sha256sum linux-amd64 | cut -d' ' -f1)") > "${RELEASE}/checksums.sha256"
}

# --- stubs ---------------------------------------------------------------------
# curl serves <base>/<file> from the release directory and records the URL.
cat > "${WORK}/bin/curl" <<'EOF'
#!/usr/bin/env bash
dest="" url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) dest="$2"; shift 2 ;;
    --retry|--retry-delay) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "curl ${url}" >> "${CALLS}"
[[ -z "${CURL_FAIL:-}" ]] || exit 22
cp "${RELEASE}/${url##*/}" "${dest}"
EOF
cat > "${WORK}/bin/uname" <<'EOF'
#!/usr/bin/env bash
echo "${MACHINE:-x86_64}"
EOF
for cmd in update-ca-certificates systemctl; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "${CALLS}"\n' "${cmd}" > "${WORK}/bin/${cmd}"
done
chmod +x "${WORK}/bin/"* "${RELEASE}/linux-amd64"
export RELEASE

# --- harness -------------------------------------------------------------------
cases=0
case_name=""
PLEXD_DIR="${WORK}/etc/plexd"
PLEXD_BIN="${WORK}/usr/local/bin/plexd"
ID_FILE="${WORK}/instance-id"
API=https://plexsphere.192-0-2-10.nip.io
PROJECT=019a0816-0000-7000-8000-000000000001

# fresh - a new instance: a token, an instance id, nothing installed.
fresh() {
  rm -rf "${WORK}/etc" "${WORK}/usr"
  mkdir -p "${PLEXD_DIR}"
  echo "psb_lab_token_node_abcdefghijklmnopqrstuvwx" > "${PLEXD_DIR}/bootstrap-token"
  echo "3F2A9C1B-4d5e-4f60-8a7b-1c2d3e4f5a6b" > "${ID_FILE}"
  good_sums
  : > "${CALLS}"
}

# run - runs the script the way cloud-init does, with the env file's values.
run() {
  PATH="${WORK}/bin:${PATH}" \
    OGRM_PLEXD_API="${API}" \
    OGRM_PLEXD_PROJECT="${PROJECT}" \
    OGRM_PLEXD_DOWNLOAD_URL="${API}/downloads/plexd/" \
    OGRM_PLEXD_NAME=ogrm-acme-001 \
    OGRM_PLEXD_DIR="${PLEXD_DIR}" \
    OGRM_PLEXD_BIN="${PLEXD_BIN}" \
    OGRM_INSTANCE_ID_FILE="${ID_FILE}" \
    OGRM_PLEXD_RETRY_DELAY=0 \
    bash "${SCRIPT}"
}

start() { case_name="$1"; cases=$((cases + 1)); printf '  %s\n' "${case_name}"; }

fail() {
  printf '\nFAIL (%s): %s\n' "${case_name}" "$1" >&2
  printf 'calls were:\n' >&2
  sed 's/^/  /' "${CALLS}" >&2
  exit 1
}

called()     { grep -qxF -- "$1" "${CALLS}" || fail "expected call: $1"; }
not_called() { ! grep -q -- "$1" "${CALLS}" || fail "unexpected call: $1"; }

echo "install-plexd.sh:"

# --- cases ---------------------------------------------------------------------
start "installs plexd and enables its unit"
fresh
out="$(run 2>&1)" || fail "the script failed:"$'\n'"${out}"
handle=ogrm-acme-001-3f2a9c1b
called "curl ${API}/downloads/plexd/checksums.sha256"
called "curl ${API}/downloads/plexd/linux-amd64"
called "plexd install"
called "systemctl enable --now --no-block plexd"
not_called "update-ca-certificates"
grep -qF "registers ${handle} with ${API} in project ${PROJECT}" <<< "${out}" \
  || fail "the log does not name the handle:"$'\n'"${out}"
[[ -x "${PLEXD_BIN}" ]] || fail "plexd is not installed at ${PLEXD_BIN}"
[[ ! -e "${PLEXD_BIN}.download" ]] || fail "the download was left beside the binary"
[[ "$(sed -n '1p' "${CALLS}")" == curl* ]] || fail "something ran before the download"
[[ "$(tail -n1 "${CALLS}")" == "systemctl enable --now --no-block plexd" ]] || fail "the unit is not started last"

start "leaves plexd's unit what it registers with"
want="PLEXD_API=${API}
PLEXD_PROJECT_ID=${PROJECT}
PLEXD_RESOURCE_HANDLE=${handle}
PLEXD_REQUESTED_RESOURCE_ID=${handle}
PLEXD_BOOTSTRAP_TOKEN_FILE=${PLEXD_DIR}/bootstrap-token"
[[ "$(cat "${PLEXD_DIR}/environment")" == "${want}" ]] \
  || fail "environment was:"$'\n'"$(cat "${PLEXD_DIR}/environment")"
[[ "$(stat -c %a "${PLEXD_DIR}/environment")" == 600 ]] || fail "environment is not 0600"

start "trusts the control plane's CA before it downloads"
fresh
echo "-----BEGIN CERTIFICATE-----" > "${WORK}/ca.crt"
OGRM_PLEXD_CA_FILE="${WORK}/ca.crt" run >/dev/null 2>&1 || fail "the script failed"
[[ "$(sed -n '1p' "${CALLS}")" == "update-ca-certificates " ]] || fail "the CA is not trusted first"

start "a named CA file that is missing stops the install"
fresh
if OGRM_PLEXD_CA_FILE="${WORK}/missing.crt" run >/dev/null 2>&1; then fail "the script succeeded"; fi
not_called "^curl"

start "a binary that fails its checksum never lands"
fresh
printf '%s  plexd-linux-amd64\n' "$(printf 'other' | sha256sum | cut -d' ' -f1)" > "${RELEASE}/checksums.sha256"
if out="$(run 2>&1)"; then fail "the script succeeded"; fi
[[ "$(grep -c "^curl .*/linux-amd64$" "${CALLS}")" == 6 ]] || fail "the binary was not fetched six times"
[[ ! -e "${PLEXD_BIN}" && ! -e "${PLEXD_BIN}.download" ]] || fail "a binary that failed its checksum is on disk"
not_called "^plexd"
grep -q "matched the published checksum" <<< "${out}" || fail "the failure is not explained:"$'\n'"${out}"

start "a checksum list without this platform never installs"
fresh
echo "0000  plexd-linux-arm64" > "${RELEASE}/checksums.sha256"
if run >/dev/null 2>&1; then fail "the script succeeded"; fi
not_called "^plexd"

start "a failed download stops the install"
fresh
if CURL_FAIL=1 run >/dev/null 2>&1; then fail "the script succeeded"; fi
not_called "^plexd"

start "never registers in the foreground, so a rate-limited token cannot hold up install.sh"
fresh
run >/dev/null 2>&1 || fail "the script failed"
not_called "^plexd join"
not_called "^plexd up"
[[ "$(grep -c '^plexd ' "${CALLS}")" == 1 ]] || fail "plexd ran other than to install its unit"
[[ -s "${PLEXD_DIR}/bootstrap-token" ]] || fail "the token was consumed before the unit could register with it"

start "arm64 fetches the arm64 binary"
fresh
cp "${RELEASE}/linux-amd64" "${RELEASE}/linux-arm64"
(cd "${RELEASE}" && printf '%s  plexd-linux-arm64\n' "$(sha256sum linux-arm64 | cut -d' ' -f1)") > "${RELEASE}/checksums.sha256"
MACHINE=aarch64 run >/dev/null 2>&1 || fail "the script failed"
called "curl ${API}/downloads/plexd/linux-arm64"

start "another architecture stops before the download"
fresh
if MACHINE=mips run >/dev/null 2>&1; then fail "the script succeeded"; fi
not_called "^curl"

start "an instance id that yields no handle stops before the download"
fresh
echo "i-12" > "${ID_FILE}"
if run >/dev/null 2>&1; then fail "the script succeeded"; fi
not_called "^curl"

start "without a token nothing is installed"
fresh
rm "${PLEXD_DIR}/bootstrap-token"
if run >/dev/null 2>&1; then fail "the script succeeded"; fi
not_called "^curl"

printf '\nok - %d cases passed\n' "${cases}"
