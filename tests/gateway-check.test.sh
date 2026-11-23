#!/bin/bash
#
# Regression tests for scripts/gateway-check.sh, against stub dig, getent and
# curl.
#
# The bug these pin: `task gateway:wait` computed its deadline from $SECONDS in
# Task's built-in shell, where it is unset, so a persistent failure looped
# forever. The wait now lives in the script, and these check it ends -- at
# once for a fault waiting cannot fix (403, no A record), at the deadline for
# one it might.
#
# No network is touched. Each stub answers from environment variables.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT
readonly SCRIPT="${ROOT}/scripts/gateway-check.sh"
readonly DOMAIN="coder.example.com"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# STUB_A: what dig and getent answer (empty = no A record)
# STUB_CODE: the HTTP status curl reports
mkdir -p "${work}/bin"
cat >"${work}/bin/dig" <<'STUB'
#!/bin/bash
[[ -n "${STUB_A:-}" ]] && echo "${STUB_A}"
exit 0
STUB
cat >"${work}/bin/getent" <<'STUB'
#!/bin/bash
[[ -n "${STUB_A:-}" ]] && echo "${STUB_A} STREAM ${3:-host}"
exit 0
STUB
cat >"${work}/bin/curl" <<'STUB'
#!/bin/bash
echo -n "${STUB_CODE:-200} ${STUB_A:-} 0 0.01"
STUB
chmod +x "${work}/bin/"*

failures=0

# run <name> <expected-rc> <expected-output-pattern|-> <max-seconds> <script args...>
run() {
  local name="$1" want_rc="$2" want_out="$3" max="$4"
  shift 4
  local rc=0 start=${SECONDS}
  PATH="${work}/bin:${PATH}" timeout 60 "${SCRIPT}" "$@" >"${work}/${name}.out" 2>&1 || rc=$?
  local took=$((SECONDS - start))
  if [[ "${rc}" -ne "${want_rc}" ]]; then
    echo "FAIL ${name}: exit ${rc}, expected ${want_rc}"
    sed 's/^/  | /' "${work}/${name}.out"
    failures=$((failures + 1))
    return
  fi
  if ((took > max)); then
    echo "FAIL ${name}: took ${took}s, expected at most ${max}s"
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

STUB_A=203.0.113.10 STUB_CODE=200 run pass 0 "Gateway is serving" 5 "${DOMAIN}" --wait 900

# The regression: a wait must end. Too short for a retry, it probes once.
STUB_A=203.0.113.10 STUB_CODE=502 run wait-ends 1 "still failing after 1s" 5 "${DOMAIN}" --wait 1

# Faults waiting cannot fix end at once, however long the wait.
STUB_A=203.0.113.10 STUB_CODE=403 run denied-fails-fast 1 "Denied by Cloud Armor" 5 "${DOMAIN}" --wait 900
STUB_A="" run no-record-fails-fast 1 "No A record" 5 "${DOMAIN}" --wait 900

# Without --wait a failure is reported once, as before.
STUB_A=203.0.113.10 STUB_CODE=502 run single-shot 1 "not serving correctly" 5 "${DOMAIN}"

# A terraform flag passed through by mistake is rejected, not ignored.
run stray-flag 1 "Unknown argument" 5 "${DOMAIN}" -auto-approve
run stray-flag-after-wait 1 "Unknown argument: -auto-approve" 5 "${DOMAIN}" --wait 900 -auto-approve

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} case(s) failed."
  exit 1
fi
