#!/bin/bash
#
# Prove the Cloud Armor allowlist covers the Cloud NAT hairpin path.
#
# coderd and every workspace agent dial the public CODER_ACCESS_URL. In-cluster
# DNS resolves that to the load balancer's global address, so the traffic
# leaves the VPC through Cloud NAT and re-enters through the ALB -- it is not a
# loopback, and Cloud Armor sees the NAT address as the client. A 403 here
# means the NAT addresses are missing from the allowlist, which presents to
# users as workspaces stuck starting rather than as an access-control error.
#
# The coder namespace enforces the restricted Pod Security Standard, so the
# probe pod carries a compliant securityContext. `kubectl run` without one is
# rejected at admission and the check never actually runs.
#
# With --wait, retries until the probe returns 200 or the timeout expires. That
# is what you want straight after an apply: a Cloud Armor policy change takes
# minutes to reach every edge, and the load balancer and its certificate come
# up on their own schedule, so a first 403 or 000 usually means "not yet"
# rather than "misconfigured". Only the probe is retried -- an unreachable
# cluster is a state no amount of waiting changes, so it still fails at once.
#
# Usage: armor-check.sh <coder-url> [--wait [seconds]]
#
# The URL is passed in rather than read from `terraform output` because the
# root outputs are only written by an untargeted apply. After the phased
# sequence alone they are absent from state and the lookup fails.
#
set -euo pipefail

readonly NAMESPACE="coder"
readonly POD="armor-check"
readonly POD_TIMEOUT=120
readonly DEFAULT_TIMEOUT=300
readonly INTERVAL=15

cleanup() {
  kubectl delete pod "${POD}" -n "${NAMESPACE}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# `kubectl wait` takes only one --for; passing both Succeeded and Failed
# silently keeps the last one, so a probe that succeeds waits out the whole
# timeout before the script prints anything. Poll the phase instead -- it
# returns the moment the pod settles either way.
wait_for_completion() {
  local phase
  for _ in $(seq "${POD_TIMEOUT}"); do
    phase="$(kubectl get pod "${POD}" -n "${NAMESPACE}" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)"

    case "${phase}" in
      Succeeded | Failed) return 0 ;;
    esac

    sleep 1
  done
}

# The pre-run cleanup has to block, unlike the one on exit. A pod left
# Terminating by an earlier run is still present at admission, so applying the
# manifest over it races: the create is rejected or the pod is deleted out from
# under the log read, and the check reports "no response" rather than a status.
# Every retry pays this too -- restartPolicy: Never means a settled pod cannot
# be re-run in place, so each attempt needs the name free again.
cleanup_and_wait() {
  kubectl delete pod "${POD}" -n "${NAMESPACE}" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true

  # Applying over a pod that is still Terminating is accepted as an update
  # rather than rejected, so the manifest below would appear to succeed and
  # then vanish with the pod it patched. Wait for the name to be free.
  for _ in $(seq "${POD_TIMEOUT}"); do
    kubectl get pod "${POD}" -n "${NAMESPACE}" >/dev/null 2>&1 || return 0
    sleep 1
  done
}

# One probe. Prints the HTTP status to stdout and nothing else -- empty when
# the pod never produced one. Deliberately quiet about what the status means:
# the caller decides whether it is final or the current state of a propagation
# it is still waiting on.
probe_once() {
  local url="$1"

  cleanup_and_wait

  kubectl apply -n "${NAMESPACE}" -f - >/dev/null <<MANIFEST
apiVersion: v1
kind: Pod
metadata:
  name: ${POD}
spec:
  restartPolicy: Never
  nodeSelector:
    coder.com/pool: control
  tolerations:
    - key: workload
      operator: Equal
      value: control
      effect: NoSchedule
  containers:
    - name: curl
      image: curlimages/curl:latest
      args: ["-sS", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "30", "${url}/healthz"]
      securityContext:
        allowPrivilegeEscalation: false
        runAsNonRoot: true
        runAsUser: 100
        capabilities:
          drop: ["ALL"]
        seccompProfile:
          type: RuntimeDefault
MANIFEST

  wait_for_completion

  # curl -sS writes its own errors to stderr, which lands in the same pod log
  # as the write-out code. Keep only the trailing code so the caller reads a
  # status rather than an error string.
  kubectl logs "${POD}" -n "${NAMESPACE}" 2>/dev/null | tail -1 | grep -oE '[0-9]{3}$' || true
}

# Why a non-200 is not 200. Only reached once the caller has stopped retrying,
# so it can afford to be final about it.
report_failure() {
  local status="$1"

  case "${status}" in
    "")  echo "No response. Check pod events:" >&2
         kubectl describe pod "${POD}" -n "${NAMESPACE}" 2>&1 | tail -20 >&2 ;;
    403) echo "Denied by Cloud Armor: the Cloud NAT addresses are not in the allowlist." >&2 ;;
    000) echo "No response at all -- the name did not resolve or the connection failed." >&2
         echo "Run 'task gateway:check' to test the same URL from outside." >&2 ;;
    *)   echo "Unexpected status; the load balancer or Coder itself may be unhealthy." >&2 ;;
  esac
}

main() {
  local url="${1:-}"
  local timeout=0

  if [[ -z "${url}" ]]; then
    echo "Usage: $(basename "$0") <coder-url> [--wait [seconds]]" >&2
    exit 2
  fi
  shift

  # Reject anything else rather than ignoring it. A flag meant for terraform
  # arriving here means a caller passed CLI_ARGS through by mistake, and
  # silently continuing hides that.
  if [[ $# -gt 0 ]]; then
    if [[ "$1" != "--wait" ]]; then
      echo "Unknown argument: $1" >&2
      echo "Usage: $(basename "$0") <coder-url> [--wait [seconds]]" >&2
      exit 1
    fi

    timeout="${2:-${DEFAULT_TIMEOUT}}"
    if ! [[ "${timeout}" =~ ^[0-9]+$ ]]; then
      echo "--wait takes a number of seconds, got: ${timeout}" >&2
      exit 1
    fi
  fi

  # Fail fast on the one condition waiting cannot fix. Without this a --wait
  # against an unreachable cluster or a stack that has not reached `task k8s`
  # spends the whole timeout re-reporting the same missing namespace.
  if ! kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1; then
    echo "Cannot reach the '${NAMESPACE}' namespace." >&2
    echo "Run 'task credentials', and 'task k8s' if the namespace does not exist yet." >&2
    exit 1
  fi

  trap cleanup EXIT

  local deadline=$((SECONDS + timeout))
  local status

  while true; do
    status="$(probe_once "${url}")"

    if [[ "${status}" == "200" ]]; then
      echo "HTTP 200 from inside the cluster"
      echo "Cloud NAT addresses are allowlisted."
      return 0
    fi

    echo "HTTP ${status:-000 (no status)} from inside the cluster"

    if (( SECONDS + INTERVAL > deadline )); then
      report_failure "${status}"
      if (( timeout > 0 )); then
        echo "Still not allowlisted after ${timeout}s." >&2
      fi
      return 1
    fi

    local left=$((deadline - SECONDS))
    local remaining="${left}s"
    if (( left >= 120 )); then
      remaining="$((left / 60))m"
    fi

    echo "  not yet -- retrying in ${INTERVAL}s (${remaining} left)"
    echo
    sleep "${INTERVAL}"
  done
}

main "$@"
