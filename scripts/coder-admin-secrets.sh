#!/bin/bash
#
# Generate the Coder owner password into Secret Manager.
#
# modules/prereqs creates the secret as an empty shell; versions are populated
# out of band, which is what this does. The password is generated here rather
# than supplied: a value that is never typed cannot end up in shell history, in
# a committed file, or in front of gitleaks.
#
# The email and username that go with it are not secret and live in
# environments/*.tfvars, where task coder:init reads them.
#
# Usage: coder-admin-secrets.sh <project>
#        coder-admin-secrets.sh <project> --show
#
set -euo pipefail

readonly PASSWORD_SECRET="coder-admin-password"

# The secret id carries the random suffix modules/prereqs appends, and a
# targeted apply never writes the secret_ids output, so the name has to be
# discovered rather than read from state. cert:status looks its certificate up
# by domain for the same reason.
#
# The filter matches against the full resource path -- projects/N/secrets/ID --
# even though --format prints the bare id, so the pattern anchors on the
# trailing path segment. A leading ^ matches nothing at all.
#
# There is deliberately no --limit. gcloud applies --limit BEFORE --filter, so
# --limit=1 keeps whichever secret sorts first in the project and then filters
# that single candidate: coder-admin-email-* sorts ahead of
# coder-admin-password-*, so the match silently disappears and the secret looks
# absent while sitting in plain sight. Match first, take the head after.
secret_id() {
  local project="$1" matches count

  matches="$(gcloud secrets list --project "${project}" \
    --filter="name ~ /${PASSWORD_SECRET}-[a-z0-9]+\$" --format='value(name)' 2>/dev/null || true)"
  count="$(grep -c . <<<"${matches}" || true)"

  if [[ "${count}" -eq 0 ]]; then
    echo "No secret matching '${PASSWORD_SECRET}-*' in ${project}." >&2
    echo "The shell is created by modules/prereqs -- run 'task prereqs' first." >&2
    return 1
  fi

  # More than one match means an old suffix survived a rebuild. Writing to
  # either would be a guess, and the wrong guess is a credential Coder never
  # sees, so refuse rather than pick.
  if [[ "${count}" -gt 1 ]]; then
    echo "Several secrets match '${PASSWORD_SECRET}-*':" >&2
    echo "${matches}" | awk '{ print "  " $0 }' >&2
    echo "Remove the stale one before seeding." >&2
    return 1
  fi

  echo "${matches}"
}

has_version() {
  local project="$1" id="$2" versions

  # No --limit, for the reason given on secret_id above: gcloud applies it
  # before the filter, so --limit=1 would test only the newest version and
  # report "no version" whenever that one happens to be disabled or destroyed
  # while an enabled one survives beneath it.
  versions="$(gcloud secrets versions list "${id}" --project "${project}" \
    --filter='state=enabled' --format='value(name)' 2>/dev/null || true)"

  [[ -n "${versions}" ]]
}

main() {
  local project="${1:-}" mode="${2:-}" id

  if [[ -z "${project}" ]]; then
    echo "Usage: $(basename "$0") <project> [--show]" >&2
    exit 2
  fi

  id="$(secret_id "${project}")"

  if [[ "${mode}" == "--show" ]]; then
    if ! has_version "${project}" "${id}"; then
      echo "No version of ${id} yet. Run 'task coder:admin:secrets' first." >&2
      exit 1
    fi
    gcloud secrets versions access latest --secret "${id}" --project "${project}"
    echo
    return 0
  fi

  # Adding a version to a secret Coder already knows the old value of would
  # leave the two out of step -- the account keeps the original password and
  # the secret no longer matches it. Rotation is a deliberate act, not a re-run.
  if has_version "${project}" "${id}"; then
    echo "${id} already has a version; leaving it alone."
    echo "Copy it with 'task coder:admin:password'."
    return 0
  fi

  # 24 random bytes, base64. Comfortably past Coder's minimum, and it is piped
  # straight through -- the plaintext is never assigned to a variable, and
  # --data-file=- keeps it out of the process table that --data= would expose it to.
  openssl rand -base64 24 | tr -d '\n' |
    gcloud secrets versions add "${id}" --project "${project}" --data-file=- >/dev/null

  echo "Generated a password into ${id}."
  echo "Next: task coder:init"
}

main "$@"
