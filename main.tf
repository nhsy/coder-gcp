###
# Discover the operator's public IP so it can be allowlisted on both the GKE
# control plane and the Cloud Armor policy fronting the load balancer.
###
data "http" "management_ip" {
  count = var.management_ip_override == null ? 1 : 0

  url = "https://ipinfo.io/ip"

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Status code invalid"
    }
  }
}

data "google_client_config" "current" {}

# Zones the region actually offers, rather than a hardcoded europe-west1-b that
# silently becomes wrong the moment var.region changes. compute.googleapis.com
# is a bootstrap API enabled by task init, so unlike the data sources in
# modules/prereqs this one needs no depends_on to defer the read.
data "google_compute_zones" "available" {
  project = var.project
  region  = var.region
}

locals {
  management_ip = coalesce(
    var.management_ip_override,
    "${chomp(try(data.http.management_ip[0].response_body, ""))}/32",
  )

  # Cluster egress leaves via Cloud NAT. Anything in-cluster that reaches the
  # public Coder URL or the public GKE endpoint arrives from these addresses.
  nat_cidrs = [for ip in module.network.nat_ip_addresses : "${ip}/32"]

  base_admin_cidrs = concat([local.management_ip], local.nat_cidrs)

  # Consumed by module.gke -> master_authorized_networks_config
  management_authorized_cidrs = concat(local.base_admin_cidrs, var.authorized_networks)

  # Consumed by module.k8s -> google_compute_security_policy
  coder_allowed_cidrs = concat(local.base_admin_cidrs, var.coder_client_cidrs)

  # Extra coderd replicas only buy availability if they can coordinate -- shared
  # agent connections, one leader for background work -- and that coordination
  # is a Premium feature. On the AGPL build they are cost and a scheduling
  # constraint without the availability they imply, so community runs one.
  # Three is Coder's validated-architecture floor once licensed, held from the
  # smallest tier through 2,000 users.
  #
  # var.coder_replicas overrides the pair for the cases the edition cannot
  # anticipate: a licensed deployment sized past 2,000 users, or a lab that
  # wants a second replica to watch a rolling update.
  coder_replicas = coalesce(var.coder_replicas, var.coder_edition == "premium" ? 3 : 1)

  # The API returns zones in name order, so [0] is stable for a given region --
  # the same zone on every plan, which is what a pinned pool needs.
  default_zone = data.google_compute_zones.available.names[0]

  # single_zone pins a pool to one zone instead of spreading it across the
  # region. min_count and max_count are per zone, so an autoscaling pool that
  # spans three of them has three times the floor its numbers suggest.
  node_pools = {
    for name, pool in var.node_pools :
    name => pool.single_zone ? merge(pool, { node_locations = [local.default_zone] }) : pool
  }

  coder_fqdn          = trimsuffix(var.dns_domain, ".")
  coder_wildcard_fqdn = "*.${local.coder_fqdn}"
  coder_url           = "https://${local.coder_fqdn}"

  network_name          = "vpc-${module.prereqs.unique_id}"
  gke_subnet_name       = "gke-snet-${module.prereqs.unique_id}"
  workspace_subnet_name = "workspace-snet-${module.prereqs.unique_id}"
  proxy_subnet_name     = "proxy-snet-${module.prereqs.unique_id}"
  gke_cluster_name      = "${var.gke_cluster_name}-${module.prereqs.unique_id}"

  # Provider configuration must stay evaluable before the cluster exists.
  kube_host           = try("https://${module.gke.endpoint}", "https://localhost")
  kube_ca_certificate = try(base64decode(module.gke.ca_certificate), "")
}
