###
# `create` is left at the module default of true. The phased apply relies on
# -target alone: module.k8s is outside the targeted graph for the pre-cluster
# phases, so the kubernetes and helm providers are never configured and nothing
# in the cluster is evaluated. The gate stays in modules/k8s as an escape hatch
# -- wire it to a variable here if a cluster-less apply is ever needed again.
###
module "k8s" {
  source = "./modules/k8s"

  project   = var.project
  unique_id = module.prereqs.unique_id

  coder_fqdn          = local.coder_fqdn
  coder_wildcard_fqdn = local.coder_wildcard_fqdn
  coder_url           = local.coder_url

  dns_zone_name      = module.prereqs.dns_zone_name
  lb_ip_address_name = module.prereqs.lb_ip_address_name

  # Split horizon: in-VPC callers resolve the Coder name to the internal
  # Gateway rather than hairpinning through Cloud NAT to the public one.
  region                      = var.region
  network_self_link           = module.network.network_self_link
  internal_lb_ip_address_name = module.network.internal_lb_ip_address_name
  internal_lb_ip_address      = module.network.internal_lb_ip_address
  proxy_subnet_cidrs          = module.network.proxy_subnet_cidrs

  coder_chart_version    = var.coder_chart_version
  coder_replicas         = local.coder_replicas
  coder_resources        = var.coder_resources
  postgres_resources     = var.postgres_resources
  coderd_service_account = module.prereqs.coderd_service_account_email

  # External provisioners, premium only. In community the release, its PSK and
  # its identity binding are not rendered, and coderd keeps its in-process
  # daemons.
  premium                     = local.premium
  coder_provisioner_daemons   = local.provisioner_daemons_in_process
  provisioner_replicas        = var.provisioner_replicas
  provisioner_resources       = var.provisioner_resources
  provisioner_service_account = module.prereqs.provisioner_service_account_email

  postgres_chart_version = var.postgres_chart_version
  postgres_storage_size  = var.postgres_storage_size

  cloud_armour_enabled         = var.cloud_armour_enabled
  cloud_armour_whitelist_cidrs = local.coder_allowed_cidrs

  database_mode = var.database_mode

  # Both modes, so no try(): the resource is in the root and always exists.
  db_password = random_password.db.result

  # module.cloudsql holds no instances in in-cluster mode, so each of these
  # outputs is null there. A null passed to a module input means "use the
  # declared default", which is the empty string modules/k8s declares, so the
  # null never reaches the string type constraint. The try() is belt to that
  # brace: it also covers the outputs being absent altogether.
  cloudsql_proxy_image              = var.cloudsql_proxy_image
  cloudsql_proxy_resources          = var.cloudsql_proxy_resources
  cloudsql_instance_connection_name = try(module.cloudsql.instance_connection_name, "")
  cloudsql_database_name            = try(module.cloudsql.database_name, "")
  cloudsql_username                 = try(module.cloudsql.username, "")

  depends_on = [module.gke, module.cloudsql]
}
