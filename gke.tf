module "gke" {
  source = "./modules/gke"

  project                = var.project
  region                 = var.region
  cluster_name           = local.gke_cluster_name
  network                = module.network.network_self_link
  subnetwork             = module.network.subnetworks["gke"].self_link
  pods_range_name        = "coder-pods"
  services_range_name    = "coder-services"
  master_ipv4_cidr_block = var.master_ipv4_cidr_block
  authorized_networks    = local.management_authorized_cidrs
  service_account_emails = module.prereqs.node_service_account_emails
  node_pools             = local.node_pools
  deletion_protection    = var.deletion_protection

  depends_on = [module.network]
}
