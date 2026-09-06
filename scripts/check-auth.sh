#!/bin/bash
#
# Verify gcloud login, application-default credentials and project access.
#
# The gcloud account and application-default credentials are separate:
# Terraform uses the latter, and having one does not imply the other. A
# mismatch surfaces much later as a confusing authentication error, so both
# are checked here.
#
# Usage: check-auth.sh <project-id>
#
set -euo pipefail

main() {
  local project="${1:?project id required}"
  local account

  account="$(gcloud auth list --filter=status:ACTIVE --format='value(account)')"
  if [[ -z "${account}" ]]; then
    echo "No active gcloud account. Run: gcloud auth login" >&2
    exit 1
  fi

  if ! gcloud auth application-default print-access-token >/dev/null 2>&1; then
    echo "No application-default credentials. Run: gcloud auth application-default login" >&2
    exit 1
  fi

  if ! gcloud projects describe "${project}" >/dev/null 2>&1; then
    echo "Cannot access project ${project}. Check the project id in your tfvars." >&2
    exit 1
  fi

  printf '  ok      gcloud account: %s\n' "${account}"
  printf '  ok      application-default credentials\n'
  printf '  ok      project %s\n' "${project}"
}

main "$@"
