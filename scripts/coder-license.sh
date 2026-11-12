#!/bin/bash
#
# Apply the Coder Premium licence from the tfvars file to the deployment.
#
# The licence lives in coder_license in the gitignored environments/dev.tfvars
# and nowhere else: Terraform declares the variable only to refuse a premium
# plan without one, and neither Helm chart reads it. coderd loads a licence
# through its API alone, and calling the API during an apply would make the
# infrastructure depend on DNS, TLS and a Coder session. So this runs in
# coder:bootstrap after coder:session, before the template pushes -- a premium
# push's server-side plan needs a licensed external provisioner.
#
# Idempotent: a licence whose claims already match one the deployment holds is
# not added again. The JWT is read from the file and passed by stdin, never as
# an argument, so it never reaches the process table.
#
set -euo pipefail

readonly USAGE="usage: coder-license.sh <tfvars> <edition> <deployment-url>"
readonly TFVARS="${1:?${USAGE}}"
readonly EDITION="${2:?${USAGE}}"
readonly URL="${3:?${USAGE}}"

if [[ "${EDITION}" != "premium" ]]; then
  echo "coder_edition is ${EDITION}; no licence to apply."
  exit 0
fi

# Resolved into a variable and checked, so a missing value stops here rather
# than handing an empty licence to the CLI, which would prompt for one.
license="$(awk -F'"' '/^coder_license[[:space:]]*=/ {print $2}' "${TFVARS}")"

if [[ -z "${license}" ]]; then
  echo "coder_license is not set in ${TFVARS}." >&2
  exit 1
fi

# The JWT payload is base64url without padding. The server stores these claims
# verbatim, so they are what identifies an already-applied licence.
payload="$(cut -d. -f2 <<<"${license}" | tr '_-' '/+')"
while (( ${#payload} % 4 )); do payload+="="; done
claims="$(base64 --decode <<<"${payload}" 2>/dev/null | jq -c . 2>/dev/null || true)"

if [[ -z "${claims}" ]]; then
  echo "coder_license in ${TFVARS} is not a JWT." >&2
  exit 1
fi

# The CLI holds one session for one deployment, and every call below goes to
# whichever that is. A session left from another deployment would otherwise
# receive this licence, so refuse unless it is this one. Not --url: that would
# send the other deployment's token to this URL.
if ! current="$(coder whoami 2>/dev/null | sed -n 's/.*running at \([^ ,]*\).*/\1/p')"; then
  current=""
fi
if [[ "${current%/}" != "${URL%/}" ]]; then
  echo "The Coder CLI is signed in to '${current:-nothing}', not ${URL}." >&2
  echo "Run 'task coder:session' to sign in to this deployment first." >&2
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
