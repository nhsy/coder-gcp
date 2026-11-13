#!/bin/bash
#
# Regression tests for scripts/provisioner-scale.sh, against a stub kubectl.
#
# The bug these pin: in premium, a kubectl that could not reach the cluster was
# read as "no Deployment" and the script exited 0, so `task nodepool:start`
# went green with the provisioners still parked at zero replicas.
#
# No cluster is contacted. The stub records every call to a log and answers
# from environment variables, so each case sets only what it needs.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT
readonly SCRIPT="${ROOT}/scripts/provisioner-scale.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# STUB_GET_RC: exit status of `get deployment` (non-zero = cluster unreachable)
# STUB_FOUND:  what `get ... -o name` prints (empty = Deployment absent)
# STUB_REPLICAS / STUB_PARKED: .spec.replicas and the parked annotation
mkdir -p "${work}/bin"
cat >"${work}/bin/kubectl" <<'STUB'
#!/bin/bash
echo "$*" >>"${STUB_LOG}"
case "$*" in
  *"get deployment"*"-o name"*)
    [[ "${STUB_GET_RC:-0}" -eq 0 ]] || { echo "Reauthentication failed" >&2; exit 1; }
    echo "${STUB_FOUND:-}" ;;
  *"get deployment"*".spec.replicas"*) echo "${STUB_REPLICAS:-3}" ;;
  *"get deployment"*"parked-replicas"*) echo "${STUB_PARKED:-}" ;;
esac
STUB
chmod +x "${work}/bin/kubectl"

failures=0

# run <name> <expected-rc> <expected-log-pattern|-> <script args...>
run() {
  local name="$1" want_rc="$2" want_log="$3"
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
  if [[ "${want_log}" != "-" ]] && ! grep -q -- "${want_log}" "${STUB_LOG}"; then
    echo "FAIL ${name}: no kubectl call matching '${want_log}'"
    sed 's/^/  | /' "${STUB_LOG}"
    failures=$((failures + 1))
    return
  fi
  echo "ok   ${name}"
}

# Community never asks kubectl anything, so an unreachable cluster is irrelevant.
STUB_GET_RC=1 run community-skips 0 - coder start community
if [[ -s "${work}/community-skips.log" ]]; then
  echo "FAIL community-skips: kubectl was called"
  failures=$((failures + 1))
fi

# The regression: premium with an unreachable cluster must fail, both ways.
STUB_GET_RC=1 run premium-unreachable-start 1 - coder start premium
STUB_GET_RC=1 run premium-unreachable-stop 1 - coder stop premium

# A Deployment that genuinely does not exist is still a no-op.
STUB_FOUND="" run premium-absent 0 - coder start premium

# The working paths still scale.
STUB_FOUND="deployment.apps/coder-provisioner" STUB_REPLICAS=3 \
  run premium-stop 0 "scale deployment coder-provisioner --replicas=0" coder stop premium
STUB_FOUND="deployment.apps/coder-provisioner" STUB_PARKED=3 \
  run premium-start 0 "scale deployment coder-provisioner --replicas=3" coder start premium

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} case(s) failed."
  exit 1
fi
