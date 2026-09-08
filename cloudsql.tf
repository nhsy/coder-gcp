###
# Cloud SQL is the alternative to the in-cluster PostgreSQL, selected by
# var.database_mode. The module is always in the graph and creates nothing in
# in-cluster mode, so `task infra` targets it unconditionally and the two modes
# differ by one tfvars line rather than by which tasks are run.
#
# The instance is a dependent of module.network -- it peers into the VPC -- so a
# targeted destroy of the network reaches it, and task destroy:lite tears it
# down along with the cluster. Nothing here survives a lite teardown.
###
module "cloudsql" {
  source = "./modules/cloudsql"

  create = var.database_mode == "cloudsql"

  project   = var.project
  region    = var.region
  unique_id = module.prereqs.unique_id

  network_id = module.network.network.id

  database_version    = var.cloudsql_database_version
  edition             = var.cloudsql_edition
  tier                = local.cloudsql_tier
  availability_type   = var.cloudsql_availability_type
  disk_size           = var.cloudsql_disk_size
  backup_start_time   = var.cloudsql_backup_start_time
  pitr_enabled        = var.cloudsql_pitr_enabled
  deletion_protection = var.cloudsql_deletion_protection

  # Shared with the in-cluster mode, so the module takes it rather than
  # generating its own. See database.tf.
  password = random_password.db.result

  psa_address       = var.cloudsql_psa_cidr
  psa_prefix_length = var.cloudsql_psa_prefix_length

  depends_on = [module.network]
}
