###
# Create vpc network
###
resource "google_compute_network" "vpc" {
  name                            = var.network_name
  project                         = var.project
  auto_create_subnetworks         = var.auto_create_subnetworks
  routing_mode                    = var.routing_mode
  description                     = var.description
  delete_default_routes_on_create = var.delete_default_internet_gateway_routes
}

###
# Create subnets. The GKE subnet carries secondary ranges for pods and
# services; Standard mode requires them declared explicitly.
###
resource "google_compute_subnetwork" "subnetwork" {
  for_each = var.subnets

  name                     = each.value.subnet_name
  project                  = var.project
  network                  = google_compute_network.vpc.self_link
  region                   = each.value.subnet_region
  ip_cidr_range            = each.value.subnet_cidr
  private_ip_google_access = each.value.subnet_private_access
  description              = each.value.description
  purpose                  = each.value.purpose
  role                     = each.value.role

  dynamic "secondary_ip_range" {
    for_each = each.value.secondary_ranges

    content {
      range_name    = secondary_ip_range.key
      ip_cidr_range = secondary_ip_range.value
    }
  }

  dynamic "log_config" {
    for_each = tobool(each.value.subnet_flow_logs) ? [{
      aggregation_interval = each.value.subnet_flow_logs_interval
      flow_sampling        = each.value.subnet_flow_logs_sampling
      metadata             = each.value.subnet_flow_logs_metadata
      filter_expr          = each.value.subnet_flow_logs_filter
      metadata_fields      = each.value.subnet_flow_logs_metadata_fields
    }] : []

    content {
      aggregation_interval = log_config.value.aggregation_interval
      flow_sampling        = log_config.value.flow_sampling
      metadata             = log_config.value.metadata
      filter_expr          = log_config.value.filter_expr
      metadata_fields      = log_config.value.metadata == "CUSTOM_METADATA" ? log_config.value.metadata_fields : null
    }
  }
}

###
# Cloud router and NAT gateway.
#
# NAT addresses are reserved statically rather than allocated automatically,
# because they are referenced downstream: the GKE control plane allowlists
# them (main.tf). Cloud Armor no longer does -- in-VPC callers of the Coder URL
# resolve it to the internal load balancer below, so nothing hairpins out
# through NAT and back in. AUTO_ONLY exposes no stable address to reference.
###
resource "google_compute_address" "nat" {
  count = var.nat_ip_count

  name         = "nat-${var.unique_id}-${count.index}"
  project      = var.project
  region       = var.region
  address_type = "EXTERNAL"
}

###
# Internal Gateway address.
#
# Reserved here rather than left to the Gateway controller so the private DNS
# zone in modules/k8s can point at it, and so it survives a Gateway rebuild.
# SHARED_LOADBALANCER_VIP is what a gke-l7-rilb NamedAddress requires for IPv4.
###
resource "google_compute_address" "internal_lb" {
  name         = "coder-ilb-${var.unique_id}"
  project      = var.project
  region       = var.region
  address_type = "INTERNAL"
  purpose      = "SHARED_LOADBALANCER_VIP"
  subnetwork   = google_compute_subnetwork.subnetwork[var.internal_lb_subnet].self_link
}

resource "google_compute_router" "router" {
  name    = var.router_name
  project = var.project
  region  = var.region
  network = google_compute_network.vpc.self_link
}

resource "google_compute_router_nat" "nat" {
  name    = var.router_nat_name
  project = var.project
  region  = var.region
  router  = google_compute_router.router.name

  nat_ip_allocate_option             = "MANUAL_ONLY"
  nat_ips                            = google_compute_address.nat[*].self_link
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

###
# Allow the GKE control plane to reach admission and conversion webhooks on
# the nodes. Private clusters otherwise fail webhook calls.
###
resource "google_compute_firewall" "master_webhooks" {
  name        = "allow-master-webhooks-${var.unique_id}"
  project     = var.project
  network     = google_compute_network.vpc.self_link
  description = "GKE control plane to node webhook ports"
  direction   = "INGRESS"

  source_ranges = [var.master_ipv4_cidr_block]
  target_tags   = ["gke-node"]

  allow {
    protocol = "tcp"
    ports    = ["8443", "9443", "15017"]
  }
}
