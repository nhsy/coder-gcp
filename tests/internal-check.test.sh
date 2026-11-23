#!/bin/bash
#
# Tests for scripts/internal-check.sh, against a stub kubectl.
#
# What these pin: a pass needs both the internal address and a 200, and each
# way of missing one is reported as its own fault -- above all a connection to
# any other address, which means in-VPC traffic is still going public even
# though /healthz answered 200.
#
# No cluster is contacted. The stub answers from environment variables.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT
readonly SCRIPT="${ROOT}/scripts/internal-check.sh"
readonly URL="https://coder.example.com"
readonly VIP="10.64.0.50"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# STUB_NS_RC: exit status of `get namespace` (non-zero = cluster unreachable)
# STUB_RESULT: the probe pod's last log line, "<remote-ip> <http-code>"
mkdir -p "${work}/bin"
cat >"${work}/bin/kubectl" <<'STUB'
#!/bin/bash
echo "$*" >>"${STUB_LOG}"
case "$*" in
  "get namespace"*) exit "${STUB_NS_RC:-0}" ;;
  "get pod"*"jsonpath"*) echo "Succeeded" ;;
  "get pod"*) exit 1 ;;
  "apply"*) cat >"${STUB_LOG}.manifest" ;;
  "logs"*) [[ -n "${STUB_RESULT:-}" ]] && echo "${STUB_RESULT}" ;;
esac
exit 0
STUB
chmod +x "${work}/bin/kubectl"

# STUB_WHOAMI: what `coder whoami` prints; STUB_SSH: the remote curl's output
cat >"${work}/bin/coder" <<'STUB'
#!/bin/bash
case "$1" in
  whoami) echo "${STUB_WHOAMI:-}" ;;
  ssh) echo "${STUB_SSH:-}" ;;
esac
STUB
chmod +x "${work}/bin/coder"

failures=0

# run <name> <expected-rc> <expected-output-pattern|-> <script args...>
run() {
  local name="$1" want_rc="$2" want_out="$3"
  shift 3
  export STUB_LOG="${work}/${name}.log"
  : >"${STUB_LOG}"
  local rc=0
  PATH="${work}/bin:${PATH}" "${SCRIPT}" "$@" >"${work}/${name}.out" 2>&1 || rc=$?
  if [[ "${rc}" -ne "${want_rc}" ]]; then
    echo "FAIL ${name}: exit ${rc}, expected ${want_rc}"
    sed 's/^/  | /' "${work}/${name}.out"
    failures=$((failures + 1))
    return
  fi
  if [[ "${want_out}" != "-" ]] && ! grep -q -- "${want_out}" "${work}/${name}.out"; then
    echo "FAIL ${name}: output does not match '${want_out}'"
    sed 's/^/  | /' "${work}/${name}.out"
    failures=$((failures + 1))
    return
  fi
  echo "ok   ${name}"
}

STUB_RESULT="${VIP} 200" run pass 0 "through the internal Gateway at ${VIP}" "${URL}" "${VIP}"

# The case the check exists for: healthy, but over the public path.
STUB_RESULT="34.120.1.2 200" run resolved-public 1 "not the internal Gateway" "${URL}" "${VIP}"

STUB_RESULT="${VIP} 502" run backend-unhealthy 1 "answered 502" "${URL}" "${VIP}"
STUB_RESULT="${VIP} 000" run tls-failure 1 "TLS or the listener" "${URL}" "${VIP}"
STUB_RESULT="" run no-response 1 "No response" "${URL}" "${VIP}"

# No connection at all: curl leaves remote_ip empty. That is a blocked or
# unresolvable path, not a wrong address, and must not blame the private zone.
STUB_RESULT=" 000" run not-connected 1 "Could not resolve or connect" "${URL}" "${VIP}"
if grep -q "private zone" "${work}/not-connected.out"; then
  echo "FAIL not-connected: blamed the private zone"
  failures=$((failures + 1))
fi

# --vm: a CLI signed in to another deployment is refused before any probe.
STUB_WHOAMI="Coder is running at https://other.example.com, You're authenticated as admin" \
  run vm-wrong-deployment 1 "not signed in to ${URL}" "${URL}" "${VIP}" --vm ws
STUB_WHOAMI="Coder is running at ${URL}, You're authenticated as admin" STUB_SSH="${VIP} 200" \
  run vm-pass 0 "from workspace ws, through the internal Gateway" "${URL}" "${VIP}" --vm ws

# --vm followed by another flag is a missing workspace name, not a workspace.
run vm-missing-name 1 "takes a workspace name" "${URL}" "${VIP}" --vm --wait

# Two matching addresses arrive as two lines; refuse rather than compare.
run two-addresses 2 "Expected one internal IPv4" "${URL}" "${VIP}
10.64.0.9"

# A wait too short for a retry still probes once and reports the timeout.
STUB_RESULT="34.120.1.2 200" run wait-times-out 1 "after 1s" "${URL}" "${VIP}" --wait 1

# Fails fast rather than waiting on an unreachable cluster.
STUB_NS_RC=1 run unreachable 1 "Cannot reach" "${URL}" "${VIP}" --wait 900

# An empty address -- the Taskfile lookup before `task infra` -- is a usage error.
run no-address 2 "Usage" "${URL}" ""

# A terraform flag passed through by mistake is rejected, not ignored.
run stray-flag 1 "Unknown argument" "${URL}" "${VIP}" -auto-approve

# On a sandboxed workspaces pool the probe must ask for the RuntimeClass, or it
# never tolerates GKE's sandbox taint and sits Pending until the timeout.
# assert_manifest <case> <present|absent>
assert_manifest() {
  local manifest="${work}/$1.log.manifest"
  if [[ ! -f "${manifest}" ]]; then
    echo "FAIL $1: no manifest was applied"
    failures=$((failures + 1))
  elif [[ "$2" == present ]] && ! grep -qx "  runtimeClassName: gvisor" "${manifest}"; then
    echo "FAIL $1: manifest does not set runtimeClassName: gvisor"
    failures=$((failures + 1))
  elif [[ "$2" == absent ]] && grep -q "runtimeClassName" "${manifest}"; then
    echo "FAIL $1: manifest sets a runtimeClassName on a runc pool"
    failures=$((failures + 1))
  fi
}

STUB_RESULT="${VIP} 200" run gvisor-pass 0 "through the internal Gateway" "${URL}" "${VIP}" --runtime-class gvisor
assert_manifest gvisor-pass present
STUB_RESULT="${VIP} 200" run runc-pass 0 "through the internal Gateway" "${URL}" "${VIP}"
assert_manifest runc-pass absent

# Only gvisor is a RuntimeClass the pools can have; anything else is a typo.
run runtime-class-unknown 1 "takes \"gvisor\"" "${URL}" "${VIP}" --runtime-class runc
run runtime-class-missing 1 "takes \"gvisor\"" "${URL}" "${VIP}" --runtime-class

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} case(s) failed."
  exit 1
fi
