module "network" {
  source = "./modules/network"

  project                = var.project
  region                 = var.region
  network_name           = local.network_name
  unique_id              = module.prereqs.unique_id
  nat_ip_count           = var.nat_ip_count
  master_ipv4_cidr_block = var.master_ipv4_cidr_block
  router_name            = "cr-nat-router-${module.prereqs.unique_id}"
  router_nat_name        = "rn-nat-gateway-${module.prereqs.unique_id}"

  subnets = {
    gke = {
      subnet_name               = local.gke_subnet_name
      subnet_cidr               = var.gke_subnet_cidr
      subnet_region             = var.region
      subnet_private_access     = "true"
      subnet_flow_logs          = "true"
      subnet_flow_logs_interval = "INTERVAL_10_MIN"
      subnet_flow_logs_sampling = 0.5
      subnet_flow_logs_metadata = "INCLUDE_ALL_METADATA"
      secondary_ranges = {
        "coder-pods"     = var.gke_pods_cidr
        "coder-services" = var.gke_services_cidr
      }
    }
    # GCE workspaces from the gce template. Separate from the GKE
    # subnet so VM addresses do not eat into the node range and so workspace
    # traffic can be firewalled on its own.
    #
    # Private Google Access is load-bearing, not inherited style. These VMs have
    # no external IP, so without it every *.googleapis.com call would leave
    # through Cloud NAT and return over the public internet, burning NAT port
    # allocations that the GKE nodes and every workspace pod also draw on. It
    # does not cover the Coder agent's own registration either way: inside the
    # VPC the Coder URL resolves, through the private zone in modules/k8s, to
    # the regional internal load balancer, so agents never touch NAT at all.
    workspace = {
      subnet_name               = local.workspace_subnet_name
      subnet_cidr               = var.workspace_subnet_cidr
      subnet_region             = var.region
      subnet_private_access     = "true"
      subnet_flow_logs          = "true"
      subnet_flow_logs_interval = "INTERVAL_10_MIN"
      subnet_flow_logs_sampling = 0.5
      subnet_flow_logs_metadata = "INCLUDE_ALL_METADATA"
    }

    # Envoy proxies of the regional internal Application Load Balancer behind
    # the internal Gateway. REGIONAL_MANAGED_PROXY, not GLOBAL_MANAGED_PROXY:
    # the global external load balancer is GFE-based and uses no proxy-only
    # subnet, and GLOBAL_MANAGED_PROXY serves only cross-region internal ones.
    # coderd sees every internal request arrive from this range, which is why it
    # is trusted for X-Forwarded-For and allowed by the coderd NetworkPolicy.
    proxy = {
      subnet_name   = local.proxy_subnet_name
      subnet_cidr   = var.proxy_subnet_cidr
      subnet_region = var.region
      purpose       = "REGIONAL_MANAGED_PROXY"
      role          = "ACTIVE"
    }
  }

  # The internal Gateway's address is allocated from the node subnet, which is
  # what a SHARED_LOADBALANCER_VIP for gke-l7-rilb requires.
  internal_lb_subnet = "gke"

  depends_on = [module.prereqs]
}
