#!/bin/bash
#
# Probe the public Coder endpoint from this machine.
#
# This is the outside-in counterpart to internal-check.sh. That one proves
# in-VPC callers reach coderd through the internal Gateway; this one proves the
# path an operator or user actually takes: public DNS -> the global load
# balancer -> Cloud Armor's management-IP allowlist -> the Gateway's HTTPRoute
# -> coderd. A failure here and a pass there usually means the allowlist lacks
# your current management IP, which is easy to hit because
# data.http.management_ip is only re-read at plan time.
#
# The apex and the wildcard are both checked. They are separate Gateway
# listeners sharing one certificate, and workspace apps are served off the
# wildcard, so the apex alone passing does not prove workspaces will load.
#
# The domain is passed in rather than read from `terraform output`, because the
# root outputs are only written by an untargeted apply -- after the phased
# sequence alone, coder_url is absent from state and the lookup fails.
#
# With --wait, retries until the check passes or the timeout expires, which is
# what `task all` wants straight after an apply: the global certificate and the
# load balancer come up on their own schedule. Only "not yet" is retried. A 403
# from Cloud Armor or a missing A record is a configuration fault that no
# amount of waiting fixes, so it fails at once rather than holding the run for
# the whole window -- a wait long enough to cover it would only hide it.
#
# The loop lives here rather than in the Taskfile because Task runs inline
# commands through its own shell interpreter, which has no $SECONDS: a deadline
# computed there never arrives, and the wait spins forever.
#
# Usage: gateway-check.sh <domain> [--wait [seconds]]
#
set -euo pipefail

readonly RESOLVER="@1.1.1.1"
readonly TIMEOUT=15
readonly PATH_HEALTHZ="/healthz"

# probe() exit statuses. RC_BROKEN means the path itself does not work -- no
# connection, no TLS, or the load balancer refusing. RC_UNEXPECTED means the
# request reached coderd and it answered with something other than 200.
readonly RC_BROKEN=2
readonly RC_UNEXPECTED=3
# RC_DENIED is RC_BROKEN that waiting cannot fix: Cloud Armor refused us.
readonly RC_DENIED=4

# check_once() exit statuses: 0 serving, RC_RETRY not yet, RC_FINAL a fault
# that --wait must not retry.
readonly RC_RETRY=1
readonly RC_FINAL=4

readonly DEFAULT_WAIT=900
readonly INTERVAL=30

# One request, every fact worth having. ssl_verify_result is 0 only when the
# served chain validates against the local trust store, which is the check a
# browser makes and a `curl -k` would hide.
readonly WRITE_OUT='%{http_code} %{remote_ip} %{ssl_verify_result} %{time_total}'

# curl collapses every failure into "connection refused"-shaped noise unless
# the exit status is read back, and the common ones each point somewhere
# different.
curl_error() {
  case "${1}" in
    6)  echo "could not resolve the host" ;;
    7)  echo "could not connect to the load balancer" ;;
    28) echo "timed out after ${TIMEOUT}s" ;;
    35) echo "TLS handshake failed" ;;
    60) echo "certificate did not validate against the local trust store" ;;
    *)  echo "curl exited ${1}" ;;
  esac
}

flatten() {
  tr '\n' ' ' | sed 's/ $//'
}

# What curl will actually use, which is not what dig uses. dig talks to a
# nameserver directly and bypasses the operating system's stub resolver and its
# cache, so a name can dig cleanly and still fail to resolve in curl -- a
# resolver that SERVFAILed while the A records were still being created caches
# that failure and keeps serving it after the public answer is correct. Each
# branch below queries the stub resolver rather than a nameserver, which is the
# whole point; the dig fallback is a last resort that cannot show the split.
resolve_local() {
  local host="${1}"

  if command -v dscacheutil >/dev/null 2>&1; then
    dscacheutil -q host -a name "${host}" 2>/dev/null | awk '/^ip_address:/ { print $2 }' | sort -u
  elif command -v getent >/dev/null 2>&1; then
    getent ahostsv4 "${host}" 2>/dev/null | awk '{ print $1 }' | sort -u
  else
    dig +short A "${host}" 2>/dev/null || true
  fi
}

probe() {
  local host="${1}" label="${2}"
  local out code verify ip time rc=0

  out="$(curl -sS -o /dev/null --max-time "${TIMEOUT}" \
    -w "${WRITE_OUT}" "https://${host}${PATH_HEALTHZ}" 2>/dev/null)" || rc=$?

  if ((rc != 0)); then
    printf '%-10s %s: %s\n' "${label}" "${host}" "$(curl_error "${rc}")"

    # curl resolves through this machine, not through RESOLVER, so a failure
    # here does not on its own mean the records are wrong. The table above is
    # what separates the two; point at it rather than repeating it.
    if ((rc == 6)); then
      echo "  Compare the two columns above: an answer under ${RESOLVER#@} and" >&2
      echo "  none under 'this machine' is a local cache, not the deployment." >&2
    fi

    return "${RC_BROKEN}"
  fi

  read -r code ip verify time <<<"${out}"

  printf '%-10s %s -> %s  HTTP %s  tls=%s  %.2fs\n' \
    "${label}" "${host}" "${ip}" "${code}" \
    "$([[ "${verify}" == "0" ]] && echo ok || echo "FAILED(${verify})")" \
    "${time}"

  # Exit status distinguishes "this path is broken" from "coderd answered with
  # something other than 200", because the wildcard tolerates the latter and
  # must not tolerate the former.
  case "${code}" in
    200) return 0 ;;
    403)
      echo "  Denied by Cloud Armor. Your management IP is not in the allowlist." >&2
      echo "  It is read at plan time; re-run 'task tf:apply' if your address changed." >&2
      return "${RC_DENIED}"
      ;;
    500 | 502 | 503 | 504)
      echo "  Reached the load balancer but not a healthy backend." >&2
      echo "  Check 'task gateway:status' and 'task coder:logs'." >&2
      return "${RC_BROKEN}"
      ;;
    *) return "${RC_UNEXPECTED}" ;;
  esac
}

check_once() {
  local domain="${1}"
  local wildcard="probe.${domain}"
  local failed=0 denied=0 rc

  # Both resolvers, side by side. The public one answers "do the records
  # exist", the local one answers "will curl find them" -- and they are
  # different questions. Reporting only the first makes a stale local cache
  # look like a Gateway fault, because the section says the name resolves and
  # the probe below then says it cannot be resolved.
  local public local_answer stale=0
  echo "DNS:"
  printf '  %-28s %-24s %s\n' "" "${RESOLVER#@}" "this machine"
  for host in "${domain}" "${wildcard}"; do
    public="$(dig +short A "${host}" "${RESOLVER}" | flatten || true)"
    local_answer="$(resolve_local "${host}" | flatten || true)"

    printf '  %-28s %-24s %s\n' \
      "${host}" "${public:-(none)}" "${local_answer:-(none)}"

    if [[ -n "${public}" && -z "${local_answer}" ]]; then
      stale=1
    fi
  done
  echo

  # Named here rather than left to the probe's "could not resolve", which does
  # not say which resolver failed or that the deployment is fine.
  if ((stale)); then
    echo "Resolves publicly but not on this machine -- a stale local resolver cache," >&2
    echo "not the deployment. Flush it:" >&2
    echo "  macOS:  sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder" >&2
    echo "  Linux:  resolvectl flush-caches   (systemd-resolved)" >&2
    echo >&2
  fi

  # Worth naming explicitly: a zone with no A records still delegates, so
  # task delegation:check passes and the certificate reaches ACTIVE while
  # nothing resolves. "Could not resolve" reads like a delegation problem.
  if [[ -z "$(dig +short A "${domain}" "${RESOLVER}")" ]]; then
    echo "No A record for ${domain}." >&2
    echo "They are created by modules/prereqs -- run 'task prereqs'." >&2
    return "${RC_FINAL}"
  fi

  rc=0
  probe "${domain}" "apex" || rc=$?
  ((rc == 0)) || failed=1
  ((rc != RC_DENIED)) || denied=1

  # Any label resolves through the wildcard A record; this one is arbitrary.
  # Workspace apps are served here, so a broken path is a real failure -- but
  # coderd may legitimately answer a health probe on an unknown subdomain with
  # something other than 200, and that is not.
  rc=0
  probe "${wildcard}" "wildcard" || rc=$?
  ((rc != RC_BROKEN && rc != RC_DENIED)) || failed=1
  ((rc != RC_DENIED)) || denied=1

  echo
  if ((denied)); then
    echo "Gateway is not serving correctly." >&2
    return "${RC_FINAL}"
  fi
  if ((failed)); then
    echo "Gateway is not serving correctly." >&2
    return "${RC_RETRY}"
  fi

  echo "Gateway is serving over TLS and Cloud Armor allows this address."
}

usage() {
  echo "Usage: $(basename "$0") <domain> [--wait [seconds]]" >&2
}

main() {
  local domain="${1:-}"
  local timeout=0

  if [[ -z "${domain}" ]]; then
    usage
    exit 2
  fi
  shift

  # Reject anything else rather than ignoring it, as the other checks do.
  if [[ $# -gt 0 ]]; then
    if [[ "$1" != "--wait" ]]; then
      echo "Unknown argument: $1" >&2
      usage
      exit 1
    fi
    if [[ $# -gt 2 ]]; then
      echo "Unknown argument: $3" >&2
      usage
      exit 1
    fi
    timeout="${2:-${DEFAULT_WAIT}}"
    if ! [[ "${timeout}" =~ ^[0-9]+$ ]]; then
      echo "--wait takes a number of seconds, got: ${timeout}" >&2
      exit 1
    fi
  fi

  local deadline=$((SECONDS + timeout))
  local rc

  while true; do
    rc=0
    check_once "${domain}" || rc=$?

    case "${rc}" in
      0) return 0 ;;
      "${RC_FINAL}") exit 1 ;;
    esac

    if ((SECONDS + INTERVAL > deadline)); then
      if ((timeout > 0)); then
        echo "The public endpoint is still failing after ${timeout}s." >&2
      fi
      exit 1
    fi

    echo "  not yet -- retrying in ${INTERVAL}s ($((deadline - SECONDS))s left)"
    echo
    sleep "${INTERVAL}"
  done
}

main "$@"
