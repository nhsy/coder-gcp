#!/bin/bash
#
# Park and restore the premium external provisioners around a node-pool stop.
#
# `task nodepool:stop` resizes every pool to zero, but the provisioners are a
# Deployment: their pods go Pending, and the provisioner pool autoscales from
# zero, so the cluster autoscaler adds a node straight back for them. In
# premium that left one provisioner node billing while coderd was down.
#
# So `stop` scales the Deployment to zero first, recording the replica count on
# it as an annotation, and `start` restores that count once the pools are back.
# Recording it rather than assuming the default keeps a provisioner_replicas
# override intact. In community there is no Deployment and both are no-ops.
#
# Usage: provisioner-scale.sh <namespace> stop|start
#
set -euo pipefail

readonly NAMESPACE="${1:?usage: provisioner-scale.sh <namespace> stop|start}"
readonly ACTION="${2:?usage: provisioner-scale.sh <namespace> stop|start}"
readonly DEPLOYMENT="coder-provisioner"
readonly ANNOTATION="coder-gcp/parked-replicas"

if ! command -v kubectl >/dev/null 2>&1; then
  echo "kubectl not found; skipping the provisioner Deployment." >&2
  exit 0
fi

if ! kubectl -n "${NAMESPACE}" get deployment "${DEPLOYMENT}" >/dev/null 2>&1; then
  echo "No ${DEPLOYMENT} Deployment (community edition, or no cluster); nothing to do."
  exit 0
fi

case "${ACTION}" in
  stop)
    replicas="$(kubectl -n "${NAMESPACE}" get deployment "${DEPLOYMENT}" -o jsonpath='{.spec.replicas}')"
    # A second stop must not overwrite the recorded count with the zero the
    # first one left behind.
    if [[ "${replicas}" -eq 0 ]]; then
      echo "${DEPLOYMENT} is already parked."
      exit 0
    fi
    kubectl -n "${NAMESPACE}" annotate deployment "${DEPLOYMENT}" --overwrite \
      "${ANNOTATION}=${replicas}" >/dev/null
    kubectl -n "${NAMESPACE}" scale deployment "${DEPLOYMENT}" --replicas=0 >/dev/null
    echo "Parked ${DEPLOYMENT} (was ${replicas} replicas)."
    ;;
  start)
    replicas="$(kubectl -n "${NAMESPACE}" get deployment "${DEPLOYMENT}" \
      -o jsonpath="{.metadata.annotations.coder-gcp/parked-replicas}")"
    if [[ -z "${replicas}" ]]; then
      echo "${DEPLOYMENT} was not parked; leaving it as it is."
      exit 0
    fi
    kubectl -n "${NAMESPACE}" scale deployment "${DEPLOYMENT}" --replicas="${replicas}" >/dev/null
    kubectl -n "${NAMESPACE}" annotate deployment "${DEPLOYMENT}" "${ANNOTATION}-" >/dev/null
    echo "Restored ${DEPLOYMENT} to ${replicas} replicas."
    ;;
  *)
    echo "Unknown action '${ACTION}'; expected stop or start." >&2
    exit 1
    ;;
esac
