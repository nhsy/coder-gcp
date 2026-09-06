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
# Usage: armor-check.sh <coder-url>
#
# The URL is passed in rather than read from `terraform output` because the
# root outputs are only written by an untargeted apply. After the phased
# sequence alone they are absent from state and the lookup fails.
#
set -euo pipefail

readonly NAMESPACE="coder"
readonly POD="armor-check"
readonly TIMEOUT=120

cleanup() {
  kubectl delete pod "${POD}" -n "${NAMESPACE}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# `kubectl wait` takes only one --for; passing both Succeeded and Failed
# silently keeps the last one, so a probe that succeeds waits out the whole
# timeout before the script prints anything. Poll the phase instead -- it
# returns the moment the pod settles either way.
wait_for_completion() {
  local phase
  for _ in $(seq "${TIMEOUT}"); do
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
cleanup_and_wait() {
  kubectl delete pod "${POD}" -n "${NAMESPACE}" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true

  # Applying over a pod that is still Terminating is accepted as an update
  # rather than rejected, so the manifest below would appear to succeed and
  # then vanish with the pod it patched. Wait for the name to be free.
  for _ in $(seq "${TIMEOUT}"); do
    kubectl get pod "${POD}" -n "${NAMESPACE}" >/dev/null 2>&1 || return 0
    sleep 1
  done
}

main() {
  local url status
  url="${1:-}"

  if [[ -z "${url}" ]]; then
    echo "Usage: $(basename "$0") <coder-url>" >&2
    exit 2
  fi

  trap cleanup EXIT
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
  # as the write-out code. Keep only the trailing code so the case below reads
  # a status rather than an error string.
  status="$(kubectl logs "${POD}" -n "${NAMESPACE}" 2>/dev/null | tail -1 | grep -oE '[0-9]{3}$' || echo "")"

  if [[ -z "${status}" ]]; then
    echo "No response. Check pod events:" >&2
    kubectl describe pod "${POD}" -n "${NAMESPACE}" 2>&1 | tail -20 >&2
    exit 1
  fi

  echo "HTTP ${status} from inside the cluster"

  case "${status}" in
    200) echo "Cloud NAT addresses are allowlisted." ;;
    403) echo "Denied by Cloud Armor: the Cloud NAT addresses are not in the allowlist." >&2; exit 1 ;;
    000) echo "No response at all -- the name did not resolve or the connection failed." >&2
         echo "Run 'task gateway-check' to test the same URL from outside." >&2; exit 1 ;;
    *)   echo "Unexpected status; the load balancer or Coder itself may be unhealthy." >&2; exit 1 ;;
  esac
}

main "$@"
