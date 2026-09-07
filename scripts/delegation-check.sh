#!/bin/bash
#
# Compare the managed zone's nameservers against what actually resolves.
#
# A newly created zone is authoritative for nothing until its nameservers are
# registered at the registrar. Certificate Manager cannot validate its DNS
# authorization until that delegation resolves, and the certificate sits in
# PROVISIONING indefinitely with no useful error.
#
# The domain is passed in rather than read from `terraform output`, because a
# targeted apply (task prereqs) only writes the outputs reachable from the
# targeted module -- coder_fqdn does not exist until the full graph is applied,
# which is long after this check needs to pass.
#
# With --wait, polls until delegation resolves or the timeout expires, which is
# what you want immediately after registering the nameservers: propagation is
# not instant and the honest answer to a first failure is usually "not yet".
# Only the delegation itself is retried -- a missing managed zone is a state
# that no amount of waiting changes, so it still fails immediately.
#
# Usage: delegation-check.sh <domain> [--wait [seconds]]
#
set -euo pipefail

readonly RESOLVER="@1.1.1.1"
readonly DEFAULT_TIMEOUT=300
readonly INTERVAL=15

# Split on commas *before* stripping punctuation -- doing it the other way
# round removes the separators and collapses the list into one string.
# The trailing root dot is stripped so both sides compare equal.
normalise() {
  tr ',' '\n' | tr -d '[]" ' | sed -e 's/\.$//' -e '/^$/d' | sort -u
}

indent() {
  awk '{ print "  " $0 }'
}

# One comparison. Prints the two sets, returns 0 when they match. Deliberately
# quiet about *why* it failed -- the caller decides whether a mismatch is final
# or just the current state of a propagation it is still waiting on.
check_once() {
  local domain="$1" expected="$2"
  local resolved

  resolved="$(dig +short NS "${domain}" "${RESOLVER}" | normalise || true)"

  echo "Expected (Cloud DNS):"
  echo "${expected}" | indent
  echo "Resolved (${domain}):"
  if [[ -z "${resolved}" ]]; then
    echo "  (none)"
  else
    echo "${resolved}" | indent
  fi

  [[ -n "${resolved}" && "${expected}" == "${resolved}" ]]
}

# A domain delegated to the *wrong* nameservers resolves fine but never
# validates, so the failure text distinguishes the two cases.
report_failure() {
  local domain="$1"

  if [[ -z "$(dig +short NS "${domain}" "${RESOLVER}" || true)" ]]; then
    echo "Not delegated. Register the expected nameservers at your registrar." >&2
  else
    echo "Delegated, but to different nameservers than this zone expects." >&2
    echo "Certificate Manager will not validate until these match." >&2
  fi
}

main() {
  local domain="${1:?domain required}"
  local expected timeout=0
  shift

  # Reject anything else rather than ignoring it. A flag meant for terraform
  # arriving here means a caller passed CLI_ARGS through by mistake, and
  # silently continuing hides that.
  if [[ $# -gt 0 ]]; then
    if [[ "$1" != "--wait" ]]; then
      echo "Unknown argument: $1" >&2
      echo "Usage: delegation-check.sh <domain> [--wait [seconds]]" >&2
      exit 1
    fi

    timeout="${2:-${DEFAULT_TIMEOUT}}"
    if ! [[ "${timeout}" =~ ^[0-9]+$ ]]; then
      echo "--wait takes a number of seconds, got: ${timeout}" >&2
      exit 1
    fi
  fi

  # Read once, outside the loop. The zone's nameservers are fixed at creation;
  # it is the registrar's side of the delegation that is being waited on.
  if ! expected="$(terraform output -json dns_zone_name_servers 2>/dev/null | normalise)" \
    || [[ -z "${expected}" ]]; then
    echo "Cannot read dns_zone_name_servers from Terraform state." >&2
    echo "Run 'task prereqs' first -- the managed zone is created there." >&2
    exit 1
  fi

  local deadline=$((SECONDS + timeout))

  while true; do
    if check_once "${domain}" "${expected}"; then
      echo
      echo "Delegation is correct."
      return 0
    fi

    if (( SECONDS + INTERVAL > deadline )); then
      echo
      report_failure "${domain}"
      if (( timeout > 0 )); then
        echo "Still not delegated after ${timeout}s." >&2
      fi
      return 1
    fi

    local left=$((deadline - SECONDS))
    local remaining="${left}s"
    if (( left >= 120 )); then
      remaining="$((left / 60))m"
    fi

    echo "  not yet -- retrying in ${INTERVAL}s (${remaining} left)"
    echo
    sleep "${INTERVAL}"
  done
}

main "$@"
