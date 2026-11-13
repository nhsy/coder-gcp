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
# In premium a kubectl that cannot reach the cluster is fatal, not a no-op.
# `nodepool:start` runs `task gke` first, which authenticates through ADC, so a
# kubectl with expired gcloud credentials or no kubeconfig used to be read as
# "no Deployment" and the task went green with the provisioners still parked:
# every build queued forever, with no alert to say so in premium. The edition
# decides whether there is anything to do; kubectl is only asked once it does.
#
# Usage: provisioner-scale.sh <namespace> stop|start <edition>
#
set -euo pipefail

readonly USAGE="usage: provisioner-scale.sh <namespace> stop|start <edition>"
readonly NAMESPACE="${1:?${USAGE}}"
readonly ACTION="${2:?${USAGE}}"
readonly EDITION="${3:?${USAGE}}"
readonly DEPLOYMENT="coder-provisioner"
readonly ANNOTATION="coder-gcp/parked-replicas"

if [[ "${EDITION}" != "premium" ]]; then
  echo "coder_edition is ${EDITION}; no provisioner Deployment to ${ACTION}."
  exit 0
fi

if ! command -v kubectl >/dev/null 2>&1; then
  echo "kubectl is required to ${ACTION} the premium provisioners. See 'task deps'." >&2
  exit 1
fi

# --ignore-not-found separates the two cases the old probe conflated: a
# non-zero exit is the cluster refusing or unreachable, empty output is a
# Deployment that genuinely does not exist yet.
if ! found="$(kubectl -n "${NAMESPACE}" get deployment "${DEPLOYMENT}" --ignore-not-found -o name)"; then
  echo "Could not read deployment/${DEPLOYMENT} in ${NAMESPACE}. Run 'task credentials' and retry." >&2
  exit 1
fi

if [[ -z "${found}" ]]; then
  echo "No ${DEPLOYMENT} Deployment in ${NAMESPACE}; nothing to ${ACTION}."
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
