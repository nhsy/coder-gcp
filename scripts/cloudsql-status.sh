#!/bin/bash
#
# Report the Cloud SQL instance and the Auth Proxy sidecar in front of it.
#
# Two halves, because a database failure in cloudsql mode lands in one or the
# other and the symptom is the same either way -- coderd not serving. The
# instance half is gcloud and proves the managed side exists, is RUNNABLE and
# has a private address and no public one. The sidecar half is kubectl and
# proves the connection coderd actually uses: the proxy shares the coderd pod,
# so its log is the only place a failed IAM check or a wrong connection name
# ever appears.
#
# The mode is passed in rather than inferred from what is found. An earlier
# version reported "no instance" as "the deployment is in in-cluster mode",
# which is a claim about configuration this script cannot see -- and in cloudsql
# mode it named a design choice for exactly the fault it exists to surface: an
# instance that failed to create, was deleted, or has not been applied yet. The
# Taskfile reads database_mode out of the tfvars the way it reads project and
# domain, so this works after a targeted phased apply that has written no
# terraform output.
#
# Instances are matched by name prefix rather than by name: the instance is
# coder-<unique_id> and the suffix is only reachable through `terraform
# output`, which a targeted phased apply leaves unwritten. More than one match
# is reported rather than silently resolved -- the prefix is this deployment's
# convention, not a guarantee that nothing else in the project shares it.
#
# Usage: cloudsql-status.sh <project> [namespace] [database-mode]
#
set -euo pipefail

project="${1:-}"
namespace="${2:-coder}"

# Empty when database_mode is absent from the tfvars, which is how an in-cluster
# deployment is written -- the default here matches var.database_mode's own.
mode="${3:-}"
mode="${mode:-in-cluster}"

if [[ -z "${project}" ]]; then
  echo "Usage: cloudsql-status.sh <project> [namespace] [database-mode]" >&2
  exit 1
fi

if [[ "${mode}" != "in-cluster" && "${mode}" != "cloudsql" ]]; then
  echo "Unknown database mode '${mode}': expected in-cluster or cloudsql." >&2
  exit 1
fi

# Match first and take the head afterwards. --limit truncates the fetch before
# the filter is applied, so combining the two returns nothing whenever the
# wanted instance is not already in the first N -- silently, and
# indistinguishably from a genuine miss.
matches="$(gcloud sql instances list \
  --project "${project}" \
  --filter='name:coder-*' \
  --format='value(name)')"

instance="$(printf '%s\n' "${matches}" | head -1)"

if [[ -z "${instance}" ]]; then
  echo "No Cloud SQL instance in ${project}."

  if [[ "${mode}" == "cloudsql" ]]; then
    echo "database_mode is cloudsql, so one is expected: it has not been applied" >&2
    echo "yet, failed to create, or was deleted. Build it with task cloudsql." >&2
    exit 1
  fi

  echo "database_mode is in-cluster; PostgreSQL is the Helm release in ns ${namespace}."
  exit 0
fi

if [[ "$(printf '%s\n' "${matches}" | wc -l | tr -d ' ')" -gt 1 ]]; then
  echo "More than one coder-* instance in ${project}; reporting ${instance}:"
  printf '%s\n' "${matches}" | sed 's/^/  /'
  echo
fi

gcloud sql instances describe "${instance}" \
  --project "${project}" \
  --format='yaml(name,state,databaseVersion,settings.tier,settings.availabilityType,settings.ipConfiguration.ipv4Enabled,ipAddresses)'

# An instance in in-cluster mode is a leftover rather than the database in use:
# coderd is pointed at the Helm release, and there is no sidecar to read.
if [[ "${mode}" == "in-cluster" ]]; then
  echo
  echo "database_mode is in-cluster, so coderd is not using this instance."
  echo "PostgreSQL is the Helm release in ns ${namespace}. Tear the instance"
  echo "down with task cloudsql, or set database_mode = \"cloudsql\"."
  exit 0
fi

echo
echo "Auth Proxy sidecar:"

# Reported and carried to the exit status rather than exiting here: the instance
# half above has already printed, and a cluster that cannot be reached should
# not suppress the half that says whether the managed side exists. task status
# runs every section for the same reason.
if ! logs="$(kubectl logs -n "${namespace}" "deploy/coder" -c cloud-sql-proxy --tail=20 2>&1)"; then
  echo "  cannot read: ${logs}" >&2
  exit 1
fi

printf '%s\n' "${logs}" | sed 's/^/  /'
