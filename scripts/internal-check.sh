#!/bin/bash
#
# Prove in-VPC callers reach Coder through the internal Gateway.
#
# Inside the VPC the Coder name resolves, through the private zone, to the
# regional internal load balancer rather than to the public one, so workspace
# VMs, anything inside a pod workspace and coderd's own self-checks never leave
# the VPC. This checks both halves of that: the connection went to the internal
# address (curl's %{remote_ip}), and /healthz answered 200 through it. The two
# fail differently, and saying which one failed is most of the diagnosis:
#
#   resolved to another address   the private zone is missing or not attached
#                                 to the VPC -- traffic is still going public
#   right address, no 200         the internal Gateway, its certificate or its
#                                 backend is not serving yet
#
# The default probe runs as a throwaway pod in the workspaces namespace on the
# workspace pool, so it goes through the same workspace-egress NetworkPolicy a
# pod workspace does -- including the rule that admits the internal address,
# which the policy's RFC1918 exception would otherwise block. That namespace
# enforces the baseline Pod Security Standard; the pod is restricted-compliant
# anyway, so it would pass either.
#
# With --vm <workspace>, the same curl runs inside a running gce workspace over
# `coder ssh` instead, which proves the path from the workspace VM subnet. That
# needs a Coder session for this deployment -- checked against `coder whoami`,
# because the CLI holds one session and a workspace of the same name on another
# deployment would otherwise answer. The pod probe needs only kubeconfig.
#
# With --wait, retries until the probe passes or the timeout expires. Straight
# after an apply the regional certificate and the load balancer come up on
# their own schedule, so a first failure usually means "not yet". Only the
# probe is retried -- an unreachable cluster fails at once.
#
# With --runtime-class gvisor, the probe pod runs under GKE Sandbox, as pod
# workspaces do when the workspaces pool is sandboxed. It has no effect with
# --vm, which runs curl inside a workspace and creates no pod.
#
# Usage: internal-check.sh <coder-url> <internal-ip> [--wait [seconds]] [--vm <workspace>] [--runtime-class gvisor]
#
# The URL and address are passed in rather than read from `terraform output`
# because the root outputs are only written by an untargeted apply. The
# namespace comes from WORKSPACE_NAMESPACE, which the Taskfile sets.
#
set -euo pipefail

readonly NAMESPACE="${WORKSPACE_NAMESPACE:-coder-workspaces}"
readonly POD="internal-check"
readonly POD_TIMEOUT=180
readonly DEFAULT_TIMEOUT=300
readonly INTERVAL=15

usage() {
  echo "Usage: $(basename "$0") <coder-url> <internal-ip> [--wait [seconds]] [--vm <workspace>] [--runtime-class gvisor]" >&2
}

cleanup() {
  kubectl delete pod "${POD}" -n "${NAMESPACE}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# `kubectl wait` takes only one --for, so poll the phase instead; it returns the
# moment the pod settles either way. Longer than a control-pool probe would need:
# the workspace pool can be scaling a node up when this lands.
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

# A pod left Terminating by an earlier run is accepted as an update by `apply`
# and then vanishes with the pod it patched, so wait for the name to be free.
cleanup_and_wait() {
  kubectl delete pod "${POD}" -n "${NAMESPACE}" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true

  for _ in $(seq "${POD_TIMEOUT}"); do
    kubectl get pod "${POD}" -n "${NAMESPACE}" >/dev/null 2>&1 || return 0
    sleep 1
  done
}

# Both probes print "<remote-ip> <http-code>" and nothing else, or nothing when
# there was no answer at all. curl -sS writes its errors to stderr, which lands
# in the same pod log, so only a trailing line of that shape is kept.
readonly RESULT_RE='^[0-9a-fA-F:.]* [0-9]{3}$'

probe_pod() {
  local url="$1"

  cleanup_and_wait

  # On a sandboxed pool the probe runs under the same RuntimeClass a workspace
  # does, so it proves the path through gVisor rather than around it -- and
  # without it the pod would not tolerate GKE's sandbox taint at all. GKE
  # accepts the seccomp and no-new-privileges settings below under gVisor and
  # ignores them; measured, not assumed.
  local runtime_line=""
  if [[ -n "${RUNTIME_CLASS}" ]]; then
    runtime_line="  runtimeClassName: ${RUNTIME_CLASS}"
  fi

  kubectl apply -n "${NAMESPACE}" -f - >/dev/null <<MANIFEST
apiVersion: v1
kind: Pod
metadata:
  name: ${POD}
spec:
${runtime_line}
  restartPolicy: Never
  automountServiceAccountToken: false
  nodeSelector:
    coder.com/pool: workspace
  tolerations:
    - key: workload
      operator: Equal
      value: workspace
      effect: NoSchedule
  containers:
    - name: curl
      image: curlimages/curl:8.23.0
      args: ["-sS", "-o", "/dev/null", "-w", "%{remote_ip} %{http_code}\\n", "--max-time", "30", "${url}/healthz"]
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

  kubectl logs "${POD}" -n "${NAMESPACE}" 2>/dev/null | tail -1 | grep -E "${RESULT_RE}" || true
}

# stderr is kept rather than discarded: "workspace not found" or "not logged
# in" would otherwise read as "No response at all". It goes to the terminal, not
# into the result, which is stdout only.
probe_vm() {
  local url="$1" workspace="$2"

  coder ssh "${workspace}" -- \
    curl -sS -o /dev/null -w "'%{remote_ip} %{http_code}\n'" --max-time 30 "${url}/healthz" |
    tail -1 | grep -E "${RESULT_RE}" || true
}

# Why a result is not a pass. Only reached once the caller has stopped retrying.
report_failure() {
  local ip="$1" status="$2" want="$3"

  if [[ -z "${ip}" && -z "${status}" ]]; then
    echo "No response at all." >&2
    if [[ -z "${VM}" ]]; then
      echo "Pod events:" >&2
      kubectl describe pod "${POD}" -n "${NAMESPACE}" 2>&1 | tail -20 >&2
    fi
  elif [[ -z "${ip}" ]]; then
    # curl leaves %{remote_ip} empty when no connection was made at all, so
    # this is not a wrong address -- nothing was reached.
    echo "Could not resolve or connect to the Coder URL from ${VM:-the pod}." >&2
    echo "Check DNS, and that the workspace-egress NetworkPolicy admits ${want} on 443." >&2
  elif [[ "${ip}" != "${want}" ]]; then
    echo "Connected to ${ip:-nothing}, not the internal Gateway at ${want}." >&2
    echo "The private zone is missing or not attached to the VPC, so in-VPC traffic still goes public." >&2
  elif [[ "${status}" == "000" ]]; then
    echo "Resolved to the internal Gateway but the request failed -- TLS or the listener." >&2
    echo "Check 'task cert:status' for the regional certificate and 'task gateway:status'." >&2
  else
    echo "The internal Gateway answered ${status}; its backend or Coder itself may be unhealthy." >&2
  fi
}

VM=""
RUNTIME_CLASS=""

main() {
  local url="${1:-}" want="${2:-}"
  local timeout=0

  if [[ -z "${url}" ]]; then
    usage
    exit 2
  fi
  if [[ -z "${want}" ]]; then
    echo "No internal Gateway address given. It is reserved by 'task infra' (coder-ilb-*)." >&2
    usage
    exit 2
  fi
  shift 2

  # One IPv4 address. The Taskfile looks it up by name prefix, so a second
  # matching address would arrive here as two lines.
  if ! [[ "${want}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Expected one internal IPv4 address, got: $(tr '\n' ' ' <<<"${want}")" >&2
    exit 2
  fi

  # Reject anything else rather than ignoring it. A flag meant for terraform
  # arriving here means a caller passed CLI_ARGS through by mistake.
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --wait)
        timeout="${DEFAULT_TIMEOUT}"
        if [[ $# -gt 1 && "$2" != --* ]]; then
          timeout="$2"
          shift
        fi
        if ! [[ "${timeout}" =~ ^[0-9]+$ ]]; then
          echo "--wait takes a number of seconds, got: ${timeout}" >&2
          exit 1
        fi
        ;;
      --vm)
        VM="${2:-}"
        if [[ -z "${VM}" || "${VM}" == --* ]]; then
          echo "--vm takes a workspace name" >&2
          exit 1
        fi
        shift
        ;;
      --runtime-class)
        RUNTIME_CLASS="${2:-}"
        if [[ "${RUNTIME_CLASS}" != "gvisor" ]]; then
          echo "--runtime-class takes \"gvisor\", got: ${RUNTIME_CLASS}" >&2
          exit 1
        fi
        shift
        ;;
      *)
        echo "Unknown argument: $1" >&2
        usage
        exit 1
        ;;
    esac
    shift
  done

  # Fail fast on the one condition waiting cannot fix.
  if [[ -n "${VM}" ]]; then
    if ! command -v coder >/dev/null 2>&1; then
      echo "--vm needs the Coder CLI. Run 'task coder:session' after installing it." >&2
      exit 1
    fi
    if ! grep -qF "running at ${url}," <<<"$(coder whoami 2>/dev/null)"; then
      echo "The Coder CLI is not signed in to ${url}. Run 'task coder:session'." >&2
      exit 1
    fi
  elif ! kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1; then
    echo "Cannot reach the '${NAMESPACE}' namespace." >&2
    echo "Run 'task credentials', and 'task k8s' if the namespace does not exist yet." >&2
    exit 1
  fi

  local where="a pod"
  if [[ -n "${VM}" ]]; then
    where="workspace ${VM}"
  else
    trap cleanup EXIT
  fi

  local deadline=$((SECONDS + timeout))
  local result ip status

  while true; do
    if [[ -n "${VM}" ]]; then
      result="$(probe_vm "${url}" "${VM}")"
    else
      result="$(probe_pod "${url}")"
    fi
    ip="${result% *}"
    status="${result##* }"

    if [[ "${ip}" == "${want}" && "${status}" == "200" ]]; then
      echo "HTTP 200 from ${where}, through the internal Gateway at ${ip}"
      return 0
    fi

    echo "HTTP ${status:-000} from ${where}, connected to ${ip:-nothing} (want ${want})"

    if ((SECONDS + INTERVAL > deadline)); then
      report_failure "${ip}" "${status}" "${want}"
      if ((timeout > 0)); then
        echo "Still not serving internally after ${timeout}s." >&2
      fi
      return 1
    fi

    local left=$((deadline - SECONDS))
    local remaining="${left}s"
    if ((left >= 120)); then
      remaining="$((left / 60))m"
    fi

    echo "  not yet -- retrying in ${INTERVAL}s (${remaining} left)"
    echo
    sleep "${INTERVAL}"
  done
}

main "$@"
