#!/bin/bash
#
# List the pods in each namespace and report the ones that are not healthy.
#
# `kubectl get pods` on its own is a wall of text that an operator has to read
# rather than a verdict, and the unhealthy line is rarely the one that catches
# the eye. This prints the same listing and then names the exceptions.
#
# Healthy means Running with every container ready, or Completed. A pod that is
# Running with 1/2 containers ready reads as fine in the STATUS column and is
# not, which is the case this exists to catch.
#
# Exits non-zero if any pod is unhealthy or a namespace cannot be read, so it
# works as a gate. `task status` calls it with ignore_error and reports instead.
#
# Usage: pod-health.sh <namespace> [namespace...]
#
set -euo pipefail

unhealthy_in() {
  # READY is "n/m" and STATUS is the phase or the waiting reason. The ready
  # comparison applies to Running only: a Completed pod reports 0/1 by
  # definition, and testing it there would flag every finished job.
  awk '{
    split($2, ready, "/")
    if ($3 != "Running" && $3 != "Completed") print
    else if ($3 == "Running" && ready[1] != ready[2]) print
  }'
}

main() {
  local rc=0

  if [[ $# -eq 0 ]]; then
    echo "At least one namespace is required." >&2
    exit 1
  fi

  for ns in "$@"; do
    echo "Namespace ${ns}:"

    local pods
    if ! pods="$(kubectl get pods -n "${ns}" --no-headers 2>&1)"; then
      echo "  cannot read: ${pods}" >&2
      rc=1
      continue
    fi

    if [[ -z "${pods}" ]]; then
      echo "  (no pods)"
      continue
    fi

    kubectl get pods -n "${ns}" -o wide | sed 's/^/  /'

    local bad
    bad="$(printf '%s\n' "${pods}" | unhealthy_in)"

    if [[ -n "${bad}" ]]; then
      echo
      echo "  Not healthy:" >&2
      printf '%s\n' "${bad}" | sed 's/^/    /' >&2
      rc=1
    fi

    echo
  done

  return "${rc}"
}

main "$@"
