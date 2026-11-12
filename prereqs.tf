module "prereqs" {
  source = "./modules/prereqs"

  project    = var.project
  region     = var.region
  dns_domain = var.dns_domain

  # One node service account per pool; adding a pool to node_pools creates one.
  # local.node_pools rather than the variable, so premium's provisioner pool
  # gets its identity too.
  node_pool_names = keys(local.node_pools)

  # Premium moves workspace builds -- and the GCP rights they need -- from
  # coderd to the external provisioners' own identity.
  premium = local.premium

  # Written into Secret Manager so the owner identity is recoverable without
  # the repository. task coder:init still reads these from the tfvars file.
  coder_admin_email    = var.coder_admin_email
  coder_admin_username = var.coder_admin_username
}
