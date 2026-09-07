#!/bin/bash
#
# Wait for the GKE Gateway controller to release the Cloud Armor policy.
#
# charts/coder-prereqs attaches the Terraform-managed security policy to a
# backend service through a GCPBackendPolicy, but that backend service is
# created and owned by the GKE Gateway controller, not by Terraform -- it is
# the gkegw1-* one. `helm uninstall` returns as soon as the API server accepts
# deletion of the Gateway CR; the controller then tears down the forwarding
# rule, URL map and backend services on its own schedule, which takes minutes.
#
# Terraform's ordering is already right (coder -> coder_prereqs -> the policy),
# but it reaches the policy while the backend service still references it and
# the API answers at once with
#
#   Error 400 ... is already being used by ... resourceInUseByAnotherResource
#
# That is a rejection, not a stall, so the resource's 30m delete timeout never
# comes into play and Terraform does not retry. Hence the wait: hold the
# destroy here until nothing references the policy, and the delete that follows
# succeeds on the first run rather than the second.
#
# gcloud only, deliberately. kubectl and helm are optional tools in
# check-tools.sh because no phase shells out to them, and a teardown step is
# the wrong place to add a hard dependency on either.
#
# Usage: gateway-teardown.sh <project> [policy-prefix] [--timeout seconds]
#
# The project comes from the caller rather than from `terraform output`,
# because a targeted destroy leaves the root outputs stale. The policy name
# carries the deployment's random unique_id suffix, so it is matched by prefix
# rather than named.
#
set -euo pipefail

readonly DEFAULT_PREFIX="coder-policy-"
readonly DEFAULT_TIMEOUT=600
readonly INTERVAL=15

# Global backend services still referencing a policy whose name starts with the
# prefix, one "name<TAB>policy" line each. Empty output means the controller is
# done and the policy can be deleted.
#
# The match is a grep rather than a --filter because `gcloud ... list` applies
# --limit before --filter, so the two together silently return nothing when the
# wanted item is not already in the first N. No --limit is used here, but the
# habit is to match first and head afterwards.
#
# A failed list is fatal rather than empty, and its stderr is left alone. The
# two are indistinguishable downstream -- both produce no lines -- so swallowing
# an expired credential or a disabled API would read as "nothing holds the
# policy" and wave the destroy straight into the error this script exists to
# prevent. The pipeline is split for the same reason: grep's status would
# otherwise be the only one the caller sees.
referencing_backends() {
  local project="$1" prefix="$2" listed

  if ! listed="$(gcloud compute backend-services list \
    --project "${project}" \
    --global \
    --format='value(name,securityPolicy)')"; then
    echo "Could not list backend services in ${project}." >&2
    return 1
  fi

  grep -F "${prefix}" <<<"${listed}" || true
}

usage() {
  echo "Usage: $(basename "$0") <project> [policy-prefix] [--timeout seconds]" >&2
}

main() {
  local project="${1:-}"
  local prefix="${DEFAULT_PREFIX}"
  local timeout="${DEFAULT_TIMEOUT}"

  if [[ -z "${project}" ]]; then
    usage
    exit 2
  fi
  shift

  if [[ $# -gt 0 && "$1" != --* ]]; then
    prefix="$1"
    shift
  fi

  # Reject anything else rather than ignoring it. A terraform flag arriving
  # here means a caller passed CLI_ARGS through by mistake, and silently
  # continuing hides that.
  if [[ $# -gt 0 ]]; then
    if [[ "$1" != "--timeout" ]]; then
      echo "Unknown argument: $1" >&2
      usage
      exit 1
    fi

    timeout="${2:-}"
    if ! [[ "${timeout}" =~ ^[0-9]+$ ]]; then
      echo "--timeout takes a number of seconds, got: ${timeout:-<none>}" >&2
      exit 1
    fi
  fi

  # Fail fast on the one condition waiting cannot fix. `gcloud compute
  # backend-services list` answers an unreachable project with a WARNING on
  # stderr, no rows and exit status 0 -- indistinguishable from the success
  # case, which is also no rows. Without this gate a wrong project, an expired
  # credential or a disabled API reads as "the policy is free" and waves the
  # destroy into the error this script exists to prevent. `projects describe`
  # is the call that actually fails when the project cannot be reached.
  if ! gcloud projects describe "${project}" --format='value(projectId)' >/dev/null 2>&1; then
    echo "Cannot reach project '${project}'." >&2
    echo "Check 'gcloud auth list' and the project name in environments/dev.tfvars." >&2
    exit 1
  fi

  local deadline=$((SECONDS + timeout))
  local held

  while true; do
    if ! held="$(referencing_backends "${project}" "${prefix}")"; then
      return 1
    fi

    if [[ -z "${held}" ]]; then
      echo "No backend service references ${prefix}* -- the policy is free to delete."
      return 0
    fi

    echo "Still referenced by: $(echo "${held}" | awk '{print $1}' | paste -sd' ' -)"

    if ((SECONDS + INTERVAL > deadline)); then
      echo >&2
      echo "The Gateway controller has not released the policy after ${timeout}s." >&2
      echo "That usually means it is gone -- the cluster deleted before it finished reconciling." >&2
      echo "Detach the policy by hand and re-run the task:" >&2
      echo "${held}" | awk -v p="${project}" \
        '{print "  gcloud compute backend-services update " $1 " --global --project " p " --security-policy=\"\""}' >&2
      return 1
    fi

    local left=$((deadline - SECONDS))
    echo "  waiting for the Gateway controller (${left}s left)"
    sleep "${INTERVAL}"
  done
}

main "$@"
