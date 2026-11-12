#!/bin/bash
#
# Block until every pod matching a selector is Ready.
#
# This sits between the apply and armor-check.sh in `task all`, and it is there
# for the error message rather than for the wait. armor:check curls the public
# Coder URL from inside the cluster, so a coderd that is not yet serving comes
# back as a 502 through the load balancer -- which armor:check reports as "the
# load balancer or Coder itself may be unhealthy" on a task whose name says
# Cloud Armor. Failing here instead names the pod that is not ready.
#
# helm_release.coder leaves `wait` at its default of true, so a clean apply has
# already waited for this and the check passes immediately. It is the paths
# that do not go through a fresh apply that need it: a pod rescheduled after the
# apply returned, a re-run of `task all` over an existing deployment, or an
# armor:check run by hand.
#
# `kubectl wait` cannot start the job on its own. Given a selector that matches
# nothing it exits 1 with "no matching resources found" rather than waiting for
# something to appear, which is exactly the state a deployment is in for the
# first seconds after a release is created. So existence is polled first, and
# only then is readiness waited on.
#
# Usage: pod-wait.sh <namespace> <selector> [timeout-seconds]
#
set -euo pipefail

readonly DEFAULT_TIMEOUT=300
readonly INTERVAL=5

# Wait for the selector to match anything at all. Returns 1 if the deadline
# passes with nothing there, which is a different failure from pods that exist
# and will not become ready, and is reported as such.
wait_for_existence() {
  local namespace="$1" selector="$2" deadline="$3"
  local count

  while true; do
    count="$(kubectl get pods -n "${namespace}" -l "${selector}" \
      --no-headers 2>/dev/null | grep -c . || true)"

    if [[ "${count}" -gt 0 ]]; then
      echo "Found ${count} pod(s) matching ${selector}."
      return 0
    fi

    if ((SECONDS + INTERVAL > deadline)); then
      return 1
    fi

    echo "  no pods matching ${selector} yet -- retrying in ${INTERVAL}s"
    sleep "${INTERVAL}"
  done
}

# The namespace listing, on the way out of a failure. The pod that is not ready
# is frequently not the one named by the selector -- coderd stays unready while
# PostgreSQL is the thing that is actually stuck -- so show the lot.
report_failure() {
  local namespace="$1"

  echo >&2
  echo "Pods in ${namespace}:" >&2
  kubectl get pods -n "${namespace}" -o wide 2>&1 | sed 's/^/  /' >&2
  echo >&2
  echo "'task coder:logs' and 'task coder:events' say why." >&2
}

main() {
  local namespace="${1:?namespace required}"
  local selector="${2:?selector required}"
  local timeout="${3:-${DEFAULT_TIMEOUT}}"

  if ! [[ "${timeout}" =~ ^[0-9]+$ ]]; then
    echo "Timeout must be a number of seconds, got: ${timeout}" >&2
    exit 1
  fi

  # Fail fast on the one condition waiting cannot fix, as delegation:check and
  # armor:check both do: no namespace means no credentials or no `task k8s`,
  # and neither is a state that appears on its own.
  if ! kubectl get namespace "${namespace}" >/dev/null 2>&1; then
    echo "Cannot reach the '${namespace}' namespace." >&2
    echo "Run 'task credentials', and 'task k8s' if it does not exist yet." >&2
    exit 1
  fi

  local deadline=$((SECONDS + timeout))

  echo "Waiting for pods matching ${selector} in ${namespace}..."

  if ! wait_for_existence "${namespace}" "${selector}" "${deadline}"; then
    echo >&2
    echo "No pods matching ${selector} appeared within ${timeout}s." >&2
    report_failure "${namespace}"
    exit 1
  fi

  # Spend what is left of the budget on readiness rather than a fresh timeout,
  # so the task as a whole honours the number it was given.
  local remaining=$((deadline - SECONDS))
  if ((remaining < 1)); then
    remaining=1
  fi

  if ! kubectl wait --for=condition=Ready pod \
    -l "${selector}" -n "${namespace}" --timeout="${remaining}s"; then
    echo >&2
    echo "Pods matching ${selector} did not become Ready within ${timeout}s." >&2
    report_failure "${namespace}"
    exit 1
  fi

  echo "All pods matching ${selector} are Ready."
}

main "$@"
