#!/bin/bash
#
# Ensure the Coder CLI holds a valid session for this deployment.
#
# `task coder:init` creates the owner account and, when it does, `coder login`
# leaves a session behind. It returns early on an already-claimed deployment,
# though -- which is the common case on a re-run -- so the chain reached the
# template pushes with whatever session the CLI happened to be holding. After a
# destroy and rebuild that token is for a database that no longer exists, and
# the push dies mid-chain with "You are signed out or your session has expired"
# after the account steps have already run.
#
# This is idempotent by probing first: a working session costs one API call and
# nothing else. Only when there is not one does it mint a new one from the
# password in Secret Manager -- the same credential coder-init.sh uses, and the
# only one this deployment ever generates.
#
set -euo pipefail

readonly PROJECT="${1:?usage: coder-session.sh <project> <url> <email>}"
readonly URL="${2:?usage: coder-session.sh <project> <url> <email>}"
readonly EMAIL="${3:?usage: coder-session.sh <project> <url> <email>}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

# The CLI holds one session for one deployment. A working session for some
# other deployment passes the probe below just as well, and every later step of
# the bootstrap -- the licence, the template pushes -- would then land there.
# So the session only counts if it is for this URL.
current="$(coder whoami 2>/dev/null | sed -n 's/.*running at \([^ ,]*\).*/\1/p' || true)"

# A session the CLI can actually use, rather than one that merely exists: this
# is the call the template push makes, so it fails for the same reasons.
if [[ "${current%/}" == "${URL%/}" ]] && coder templates list >/dev/null 2>&1; then
  echo "Coder CLI already has a valid session for ${URL}. Nothing to do."
  exit 0
fi

if [[ -n "${current}" && "${current%/}" != "${URL%/}" ]]; then
  echo "Coder CLI is signed in to ${current}, not ${URL}; replacing that session."
fi

echo "No valid Coder session. Minting one for ${EMAIL} at ${URL}..."

# Resolved into a variable and checked, never inlined into the call below.
# Bash does not apply set -e to a command substitution in an assignment prefix
# when the command has a command word, so an inline form would swallow a failed
# Secret Manager lookup and carry on with an empty password -- which the API
# answers with a 401 that reads as a wrong password rather than a missing one.
password="$("${SCRIPT_DIR}/coder-admin-secrets.sh" "${PROJECT}" --show | tr -d '\n')"

if [[ -z "${password}" ]]; then
  echo "Could not read the owner password from Secret Manager in ${PROJECT}." >&2
  echo "Run 'task coder:admin:secrets' first, or 'task coder:login' to sign in by hand." >&2
  exit 1
fi

# --data @- rather than --data, so the password never reaches the process table.
# The JSON is built with printf and no escaping because the password is base64
# from coder-admin-secrets.sh -- [A-Za-z0-9+/=], which contains no quote or
# backslash. A hand-set password could break that assumption; this deployment
# never has one, because the secret is generated and never typed.
response="$(
  printf '{"email":"%s","password":"%s"}' "${EMAIL}" "${password}" |
    curl -sS --max-time 30 \
      -X POST \
      -H 'Content-Type: application/json' \
      --data @- \
      "${URL}/api/v2/users/login"
)"

token="$(printf '%s' "${response}" |
  sed -n 's/.*"session_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"

if [[ -z "${token}" ]]; then
  echo "Login failed at ${URL}. The API returned:" >&2
  # The response carries a message and no credential on this path, so it is
  # safe to show and is the only thing that explains a 401 against a 404.
  printf '%s\n' "${response}" >&2
  exit 1
fi

# By environment rather than --token, which the CLI's own help recommends: a
# token on a command line is readable in `ps` by every user on the machine.
# --use-token-as-session stores this token instead of generating a second one.
export CODER_SESSION_TOKEN="${token}"
coder login "${URL}" --use-token-as-session >/dev/null

echo "Signed in to ${URL} as ${EMAIL}."
