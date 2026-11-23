#!/bin/bash
#
# Wait for the GKE Gateway controller to release the Cloud Armor policy and
# tear down the internal Gateway's regional load balancer.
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
# The internal Gateway needs the same wait for a different reason. Its regional
# backend service carries no security policy, but the regional target proxy
# references the regional certificate and the load balancer occupies the
# proxy-only subnet, and module.k8s and then module.network delete both. A
# proxy-only subnet cannot be deleted while a regional load balancer still uses
# it, so --region also holds until no regional gkegw1-* backend service is left.
#
# gcloud only, deliberately. kubectl and helm are optional tools in
# check-tools.sh because no phase shells out to them, and a teardown step is
# the wrong place to add a hard dependency on either.
#
# Usage: gateway-teardown.sh <project> [policy-prefix] [--region region] [--timeout seconds]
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

# Regional backend services the Gateway controller still owns in the region --
# the internal Gateway's. Fatal on a failed list for the same reason as above.
regional_gateway_backends() {
  local project="$1" region="$2" listed

  if ! listed="$(gcloud compute backend-services list \
    --project "${project}" \
    --regions "${region}" \
    --format='value(name)')"; then
    echo "Could not list regional backend services in ${project}/${region}." >&2
    return 1
  fi

  # Every regional gkegw1-* in the project, not just this deployment's: the
  # controller's names carry no deployment id. Fine for one deployment per
  # project and region, which is what this lab builds; a second cluster's
  # internal Gateway in the same region would hold the wait until it times out.
  grep -E '^gkegw1-' <<<"${listed}" || true
}

usage() {
  echo "Usage: $(basename "$0") <project> [policy-prefix] [--region region] [--timeout seconds]" >&2
}

main() {
  local project="${1:-}"
  local prefix="${DEFAULT_PREFIX}"
  local timeout="${DEFAULT_TIMEOUT}"
  local region=""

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
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --timeout)
        timeout="${2:-}"
        if ! [[ "${timeout}" =~ ^[0-9]+$ ]]; then
          echo "--timeout takes a number of seconds, got: ${timeout:-<none>}" >&2
          exit 1
        fi
        ;;
      --region)
        region="${2:-}"
        if [[ -z "${region}" ]]; then
          echo "--region takes a region name" >&2
          exit 1
        fi
        ;;
      *)
        echo "Unknown argument: $1" >&2
        usage
        exit 1
        ;;
    esac
    shift 2
  done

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
  local held regional

  while true; do
    if ! held="$(referencing_backends "${project}" "${prefix}")"; then
      return 1
    fi

    regional=""
    if [[ -n "${region}" ]] && ! regional="$(regional_gateway_backends "${project}" "${region}")"; then
      return 1
    fi

    if [[ -z "${held}" && -z "${regional}" ]]; then
      echo "No backend service references ${prefix}* -- the policy is free to delete."
      if [[ -n "${region}" ]]; then
        echo "No regional Gateway backend service left in ${region}."
      fi
      return 0
    fi

    if [[ -n "${held}" ]]; then
      echo "Still referenced by: $(echo "${held}" | awk '{print $1}' | paste -sd' ' -)"
    fi
    if [[ -n "${regional}" ]]; then
      echo "Regional Gateway backends still present: $(paste -sd' ' - <<<"${regional}")"
    fi

    if ((SECONDS + INTERVAL > deadline)); then
      echo >&2
      if [[ -n "${held}" ]]; then
        echo "The Gateway controller has not released the policy after ${timeout}s." >&2
      else
        echo "The Gateway controller has not removed the internal load balancer after ${timeout}s." >&2
      fi
      echo "That usually means it is gone -- the cluster deleted before it finished reconciling." >&2
      if [[ -n "${held}" ]]; then
        echo "Detach the policy by hand and re-run the task:" >&2
        echo "${held}" | awk -v p="${project}" \
          '{print "  gcloud compute backend-services update " $1 " --global --project " p " --security-policy=\"\""}' >&2
      fi
      if [[ -n "${regional}" ]]; then
        echo "Regional Gateway resources are left behind; list them with:" >&2
        echo "  gcloud compute forwarding-rules list --project ${project} --regions ${region} --filter='name~^gkegw1-'" >&2
      fi
      return 1
    fi

    local left=$((deadline - SECONDS))
    echo "  waiting for the Gateway controller (${left}s left)"
    sleep "${INTERVAL}"
  done
}

main "$@"
