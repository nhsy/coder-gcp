###
# External provisioners, premium only.
#
# Builds move out of coderd into a coder-provisioner Deployment on its own
# tainted node pool, so terraform's CPU bursts never land beside coderd or the
# database. Community renders none of this and keeps coderd's in-process
# daemons.
###
locals {
  provisioner_enabled = var.create && var.premium

  # The chart's default name. Its PSK template reads this exact secret, and
  # coderd reads the same one, so the two sides cannot disagree.
  provisioner_psk_secret_name = "coder-provisioner-psk"
}

# A pre-shared key rather than a scoped provisioner key: minting a key needs a
# Coder session, which would put a CLI step inside the Terraform apply. The PSK
# is machine-generated and namespace-scoped, like the database password.
resource "random_password" "provisioner_psk" {
  count = local.provisioner_enabled ? 1 : 0

  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "provisioner_psk" {
  count = local.provisioner_enabled ? 1 : 0

  metadata {
    name      = local.provisioner_psk_secret_name
    namespace = kubernetes_namespace_v1.coder[0].metadata[0].name
  }

  data = {
    psk = random_password.provisioner_psk[0].result
  }
}

# The chart creates the Kubernetes service account itself -- it renders the
# workspace RBAC, including workspaceNamespaces, only when it owns the account
# -- so the Workload Identity side is just this binding and the annotation in
# the values.
resource "google_service_account_iam_member" "provisioner_workload_identity" {
  count = local.provisioner_enabled ? 1 : 0

  service_account_id = "projects/${var.project}/serviceAccounts/${var.provisioner_service_account}"
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project}.svc.id.goog[${var.namespace}/${var.provisioner_service_account_name}]"
}

resource "helm_release" "coder_provisioner" {
  count = local.provisioner_enabled ? 1 : 0

  name       = "coder-provisioner"
  repository = var.coder_chart_repository
  chart      = "coder-provisioner"
  version    = var.coder_chart_version
  namespace  = kubernetes_namespace_v1.coder[0].metadata[0].name

  # Waiting would prove nothing: the chart sets no probes, so the pods are Ready
  # whether or not they registered. And they cannot register yet -- the licence
  # is applied by task coder:license after the apply, and a provisioner that
  # dials an unlicensed coderd gets a 403 and stops trying. That task restarts
  # the Deployment and waits for the daemons to connect, which is the check
  # that means something.
  wait    = false
  timeout = 600

  values = [
    templatefile("${path.module}/templates/provisioner_values.tftpl", {
      replicas             = var.provisioner_replicas
      cpu_request          = var.provisioner_resources.cpu_request
      cpu_limit            = var.provisioner_resources.cpu_limit
      memory               = var.provisioner_resources.memory
      service_account_name = var.provisioner_service_account_name
      gcp_service_account  = var.provisioner_service_account
      workspace_namespace  = kubernetes_namespace_v1.workspaces[0].metadata[0].name
      psk_secret_name      = kubernetes_secret_v1.provisioner_psk[0].metadata[0].name

      # The in-cluster Service, not the public URL: provisioner traffic stays off
      # every load balancer, as pod workspace agents' does.
      coder_internal_url = "http://coder.${var.namespace}.svc.cluster.local"
    })
  ]

  depends_on = [
    helm_release.coder,
    google_service_account_iam_member.provisioner_workload_identity,
  ]
}
