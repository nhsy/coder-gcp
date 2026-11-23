#!/bin/bash
#
# Verify the CLIs this project depends on are installed.
#
# Required means "task all cannot complete without it", and nothing weaker.
# Everything else is reported and not fatal, with the task that needs it named,
# so a missing tool points at the thing it blocks rather than at a list.
#
# Two absences are easy to get the wrong way round:
#
#   kubectl and helm are NOT required. The kubernetes and helm providers
#   authenticate with a google_client_config token rather than a kubeconfig
#   (providers.tf), so `task all` never shells out to either binary.
#   get-credentials.sh fetches credentials *for* kubectl using gcloud, which is
#   not the same as needing kubectl to be installed.
#
#   dig IS required. delegation-check.sh resolves the zone's NS records with
#   it, and `task infra` runs that check before its apply, so a missing dig
#   stops `task all` in the middle rather than at the preflight.
#
# git and pre-commit are contributor tooling rather than deployment tooling:
# they gate commits, not applies. Both are reported as absent rather than
# failing, so `task all` runs on a machine that only has the deployment tools.
#
set -euo pipefail

readonly REQUIRED_TOOLS=(terraform gcloud dig)

# tool:the task that needs it
readonly OPTIONAL_TOOLS=(
  "kubectl:the final waits of task all (pod:wait, internal:wait), task status, coder:logs, gateway:status, coder:license (premium)"
  "helm:task test:all"
  "git:the commit hooks"
  "pre-commit:the commit hooks"
  "shellcheck:task lint and the shellcheck commit hook"
  "coder:task coder:bootstrap and the coder: tasks"
  "jq:task coder:license (premium)"
  "docker:task image:mirror"
)

# `command -v docker` proves the client binary is installed and nothing more.
# The client and the daemon are separate, and every mirror command talks to the
# daemon -- so a stopped Docker Desktop reports as a present tool and then fails
# at the first `docker buildx` call, several steps into coder:bootstrap.
#
# Warned rather than failed, like every other optional tool: nothing in
# `task all` needs Docker, and the daemon can be started between here and the
# mirror. task coder:bootstrap carries the matching precondition, which is where
# a stopped daemon actually has to stop something.
docker_daemon() {
  if ! command -v docker >/dev/null 2>&1; then
    return 0
  fi

  if docker info >/dev/null 2>&1; then
    printf '  ok      docker daemon\n'
  else
    printf '  WARN    docker is installed but its daemon is not running\n'
    printf '          start it before task image:mirror or coder:bootstrap\n'
  fi
}

main() {
  local missing=0 tool entry reason

  for tool in "${REQUIRED_TOOLS[@]}"; do
    if command -v "${tool}" >/dev/null 2>&1; then
      printf '  ok      %s\n' "${tool}"
    else
      printf '  MISSING %s\n' "${tool}"
      missing=1
    fi
  done

  for entry in "${OPTIONAL_TOOLS[@]}"; do
    tool="${entry%%:*}"
    reason="${entry#*:}"

    if command -v "${tool}" >/dev/null 2>&1; then
      printf '  ok      %s\n' "${tool}"
    else
      printf '  absent  %s (optional -- needed for %s)\n' "${tool}" "${reason}"
    fi
  done

  docker_daemon

  if [[ "${missing}" -ne 0 ]]; then
    echo "Install the missing tools and re-run. task all needs all of them." >&2
    exit 1
  fi
}

main "$@"
