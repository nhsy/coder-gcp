###
# Namespaces.
#
# Pod Security Admission is restricted for the control plane and baseline for
# workspaces: developer workspaces legitimately need capabilities the
# restricted profile forbids.
###
resource "kubernetes_namespace_v1" "coder" {
  count = var.create ? 1 : 0

  metadata {
    name = var.namespace

    labels = {
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/audit"   = "restricted"
    }
  }
}

resource "kubernetes_namespace_v1" "workspaces" {
  count = var.create ? 1 : 0

  metadata {
    name = var.workspace_namespace

    labels = {
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/audit"   = "baseline"
    }
  }
}

###
# Workspace storage.
#
# WaitForFirstConsumer so the disk is provisioned in the zone the workspace pod
# actually lands in. A zonal disk pins that workspace to one zone for its
# lifetime, which is accepted -- regional PD costs more with no benefit for
# development data.
###
resource "kubernetes_storage_class_v1" "workspace" {
  count = var.create ? 1 : 0

  metadata {
    name = var.storage_class_name
  }

  storage_provisioner    = "pd.csi.storage.gke.io"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true

  parameters = {
    type = "pd-balanced"
  }
}

###
# Workload Identity for the control plane. No service account keys.
###
resource "kubernetes_service_account_v1" "coder" {
  count = var.create ? 1 : 0

  metadata {
    name      = var.coder_service_account_name
    namespace = kubernetes_namespace_v1.coder[0].metadata[0].name

    annotations = {
      "iam.gke.io/gcp-service-account" = var.coderd_service_account
    }
  }
}

resource "google_service_account_iam_member" "coder_workload_identity" {
  count = var.create ? 1 : 0

  service_account_id = "projects/${var.project}/serviceAccounts/${var.coderd_service_account}"
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project}.svc.id.goog[${var.namespace}/${var.coder_service_account_name}]"
}

###
# Workspace RBAC is created by the Coder chart via
# serviceAccount.workspaceNamespaces, so it tracks whatever verbs the chart
# version actually needs rather than a hand-maintained copy that drifts.
###
