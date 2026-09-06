#!/bin/bash
#
# Resize node pools, for shutting the lab down out of hours.
#
# With no pool named, every pool in the cluster is resized. Node counts are
# per zone on a regional cluster, so a count of 1 yields one node per zone.
#
# This deliberately uses gcloud rather than Terraform. Terraform's declared
# node_count stays as it is, so `task nodepool:start` (which runs `task gke`)
# restores the pools by reconciling that drift -- there is one source of truth
# for what "up" means, and shutting down never edits it.
#
# Usage: resize-nodes.sh <project> <region> <count> [pool...]
#
set -euo pipefail

discover_pools() {
  local project="$1" region="$2" cluster="$3"

  gcloud container node-pools list \
    --cluster "${cluster}" --region "${region}" --project "${project}" \
    --format='value(name)'
}

main() {
  local project="${1:?project required}"
  local region="${2:?region required}"
  local count="${3:?node count required}"
  shift 3

  local cluster pool
  local -a pools=("$@")

  if ! [[ "${count}" =~ ^[0-9]+$ ]]; then
    echo "Node count must be a non-negative integer, got '${count}'." >&2
    exit 1
  fi

  cluster="$(gcloud container clusters list \
    --project "${project}" --region "${region}" \
    --format='value(name)' --limit=1)"

  if [[ -z "${cluster}" ]]; then
    echo "No cluster found in ${project}/${region}. Run 'task gke' first." >&2
    exit 1
  fi

  if [[ "${#pools[@]}" -eq 0 ]]; then
    while IFS= read -r pool; do
      [[ -n "${pool}" ]] && pools+=("${pool}")
    done < <(discover_pools "${project}" "${region}" "${cluster}")
  fi

  if [[ "${#pools[@]}" -eq 0 ]]; then
    echo "No node pools found in ${cluster}." >&2
    exit 1
  fi

  for pool in "${pools[@]}"; do
    echo "Resizing ${cluster}/${pool} to ${count} node(s) per zone..."
    gcloud container clusters resize "${cluster}" \
      --node-pool "${pool}" \
      --num-nodes "${count}" \
      --project "${project}" \
      --region "${region}" \
      --quiet
  done

  if [[ "${count}" -eq 0 ]]; then
    echo
    echo "All node pools are at zero. Coder is unavailable until 'task nodepool:start'."
    echo "Persistent volumes and the database survive; running workspaces do not."
    echo "The GKE control plane fee continues regardless -- only nodes stop billing."
  fi
}

main "$@"
