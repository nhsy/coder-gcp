###
# Coder control plane.
#
# Scheduled onto the control pool, which is static: autoscaler scale-down would
# drop the long-lived websockets coderd holds open to every client and agent.
# Provisioners run in-process in community; premium moves them to the
# coder-provisioner release in provisioner.tf.
###
resource "helm_release" "coder" {
  count = var.create ? 1 : 0

  name       = "coder"
  repository = var.coder_chart_repository
  chart      = "coder"
  version    = var.coder_chart_version
  namespace  = kubernetes_namespace_v1.coder[0].metadata[0].name

  timeout = 900
  atomic  = false

  values = [
    templatefile("${path.module}/templates/coder_values.tftpl", {
      replicas              = var.coder_replicas
      cpu_request           = var.coder_resources.cpu_request
      cpu_limit             = var.coder_resources.cpu_limit
      memory                = var.coder_resources.memory
      service_account_name  = kubernetes_service_account_v1.coder[0].metadata[0].name
      access_url            = var.coder_url
      wildcard_access_url   = var.coder_wildcard_fqdn
      proxy_trusted_origins = join(",", concat(["130.211.0.0/22", "35.191.0.0/16"], var.proxy_subnet_cidrs))
      db_secret_name        = kubernetes_secret_v1.coder_db_url[0].metadata[0].name
      workspace_namespace   = kubernetes_namespace_v1.workspaces[0].metadata[0].name

      # Zero in premium, where the PSK lets the external provisioners register.
      provisioner_daemons         = var.coder_provisioner_daemons
      premium                     = local.provisioner_enabled
      provisioner_psk_secret_name = local.provisioner_psk_secret_name

      # The template renders the Auth Proxy sidecar only in cloudsql mode; the
      # other two are empty strings in in-cluster mode and never interpolated.
      database_mode                     = var.database_mode
      cloudsql_proxy_image              = var.cloudsql_proxy_image
      cloudsql_proxy_cpu_request        = var.cloudsql_proxy_resources.cpu_request
      cloudsql_proxy_cpu_limit          = var.cloudsql_proxy_resources.cpu_limit
      cloudsql_proxy_memory             = var.cloudsql_proxy_resources.memory
      cloudsql_instance_connection_name = var.cloudsql_instance_connection_name
    })
  ]

  depends_on = [
    helm_release.postgres,
    helm_release.coder_prereqs,
    kubernetes_service_account_v1.coder,
    kubernetes_secret_v1.provisioner_psk,
  ]
}
