module "prereqs" {
  source = "./modules/prereqs"

  project    = var.project
  region     = var.region
  dns_domain = var.dns_domain

  # One node service account per pool; adding a pool to node_pools creates one.
  node_pool_names = keys(var.node_pools)

  # Written into Secret Manager so the owner identity is recoverable without
  # the repository. task coder:init still reads these from the tfvars file.
  coder_admin_email    = var.coder_admin_email
  coder_admin_username = var.coder_admin_username
}
