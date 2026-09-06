#!/bin/bash
#
# Enable the bootstrap Google APIs.
#
# This is deliberately the minimum set Terraform needs before it can enable
# anything else: serviceusage and cloudresourcemanager gate
# google_project_service itself, and compute is included because its
# enablement propagates slowly and its absence is the most common first-run
# failure.
#
# Every other API is owned by modules/prereqs (var.services). Do not duplicate
# that list here -- two lists of APIs drift, and the failure is silent.
#
# Usage: enable-apis.sh <project-id>
#
set -euo pipefail

readonly BOOTSTRAP_APIS=(
  serviceusage.googleapis.com
  cloudresourcemanager.googleapis.com
  compute.googleapis.com
)

readonly PROPAGATION_WAIT_SECONDS=30

main() {
  local project="${1:?project id required}"
  local enabled pending=() api

  gcloud config set project "${project}" --quiet

  enabled="$(gcloud services list --enabled --project "${project}" --format='value(config.name)')"

  for api in "${BOOTSTRAP_APIS[@]}"; do
    if grep -qx "${api}" <<<"${enabled}"; then
      printf '  ok      %s\n' "${api}"
    else
      pending+=("${api}")
    fi
  done

  if [[ "${#pending[@]}" -eq 0 ]]; then
    return 0
  fi

  printf '  enabling: %s\n' "${pending[*]}"
  gcloud services enable "${pending[@]}" --project "${project}"

  # API enablement is eventually consistent; a plan issued immediately can
  # still see SERVICE_DISABLED.
  printf '  waiting %ss for propagation\n' "${PROPAGATION_WAIT_SECONDS}"
  sleep "${PROPAGATION_WAIT_SECONDS}"
}

main "$@"
