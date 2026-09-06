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
# Usage: delegation-check.sh <domain>
#
set -euo pipefail

readonly RESOLVER="@1.1.1.1"

# Split on commas *before* stripping punctuation -- doing it the other way
# round removes the separators and collapses the list into one string.
# The trailing root dot is stripped so both sides compare equal.
normalise() {
  tr ',' '\n' | tr -d '[]" ' | sed -e 's/\.$//' -e '/^$/d' | sort -u
}

indent() {
  awk '{ print "  " $0 }'
}

main() {
  local domain="${1:?domain required}"
  local expected resolved

  if ! expected="$(terraform output -json dns_zone_name_servers 2>/dev/null | normalise)" \
    || [[ -z "${expected}" ]]; then
    echo "Cannot read dns_zone_name_servers from Terraform state." >&2
    echo "Run 'task prereqs' first -- the managed zone is created there." >&2
    exit 1
  fi

  resolved="$(dig +short NS "${domain}" "${RESOLVER}" | normalise || true)"

  echo "Expected (Cloud DNS):"
  echo "${expected}" | indent
  echo "Resolved (${domain}):"
  if [[ -z "${resolved}" ]]; then
    echo "  (none)"
  else
    echo "${resolved}" | indent
  fi
  echo

  if [[ -z "${resolved}" ]]; then
    echo "Not delegated. Register the expected nameservers at your registrar." >&2
    exit 1
  fi

  # A domain delegated to the *wrong* nameservers resolves fine but never
  # validates, so compare the sets rather than just checking for a response.
  if [[ "${expected}" != "${resolved}" ]]; then
    echo "Delegated, but to different nameservers than this zone expects." >&2
    echo "Certificate Manager will not validate until these match." >&2
    exit 1
  fi

  echo "Delegation is correct."
}

main "$@"
