#!/bin/bash
#
# Fetch kubectl credentials for the cluster.
#
# Project and region are passed in rather than read from `terraform output`: a
# targeted apply only writes the outputs reachable from the targeted module,
# so plain variable outputs like project and region are absent until the full
# graph has been applied.
#
# Usage: get-credentials.sh <project-id> <region>
#
set -euo pipefail

main() {
  local project="${1:?project id required}"
  local region="${2:?region required}"
  local cluster

  if ! cluster="$(terraform output -raw gke_cluster_name 2>/dev/null)" || [[ -z "${cluster}" ]]; then
    echo "Cannot read gke_cluster_name from Terraform state. Run 'task gke' first." >&2
    exit 1
  fi

  gcloud container clusters get-credentials "${cluster}" \
    --region "${region}" \
    --project "${project}"
}

main "$@"
