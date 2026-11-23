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
# is a bootstrap API enabled by task setup, so unlike the data sources in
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
  # public GKE endpoint arrives from these addresses.
  nat_cidrs = [for ip in module.network.nat_ip_addresses : "${ip}/32"]

  # Consumed by module.gke -> master_authorized_networks_config. The NAT
  # addresses stay here: this change did not prove nothing in the VPC uses the
  # public control-plane endpoint.
  management_authorized_cidrs = concat([local.management_ip], local.nat_cidrs, var.gke_authorized_networks)

  # Consumed by module.k8s -> google_compute_security_policy. No NAT addresses:
  # nothing in the VPC reaches the public Coder URL any more. Inside the VPC the
  # name resolves, through the private zone, to the internal Gateway, which has
  # no Cloud Armor; pod agents dial the in-cluster Service; premium
  # provisioners already did. Re-adding them is only right if a new in-VPC
  # caller is deliberately sent to the public address.
  coder_allowed_cidrs = concat([local.management_ip], var.coder_client_cidrs)

  # Extra coderd replicas only buy availability if they can coordinate -- shared
  # agent connections, one leader for background work -- and that coordination
  # is a Premium feature. Without a licence they are cost and a scheduling
  # constraint without the availability they imply, so community runs one.
  # Three is Coder's validated-architecture floor once licensed, held from the
  # smallest tier through 2,000 users.
  #
  # The pairing itself lives in var.coder_replicas_by_edition, so a new edition
  # is a map entry rather than another branch here. var.coder_replicas
  # overrides the lookup for the cases the edition cannot anticipate: a
  # licensed deployment sized past 2,000 users, or a lab that wants a second
  # replica to watch a rolling update.
  coder_replicas = coalesce(var.coder_replicas, var.coder_replicas_by_edition[var.coder_edition])

  # The database follows the edition for the same reason the replica count
  # does, one layer down. Every concurrent build is a terraform process that
  # hammers the database, and premium adds three coderd replicas -- each its own
  # set of connections and background work -- to the three external provisioners
  # that run its builds, against the one replica and three in-process daemons a
  # community instance serves. A
  # shared-core tier is burstable rather than guaranteed, which is the right
  # trade for the second case and the wrong one for the first -- and it is the
  # database that shows it, since coderd was already throttled in 48.6% of
  # scheduling periods and PostgreSQL in 14% at this size.
  #
  # The dedicated core also buys back what shared-core forfeits: an SLA, and
  # the option of a REGIONAL standby, which shared-core instances cannot take.
  #
  # The pairing itself lives in var.cloudsql_tier_by_edition, so a new edition
  # is a map entry rather than another branch here. var.cloudsql_tier overrides
  # the lookup.
  cloudsql_tier = coalesce(var.cloudsql_tier, var.cloudsql_tier_by_edition[var.coder_edition])

  # The API returns zones in name order, so [0] is stable for a given region --
  # the same zone on every plan, which is what a pinned pool needs.
  default_zone = data.google_compute_zones.available.names[0]

  # Premium runs builds on external provisioner pods rather than inside coderd,
  # so it adds their dedicated pool and takes coderd's in-process count to zero.
  # Community renders neither, and keeps the three in-process daemons it has
  # always had.
  premium                        = var.coder_edition == "premium"
  provisioner_daemons_in_process = local.premium ? 0 : 3

  # single_zone pins a pool to one zone instead of spreading it across the
  # region. min_count and max_count are per zone, so an autoscaling pool that
  # spans three of them has three times the floor its numbers suggest.
  node_pools = {
    for name, pool in merge(var.node_pools, local.premium ? var.provisioner_node_pool : {}) :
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
