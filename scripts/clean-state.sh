#!/bin/bash
#
# Delete local Terraform state, refusing while it still manages resources.
#
# There is no remote backend configured, so terraform.tfstate is the only
# record of what exists in GCP. Deleting it while resources are live does not
# remove them -- it orphans them. The GKE cluster, NAT addresses and load
# balancer keep billing and have to be found and deleted by hand.
#
# The resource count is read from the state file directly rather than through
# `terraform state list`, which needs an initialised working directory and
# would report zero after `task clean` has removed .terraform.
#
set -euo pipefail

readonly STATE_FILE="terraform.tfstate"

count_resources() {
  [[ -f "${STATE_FILE}" ]] || { echo 0; return; }

  python3 - "${STATE_FILE}" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as fh:
        state = json.load(fh)
except (OSError, ValueError):
    print(0)
else:
    print(sum(len(r.get("instances", [])) for r in state.get("resources", [])))
PY
}

main() {
  local count
  count="$(count_resources)"

  if [[ "${count}" -gt 0 ]]; then
    echo "Local state still manages ${count} resource instance(s)." >&2
    echo >&2
    echo "Deleting it now leaves that infrastructure running, unmanaged and" >&2
    echo "billing. Run 'task destroy' first." >&2
    echo >&2
    echo "Set FORCE=1 to delete the state anyway." >&2

    if [[ "${FORCE:-0}" != "1" ]]; then
      exit 1
    fi

    echo "FORCE=1 set; deleting state and orphaning ${count} resource(s)." >&2
  fi

  rm -f "${STATE_FILE}" "${STATE_FILE}.backup" .terraform.tfstate.lock.info
  rm -rf terraform.tfstate.d
  echo "Local state removed."
}

main "$@"
