#!/bin/bash
#
# Verify the CLIs this project depends on are installed.
#
set -euo pipefail

readonly REQUIRED_TOOLS=(terraform gcloud kubectl helm pre-commit git)

# Needed only for the coder: tasks -- owner bootstrap and template pushes --
# which are separate deploys from the infrastructure apply. Reported, not fatal.
readonly OPTIONAL_TOOLS=(coder docker)

main() {
  local missing=0 tool

  for tool in "${REQUIRED_TOOLS[@]}"; do
    if command -v "${tool}" >/dev/null 2>&1; then
      printf '  ok      %s\n' "${tool}"
    else
      printf '  MISSING %s\n' "${tool}"
      missing=1
    fi
  done

  for tool in "${OPTIONAL_TOOLS[@]}"; do
    if command -v "${tool}" >/dev/null 2>&1; then
      printf '  ok      %s\n' "${tool}"
    else
      printf '  absent  %s (optional -- needed for task coder:template:push)\n' "${tool}"
    fi
  done

  if [[ "${missing}" -ne 0 ]]; then
    echo "Install the missing tools and re-run." >&2
    exit 1
  fi
}

main "$@"
