###
# Regional GKE Standard cluster.
#
# Standard rather than Autopilot because the control plane and workspace pools
# need different machine types, taints and autoscaling behaviour: the control
# pool must be static, since autoscaler scale-down drops the long-lived
# websockets coderd holds open to every client and agent.
###
resource "google_container_cluster" "default" {
  name     = var.cluster_name
  project  = var.project
  location = var.region

  remove_default_node_pool = true
  initial_node_count       = 1

  networking_mode = "VPC_NATIVE"
  network         = var.network
  subnetwork      = var.subnetwork

  # eBPF dataplane: network policy enforcement and flow logs without kube-proxy.
  datapath_provider = "ADVANCED_DATAPATH"

  release_channel {
    channel = var.release_channel
  }

  ip_allocation_policy {
    cluster_secondary_range_name  = var.pods_range_name
    services_secondary_range_name = var.services_range_name
  }

  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
    master_ipv4_cidr_block  = var.master_ipv4_cidr_block
  }

  master_authorized_networks_config {
    dynamic "cidr_blocks" {
      for_each = toset(var.authorized_networks)

      content {
        cidr_block = cidr_blocks.value
      }
    }
  }

  workload_identity_config {
    workload_pool = "${var.project}.svc.id.goog"
  }

  # Gateway API fronts coderd; the classic Ingress controller is not used.
  gateway_api_config {
    channel = "CHANNEL_STANDARD"
  }

  cluster_autoscaling {
    # Node pools are declared explicitly; this only sets the profile used when
    # scaling the workspace pool back down to zero.
    autoscaling_profile = "OPTIMIZE_UTILIZATION"
  }

  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS"]

    managed_prometheus {
      enabled = true
    }
  }

  logging_config {
    enable_components = ["SYSTEM_COMPONENTS", "WORKLOADS"]
  }

  deletion_protection = var.deletion_protection

  timeouts {
    delete = "30m"
  }

  lifecycle {
    ignore_changes = [initial_node_count]
  }
}

###
# Node pools are data, not code: one resource driven by a map, so changing a
# machine type or adding a pool is a tfvars edit.
#
# node_count is per zone on a regional cluster. Omitting node_locations
# spreads a pool across all three; setting it collapses the pool to one zone.
###
resource "google_container_node_pool" "default" {
  for_each = var.node_pools

  name     = each.key
  project  = var.project
  location = var.region
  cluster  = google_container_cluster.default.name

  node_count        = each.value.node_count
  node_locations    = each.value.node_locations
  max_pods_per_node = each.value.max_pods

  # min_node_count is a floor the autoscaler will not scale below, not a size
  # it provisions up to: an autoscaled pool is created empty and grows only on
  # a pending pod. So min_count = 1 did not give the workspaces pool a warm
  # node on a fresh cluster -- it sat at zero until the first workspace, which
  # then paid the node boot the setting exists to avoid, and only afterwards
  # did the floor start holding. Creating the pool at its minimum is what makes
  # the warm node real from the first build.
  #
  # Null for a fixed-size pool, where node_count already says how many.
  initial_node_count = each.value.min_count

  dynamic "autoscaling" {
    for_each = each.value.min_count != null ? [1] : []

    content {
      min_node_count  = each.value.min_count
      max_node_count  = each.value.max_count
      location_policy = "ANY"
    }
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  upgrade_settings {
    max_surge       = 1
    max_unavailable = 0
  }

  node_config {
    machine_type    = each.value.machine_type
    disk_size_gb    = each.value.disk_size_gb
    disk_type       = each.value.disk_type
    spot            = each.value.spot
    service_account = var.service_account_emails[each.key]
    oauth_scopes    = var.node_oauth_scopes
    labels          = each.value.labels

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    # GKE Sandbox. Immutable, so toggling it replaces the pool. gVisor needs
    # the COS containerd image, which is already the default and is left
    # unset; GKE rejects the combination itself if that ever changes.
    dynamic "sandbox_config" {
      for_each = each.value.sandbox != null ? [each.value.sandbox] : []

      content {
        type = upper(sandbox_config.value)
      }
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }

    dynamic "taint" {
      for_each = each.value.taints

      content {
        key    = taint.value.key
        value  = taint.value.value
        effect = taint.value.effect
      }
    }
  }

  timeouts {
    create = "30m"
    update = "30m"
    delete = "30m"
  }

  # initial_node_count is ForceNew and read only at creation -- the autoscaler
  # owns the count from then on. Ignoring it is what keeps adding the attribute
  # from replacing every existing autoscaled pool to set a value that changes
  # nothing about a pool already running.
  lifecycle {
    ignore_changes = [node_config[0].labels, initial_node_count]
  }
}
