#!/bin/bash
#
# Report or request the GPU quota the gce-gpu-96gb workspace template needs.
#
# The quota that blocks a G4 build is GPUS-PER-GPU-FAMILY-per-project-region,
# and it is not named after the GPU: the family is a *dimension* on it, so
# searching the console for NVIDIA_RTX_PRO_6000 finds nothing. It defaults to
# zero -- not merely low -- so a project that has never asked cannot build a
# single g4-standard-48, and the failure lands at instance creation rather than
# at plan.
#
# Reporting is the default because a request is not always the right next step:
# quotaIncreaseEligibility says whether this project may ask at all, and
# NOT_ENOUGH_USAGE_HISTORY or NO_VALID_BILLING_ACCOUNT are answers no retry
# changes.
#
set -euo pipefail

readonly PROJECT="${1:?usage: gpu-quota.sh <project> <region> [--request <gpus> --email <email>]}"
readonly REGION="${2:?usage: gpu-quota.sh <project> <region> [--request <gpus> --email <email>]}"
shift 2

# The family the template's machine type carries. g4-standard-48 attaches one
# NVIDIA RTX PRO 6000 Blackwell implicitly -- there is no guest_accelerator
# block to read it from, so it is named here.
readonly GPU_FAMILY="NVIDIA_RTX_PRO_6000"
readonly QUOTA_ID="GPUS-PER-GPU-FAMILY-per-project-region"
readonly SERVICE="compute.googleapis.com"

value=""
email=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --request)
      value="${2:-}"
      shift 2
      ;;
    --email)
      email="${2:-}"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

report() {
  echo "Quota:  ${QUOTA_ID}"
  echo "Family: ${GPU_FAMILY}   Region: ${REGION}   Project: ${PROJECT}"
  echo

  local eligible
  eligible="$(gcloud beta quotas info describe "${QUOTA_ID}" \
    --service="${SERVICE}" \
    --project="${PROJECT}" \
    --format="value(quotaIncreaseEligibility.isEligible)" 2>/dev/null || true)"

  if [[ -z "${eligible}" ]]; then
    echo "  Could not read the quota. Is the Cloud Quotas API enabled, and does" >&2
    echo "  this account hold cloudquotas.quotas.get on ${PROJECT}?" >&2
    return 1
  fi

  echo "  increase eligible : ${eligible}"

  if [[ "${eligible}" != "True" ]]; then
    # The reason is only present when ineligible, so it is read separately
    # rather than printed as an empty line on the healthy path.
    gcloud beta quotas info describe "${QUOTA_ID}" \
      --service="${SERVICE}" \
      --project="${PROJECT}" \
      --format="value(quotaIncreaseEligibility.ineligibilityReason)" 2>/dev/null |
      sed 's/^/  reason            : /'
  fi

  echo
  echo "  Existing increase requests:"
  # Empty output means none has ever been filed, which is the state a fresh
  # project is in -- and is why the effective limit is the default of zero.
  gcloud beta quotas preferences list \
    --project="${PROJECT}" \
    --format="table[no-heading](name,quotaConfig.preferredValue,quotaConfig.grantedValue,reconciling)" \
    2>/dev/null | sed 's/^/    /' || true
}

request() {
  if ! [[ "${value}" =~ ^[0-9]+$ ]]; then
    echo "--request needs a whole number of GPUs, got '${value}'." >&2
    exit 1
  fi

  echo "Requesting ${value} x ${GPU_FAMILY} in ${REGION} for ${PROJECT}..."
  echo

  local args=(
    --project="${PROJECT}"
    --service="${SERVICE}"
    --quota-id="${QUOTA_ID}"
    --dimensions="region=${REGION},gpu_family=${GPU_FAMILY}"
    --preferred-value="${value}"
    --preference-id="rtxpro6000-${REGION}"
    --justification="GPU workspaces for the Coder deployment in ${PROJECT}"
  )

  # Google may need to ask a human about the request, and without an address it
  # has no one to ask. The flag is optional to gcloud; leaving it off silently
  # weakens the request rather than failing it.
  if [[ -n "${email}" ]]; then
    args+=(--email="${email}")
  fi

  gcloud beta quotas preferences create "${args[@]}"

  echo
  echo "Filed. A request is not a grant: grantedValue stays 0 while reconciling"
  echo "is true, and going from zero on a recently released GPU family is"
  echo "reviewed rather than auto-approved. Poll with:"
  echo
  echo "  task gpu-quota"
  echo
  echo "If it stalls, quote the request's traceId in a support case."
}

if [[ -n "${value}" ]]; then
  request
else
  report
fi
