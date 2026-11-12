#!/bin/bash
#
# Apply the Coder Premium licence from Secret Manager to the deployment.
#
# Terraform writes the licence into the coder-license-<id> secret write-only,
# from the ephemeral coder_license variable, so it is never in state. What
# Terraform cannot do is apply it: coderd has no environment variable or Helm
# value that loads a licence, only the API, and calling the API during an apply
# would make the infrastructure depend on DNS, TLS and a Coder session. So this
# runs in coder:bootstrap after coder:session, before the template pushes --
# a premium push's server-side plan needs a licensed external provisioner.
#
# Idempotent: a licence whose claims already match one the deployment holds is
# not added again. The JWT travels by stdin at every step, never as an argument,
# so it never reaches the process table.
#
set -euo pipefail

readonly PROJECT="${1:?usage: coder-license.sh <project> <edition>}"
readonly EDITION="${2:?usage: coder-license.sh <project> <edition>}"
readonly LICENSE_SECRET="coder-license"

if [[ "${EDITION}" != "premium" ]]; then
  echo "coder_edition is ${EDITION}; no licence to apply."
  exit 0
fi

# Match first and take the head afterwards: --limit with --filter truncates the
# fetch before filtering (see CLAUDE.md, Gotchas).
matches="$(gcloud secrets list --project "${PROJECT}" \
  --filter="name ~ /${LICENSE_SECRET}-[a-z0-9]+\$" --format='value(name)' 2>/dev/null || true)"
count="$(grep -c . <<<"${matches}" || true)"

if [[ "${count}" -ne 1 ]]; then
  echo "Expected one secret matching '${LICENSE_SECRET}-*' in ${PROJECT}, found ${count}." >&2
  echo "The shell is created by modules/prereqs -- run 'task prereqs' first." >&2
  exit 1
fi
secret="$(basename "${matches}")"

# Resolved into a variable and checked, so a failed lookup stops here rather
# than handing an empty licence to the CLI, which would prompt for one.
license="$(gcloud secrets versions access latest --secret "${secret}" --project "${PROJECT}" 2>/dev/null || true)"

if [[ -z "${license}" ]]; then
  echo "${secret} has no version in ${PROJECT}." >&2
  echo "Set coder_license in environments/dev.tfvars and run 'task prereqs'." >&2
  exit 1
fi

# The JWT payload is base64url without padding. The server stores these claims
# verbatim, so they are what identifies an already-applied licence.
payload="$(cut -d. -f2 <<<"${license}" | tr '_-' '/+')"
while (( ${#payload} % 4 )); do payload+="="; done
claims="$(base64 --decode <<<"${payload}" 2>/dev/null | jq -c . 2>/dev/null || true)"

if [[ -z "${claims}" ]]; then
  echo "The value in ${secret} is not a JWT. Check coder_license in environments/dev.tfvars." >&2
  exit 1
fi

# Needs a session, which coder:session provides earlier in the bootstrap chain.
# stderr is kept apart: the CLI prints warnings there (a client/server version
# mismatch, for one) that would corrupt the JSON on stdout.
if ! existing="$(coder licenses list -o json 2>/dev/null)"; then
  echo "Could not list licences on this deployment. Run 'task coder:session' first." >&2
  exit 1
fi

if jq -e --argjson c "${claims}" 'any(.[]?; .claims == $c)' <<<"${existing}" >/dev/null; then
  echo "Licence already applied. Nothing to do."
  exit 0
fi

printf '%s' "${license}" | coder licenses add -f - >/dev/null
echo "Licence applied."
