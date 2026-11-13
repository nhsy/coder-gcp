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
# It then makes sure the external provisioners are connected, because applying
# the licence is not enough on its own. A provisioner that dials an unlicensed
# coderd gets a 403 and stops trying for good -- the process stays up and the
# pod stays Ready, since the chart has no probes -- so every provisioner started
# before the licence is inert until restarted. Comparing connected daemons with
# the Deployment's replica count catches that, and catches it on a re-run too.
#
set -euo pipefail

readonly USAGE="usage: coder-license.sh <tfvars> <edition> <deployment-url> <namespace>"
readonly TFVARS="${1:?${USAGE}}"
readonly EDITION="${2:?${USAGE}}"
readonly URL="${3:?${USAGE}}"
readonly NAMESPACE="${4:?${USAGE}}"
readonly DEPLOYMENT="coder-provisioner"

if [[ "${EDITION}" != "premium" ]]; then
  echo "coder_edition is ${EDITION}; no licence to apply."
  exit 0
fi

# Checked up front: without jq the claims parse below fails silently and the
# licence would be reported as malformed, and kubectl is what restarts inert
# provisioners. Both are optional elsewhere in the repo, so neither is assumed.
for tool in jq kubectl; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "${tool} is required to apply a Premium licence. See 'task deps'." >&2
    exit 1
  fi
done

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

# The CLI adds a license_expires_human claim to every listed licence, which the
# JWT does not carry, so it is dropped before comparing. Without that the match
# never succeeds, the licence is added again, and the server's unique index on
# the JWT rejects the duplicate with a 500.
if jq -e --argjson c "${claims}" \
  'any(.[]?; (.claims | del(.license_expires_human)) == $c)' <<<"${existing}" >/dev/null; then
  echo "Licence already applied."
else
  printf '%s' "${license}" | coder licenses add -f - >/dev/null
  echo "Licence applied."
fi

# Connected daemons against the replicas that should be connected, counting
# only daemons that belong to a running provisioner pod. A daemon is named
# after its pod, and one whose pod has gone -- evicted when the autoscaler
# consolidates nodes, or replaced by a restart -- stays in coderd's list until
# it is marked offline, which would otherwise inflate the count (it once read
# "4 of 3") and could hide a pod that has not connected.
connected() {
  local pods
  pods="$(kubectl -n "${NAMESPACE}" get pods -l app.kubernetes.io/name="${DEPLOYMENT}" \
    --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
  coder provisioner list -o json 2>/dev/null |
    jq --arg pods "${pods}" '($pods | split(" ")) as $p | [.[] | select(.name as $n | $p | index($n))] | length' \
      2>/dev/null || echo 0
}

if ! want="$(kubectl -n "${NAMESPACE}" get deployment "${DEPLOYMENT}" \
  -o jsonpath='{.spec.replicas}' 2>/dev/null)" || [[ -z "${want}" ]]; then
  echo "Could not read deployment/${DEPLOYMENT} in ${NAMESPACE}. Run 'task credentials' first." >&2
  exit 1
fi

# Zero wanted replicas would otherwise read as "0 of 0 connected" and pass.
# In premium that is never healthy: every build waits on these daemons. It is
# almost always provisioner-scale.sh's park left behind by a nodepool:start
# that could not reach the cluster.
if (( want == 0 )); then
  echo "deployment/${DEPLOYMENT} in ${NAMESPACE} is scaled to 0, so no premium build can run." >&2
  echo "If it was parked by nodepool:stop, run 'task nodepool:start' to restore it." >&2
  exit 1
fi

have="$(connected)"
if (( have >= want )); then
  echo "${have} of ${want} external provisioners connected."
  exit 0
fi

echo "${have} of ${want} external provisioners connected; restarting them so they dial the licensed deployment."
kubectl -n "${NAMESPACE}" rollout restart "deployment/${DEPLOYMENT}" >/dev/null
kubectl -n "${NAMESPACE}" rollout status "deployment/${DEPLOYMENT}" --timeout=10m >/dev/null

for _ in $(seq 1 30); do
  have="$(connected)"
  if (( have >= want )); then
    echo "${have} of ${want} external provisioners connected."
    exit 0
  fi
  sleep 10
done

echo "Only ${have} of ${want} external provisioners connected after a restart." >&2
echo "Check 'kubectl -n ${NAMESPACE} logs deployment/${DEPLOYMENT}'." >&2
exit 1
