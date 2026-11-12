#!/bin/bash
#
# Create the initial Coder owner account.
#
# `coder login` doubles as the first-user bootstrap: given the CODER_FIRST_USER_*
# environment, it creates the owner and logs in with it in one call. coderd only
# accepts that once -- the endpoint closes as soon as any user exists -- so this
# is a bootstrap, not a reconciler, and re-running it is a no-op rather than an
# error.
#
# The email and username come from environments/*.tfvars via the Taskfile; only
# the password is read from Secret Manager. It is passed by environment rather
# than by flag, because --first-user-password on the command line is visible in
# ps output to every user on the machine.
#
# Usage: coder-init.sh <project> <coder-url> <email> <username>
#
set -euo pipefail

readonly PASSWORD_SECRET="coder-admin-password"

# The suffix on the secret id is random per deployment, so the name is
# discovered rather than assumed. gcloud filters on the full resource path even
# though --format prints the bare id, hence the leading slash.
#
# No --limit here, and it is not an oversight: gcloud applies --limit BEFORE
# --filter, so --limit=1 keeps whichever secret sorts first in the project and
# then filters that one candidate. coder-admin-email-* sorts ahead of
# coder-admin-password-*, so the lookup returned nothing while the secret sat
# there in plain sight. Match first, take the head after.
admin_password() {
  local project="$1" matches count id

  matches="$(gcloud secrets list --project "${project}" \
    --filter="name ~ /${PASSWORD_SECRET}-[a-z0-9]+\$" --format='value(name)' 2>/dev/null || true)"
  count="$(grep -c . <<<"${matches}" || true)"

  if [[ "${count}" -eq 0 ]]; then
    echo "No secret matching '${PASSWORD_SECRET}-*' in ${project}. Run 'task prereqs' first." >&2
    return 1
  fi

  # More than one means an old suffix survived a rebuild. Logging in with the
  # wrong one creates the owner against a password nobody can look up, so
  # refuse rather than pick -- coder-admin-secrets.sh refuses the same way.
  if [[ "${count}" -gt 1 ]]; then
    echo "Several secrets match '${PASSWORD_SECRET}-*':" >&2
    echo "${matches}" | awk '{ print "  " $0 }' >&2
    echo "Remove the stale one before creating the owner." >&2
    return 1
  fi

  id="${matches}"

  if ! gcloud secrets versions access latest --secret "${id}" --project "${project}" 2>/dev/null; then
    echo "${id} has no version yet. Run 'task coder:admin:secrets' to generate one." >&2
    return 1
  fi
}

# 404 means the deployment is up and still unclaimed, which is the only state
# worth proceeding from. 200 means someone already owns it. Anything else is a
# reachability problem, and creating a user is not the way to find that out.
first_user_exists() {
  local url="$1" status

  status="$(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' \
    "${url}/api/v2/users/first" 2>/dev/null || echo "000")"

  case "${status}" in
    404) return 1 ;;
    200) return 0 ;;
    000)
      echo "No response from ${url}." >&2
      echo "Run 'task gateway:check' to test DNS, TLS and the Cloud Armor allowlist." >&2
      exit 1
      ;;
    *)
      echo "Unexpected HTTP ${status} from ${url}/api/v2/users/first." >&2
      echo "The load balancer or coderd itself may be unhealthy; try 'task coder:logs'." >&2
      exit 1
      ;;
  esac
}

main() {
  local project="${1:-}" url="${2:-}" email="${3:-}" username="${4:-}"

  if [[ -z "${project}" || -z "${url}" || -z "${email}" || -z "${username}" ]]; then
    echo "Usage: $(basename "$0") <project> <coder-url> <email> <username>" >&2
    echo "Set coder_admin_email and coder_admin_username in environments/dev.tfvars." >&2
    exit 2
  fi

  if [[ "${email}" != *@*.* ]]; then
    echo "'${email}' does not look like an email address." >&2
    echo "Check coder_admin_email in environments/dev.tfvars." >&2
    exit 1
  fi

  # Coder rejects anything else, and it does so at the API rather than at the
  # CLI -- failing here keeps the error legible.
  if [[ ! "${username}" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; then
    echo "'${username}' is not a valid Coder username." >&2
    echo "Lowercase alphanumerics and hyphens only, starting and ending alphanumeric." >&2
    exit 1
  fi

  if first_user_exists "${url}"; then
    echo "The owner account already exists at ${url}. Nothing to do."
    echo "Run 'task coder:login' to authenticate, or 'task coder:admin:password' for the password."
    return 0
  fi

  # Resolved into a variable before the login rather than inline in its
  # environment prefix, because bash does not apply set -e to a command
  # substitution in an assignment prefix when the command has a command word.
  # Inline, a failed lookup printed its error, set an empty password and ran
  # `coder login` anyway -- which, given no password, falls back to prompting
  # for one. A bootstrap that cannot read its credential must stop, not ask.
  local password
  if ! password="$(admin_password "${project}")"; then
    echo "Cannot create the owner without the admin password." >&2
    exit 1
  fi

  # Belt and braces over the check above: every one of these reaches the CLI as
  # environment, and the CLI prompts for whichever is empty rather than
  # failing, so an empty value hangs a scripted run instead of ending it.
  local missing=()
  if [[ -z "${password}" ]]; then
    missing+=("password (Secret Manager)")
  fi
  if [[ -z "${email}" ]]; then
    missing+=("email (coder_admin_email in environments/dev.tfvars)")
  fi
  if [[ -z "${username}" ]]; then
    missing+=("username (coder_admin_username in environments/dev.tfvars)")
  fi

  if ((${#missing[@]} > 0)); then
    echo "Cannot create the owner -- missing:" >&2
    printf '  %s\n' "${missing[@]}" >&2
    exit 1
  fi

  echo "Creating owner '${username}' <${email}> at ${url}"

  # Exported for this call alone. CODER_FIRST_USER_TRIAL is set explicitly
  # because the CLI prompts for it when unset, which hangs a scripted run.
  CODER_FIRST_USER_EMAIL="${email}" \
    CODER_FIRST_USER_USERNAME="${username}" \
    CODER_FIRST_USER_PASSWORD="${password}" \
    CODER_FIRST_USER_TRIAL="false" \
    coder login "${url}"

  echo
  echo "Owner created and this CLI is now logged in."
  echo "Password: task coder:admin:password"
  echo "Next: task coder:template:push -- --yes"
}

main "$@"
