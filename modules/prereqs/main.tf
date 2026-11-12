resource "random_string" "suffix" {
  length  = 5
  lower   = true
  numeric = false
  special = false
  upper   = false
}

###
# Enable the APIs the rest of the stack depends on. Left enabled on destroy so
# tearing down the lab does not disable services other work may rely on.
###
resource "google_project_service" "default" {
  for_each = toset(var.services)

  project = var.project
  service = each.value

  disable_on_destroy = false
}

###
# Docker repository for mirrored control plane and workspace images.
###
resource "google_artifact_registry_repository" "default" {
  project       = var.project
  location      = var.region
  repository_id = "coder-${random_string.suffix.result}"
  description   = "Coder control plane and workspace images"
  format        = "DOCKER"

  # Workspace pods pull IfNotPresent, so a tag that changes content is a tag
  # that means different things on different nodes -- the warm workspace node
  # keeps its cached layers while a newly scaled one pulls the new image. Making
  # tags immutable turns "always mirror to a fresh tag" from a discipline into
  # something the registry enforces: re-pushing an existing tag fails.
  docker_config {
    immutable_tags = true
  }

  depends_on = [google_project_service.default]
}

###
# One node identity per pool, rather than one shared across the cluster.
#
# Control nodes run coderd and the database; workspace nodes run untrusted
# developer code. The roles are identical today -- they are the standard set a
# GKE node needs to function -- so the immediate gain is audit attribution and
# the ability to diverge later without replacing a node pool, which changing a
# pool's service account would otherwise force.
#
# Deliberately not the default Compute Engine service account, which is
# over-privileged.
###
resource "google_service_account" "nodes" {
  for_each = toset(var.node_pool_names)

  project      = var.project
  account_id   = "coder-node-${each.key}-${random_string.suffix.result}"
  display_name = "Coder GKE Node Service Account (${each.key})"
  description  = "Identity for the ${each.key} node pool"

  depends_on = [google_project_service.default]
}

resource "google_project_iam_member" "nodes" {
  for_each = {
    for pair in setproduct(var.node_pool_names, var.node_roles) :
    "${pair[0]}/${pair[1]}" => { pool = pair[0], role = pair[1] }
  }

  project = var.project
  role    = each.value.role
  member  = "serviceAccount:${google_service_account.nodes[each.value.pool].email}"
}

###
# Control plane identity, bound to the coder Kubernetes service account by
# modules/k8s via Workload Identity. No service account keys anywhere.
###
resource "google_service_account" "coderd" {
  project      = var.project
  account_id   = "coderd-${random_string.suffix.result}"
  display_name = "Coder Control Plane Service Account"
  description  = "Workload Identity target for the coderd deployment"

  depends_on = [google_project_service.default]
}

resource "google_project_iam_member" "coderd" {
  for_each = toset(var.coderd_roles)

  project = var.project
  role    = each.value
  member  = "serviceAccount:${google_service_account.coderd.email}"
}

###
# Workspace compute identity.
#
# The gce template provisions GCE instances, and coderd runs the
# provisioner in-process -- so the template's google provider authenticates as
# the coderd pod, through the Workload Identity binding modules/k8s creates.
# Nothing else is needed to give it credentials; it needs permissions.
#
# A custom role rather than roles/compute.instanceAdmin.v1, which is
# project-wide: it would let coderd stop or delete the GKE node VMs the control
# plane itself runs on. This grants what a workspace build needs and no more.
###
resource "google_project_iam_custom_role" "workspace_compute" {
  project = var.project

  # Suffixed like everything else here. Deleted custom roles are soft-deleted
  # for seven days and their id stays reserved, so a fixed id would make a
  # destroy-and-rebuild inside that window fail on a name that appears free.
  role_id     = "coderWorkspaceCompute_${random_string.suffix.result}"
  title       = "Coder Workspace Compute"
  description = "Create and manage GCE workspace instances, and nothing else"

  permissions = [
    "compute.instances.create",
    "compute.instances.delete",
    "compute.instances.get",
    "compute.instances.list",
    "compute.instances.start",
    "compute.instances.stop",
    "compute.instances.update",
    "compute.instances.setMetadata",
    "compute.instances.setTags",
    "compute.instances.setLabels",
    "compute.instances.setServiceAccount",
    "compute.instances.getSerialPortOutput",
    "compute.disks.create",
    "compute.disks.delete",
    "compute.disks.get",
    "compute.disks.list",
    "compute.disks.use",
    "compute.subnetworks.get",
    "compute.subnetworks.use",
    "compute.zones.get",
    "compute.zones.list",
    "compute.machineTypes.get",
    "compute.machineTypes.list",
    "compute.images.get",
    "compute.images.useReadOnly",
    "compute.zoneOperations.get",
    "compute.globalOperations.get",
  ]

  depends_on = [google_project_service.default]
}

# Community only. In premium the provisioner -- and so the template's google
# provider -- runs in its own pod under its own identity, below, and coderd no
# longer needs to create instances at all.
resource "google_project_iam_member" "coderd_workspace_compute" {
  count = var.premium ? 0 : 1

  project = var.project
  role    = google_project_iam_custom_role.workspace_compute.id
  member  = "serviceAccount:${google_service_account.coderd.email}"
}

moved {
  from = google_project_iam_member.coderd_workspace_compute
  to   = google_project_iam_member.coderd_workspace_compute[0]
}

###
# External provisioner identity, premium only.
#
# Bound by modules/k8s via Workload Identity to the coder-provisioner Kubernetes
# service account the provisioner chart creates. It takes over exactly what
# coderd holds in community -- the workspace compute role and actAs on the
# workspace VM account -- so the gce templates build unchanged, and coderd keeps
# neither: least privilege, since only the provisioner creates instances.
###
resource "google_service_account" "provisioner" {
  count = var.premium ? 1 : 0

  project      = var.project
  account_id   = "provisioner-${random_string.suffix.result}"
  display_name = "Coder External Provisioner Service Account"
  description  = "Workload Identity target for the coder-provisioner deployment"

  depends_on = [google_project_service.default]
}

resource "google_project_iam_member" "provisioner_workspace_compute" {
  count = var.premium ? 1 : 0

  project = var.project
  role    = google_project_iam_custom_role.workspace_compute.id
  member  = "serviceAccount:${google_service_account.provisioner[0].email}"
}

# Identity attached to workspace VMs. It holds no project roles at all, and is
# not meant to: its purpose is to exist, so that the metadata server will mint
# an instance identity token.
#
# That token is what lets the Coder agent authenticate with
# auth = "google-instance-identity" instead of a token embedded in instance
# metadata, where anyone with compute.instances.get could read it. Coderd
# verifies the JWT against Google's public certificates.
#
# An access token minted for this account grants nothing, because nothing is
# granted to it. Adding roles/logging.logWriter here would let workspaces ship
# logs, and is the obvious first extension.
resource "google_service_account" "workspace_vm" {
  project      = var.project
  account_id   = "workspace-vm-${random_string.suffix.result}"
  display_name = "Coder Workspace VM Service Account"
  description  = "Attached to GCE workspaces so the agent can use instance identity. Deliberately holds no roles"

  depends_on = [google_project_service.default]
}

# Attaching a service account to an instance is itself a privileged act:
# without actAs on the target account, the instance create fails even with the
# compute permissions above.
#
# Held by whichever identity runs the provisioner: coderd in community, the
# external provisioner in premium.
resource "google_service_account_iam_member" "coderd_act_as_workspace_vm" {
  count = var.premium ? 0 : 1

  service_account_id = google_service_account.workspace_vm.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.coderd.email}"
}

moved {
  from = google_service_account_iam_member.coderd_act_as_workspace_vm
  to   = google_service_account_iam_member.coderd_act_as_workspace_vm[0]
}

resource "google_service_account_iam_member" "provisioner_act_as_workspace_vm" {
  count = var.premium ? 1 : 0

  service_account_id = google_service_account.workspace_vm.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.provisioner[0].email}"
}

###
# Secret shells. Most versions are populated out of band -- by
# scripts/coder-admin-secrets.sh, or by hand for the OIDC entry. Three
# exceptions are Terraform's: the owner email and username below, the licence
# (write-only, premium only), and coder-db-password, written from the shared
# credential in the root database.tf.
###
resource "google_secret_manager_secret" "default" {
  for_each = toset(var.secret_ids)

  project   = var.project
  secret_id = "${each.value}-${random_string.suffix.result}"

  replication {
    auto {}
  }

  depends_on = [google_project_service.default]
}

# The owner's email and username are configuration rather than credentials, so
# Terraform owns their versions outright -- edit the tfvars, re-apply, and the
# secret follows. The password is deliberately absent: it is generated by
# scripts/coder-admin-secrets.sh precisely so that no value anyone chose ends up
# in a file or in state, and a version resource here would undo that.
resource "google_secret_manager_secret_version" "coder_admin_email" {
  secret      = google_secret_manager_secret.default["coder-admin-email"].id
  secret_data = var.coder_admin_email
}

resource "google_secret_manager_secret_version" "coder_admin_username" {
  secret      = google_secret_manager_secret.default["coder-admin-username"].id
  secret_data = var.coder_admin_username
}

# The licence, premium only. Written write-only from an ephemeral variable, so
# the JWT reaches Secret Manager without being recorded in state or a plan file
# -- unlike coder-db-password, whose value is machine-generated and already in
# state by construction. Gated on the edition rather than on the licence itself,
# because an ephemeral value cannot decide count; the root's validation already
# guarantees premium has one.
resource "google_secret_manager_secret_version" "coder_license" {
  count = var.premium ? 1 : 0

  secret                 = google_secret_manager_secret.default["coder-license"].id
  secret_data_wo         = var.coder_license
  secret_data_wo_version = var.coder_license_version
}
