variable "project" {
  description = "Project ID to deploy into"
  type        = string
}

variable "region" {
  description = "The region to deploy to"
  type        = string
  default     = "europe-west1"
}

variable "dns_domain" {
  description = "Public DNS zone created by this stack, and the FQDN Coder is served on. Workspace apps are served from the wildcard beneath it"
  type        = string
}

# Read two ways, deliberately. task coder:init pulls them out of the tfvars
# file with awk, the same way PROJECT and DOMAIN are read, so the bootstrap
# works after a targeted apply when outputs do not exist yet. modules/prereqs
# also writes them into Secret Manager, which is what makes the owner identity
# recoverable without the repository.
variable "coder_admin_email" {
  description = "Email address of the initial Coder owner account, created by task coder:init"
  type        = string
  default     = ""
}

variable "coder_admin_username" {
  description = "Username of the initial Coder owner account. Lowercase alphanumerics and hyphens only"
  type        = string
  default     = "admin"
}

variable "gke_cluster_name" {
  description = "Base name of the GKE cluster; a unique suffix is appended"
  type        = string
  default     = "coder"
}

variable "subnet_cidr" {
  description = "Primary CIDR range for the GKE node subnet"
  type        = string
  default     = "10.64.0.0/22"
}

variable "pods_cidr" {
  description = "Secondary CIDR range for GKE pods. Sized for workspace density"
  type        = string
  default     = "10.80.0.0/17"
}

variable "workspace_subnet_cidr" {
  description = "Primary CIDR range for the GCE workspace subnet. Sized for VM workspaces, which take one address each"
  type        = string
  default     = "10.68.0.0/22"
}

variable "services_cidr" {
  description = "Secondary CIDR range for GKE services"
  type        = string
  default     = "10.65.0.0/22"
}

variable "proxy_subnet_cidr" {
  description = "CIDR range for the proxy-only subnet used by the external Application Load Balancer"
  type        = string
  default     = "10.66.0.0/23"
}

variable "master_ipv4_cidr_block" {
  description = "CIDR range for the private GKE control plane endpoint"
  type        = string
  default     = "172.16.0.32/28"
}

variable "nat_ip_count" {
  description = "Number of static external IPs reserved for Cloud NAT. Raise if NAT port exhaustion appears in logs"
  type        = number
  default     = 2
}

variable "authorized_networks" {
  description = "Additional CIDRs permitted to reach the GKE control plane, on top of the operator IP and the Cloud NAT addresses"
  type        = list(string)
  default     = []
}

variable "coder_client_cidrs" {
  description = "Additional CIDRs permitted through Cloud Armor to reach Coder, on top of the operator IP and the Cloud NAT addresses"
  type        = list(string)
  default     = []
}

variable "management_ip_override" {
  description = "Pin the operator CIDR instead of looking it up over HTTP. Avoids plan churn when moving between networks"
  type        = string
  default     = null
}

variable "node_pools" {
  description = "GKE node pools. node_count is per zone; set node_count for a static pool or min_count/max_count for an autoscaling one, never both"
  type = map(object({
    machine_type   = string
    node_count     = optional(number)
    min_count      = optional(number)
    max_count      = optional(number)
    disk_size_gb   = optional(number, 50)
    disk_type      = optional(string, "pd-balanced")
    node_locations = optional(list(string))

    # Pin the pool to one zone, chosen from data.google_compute_zones rather
    # than named here. Set node_locations directly to choose the zone yourself.
    single_zone = optional(bool, false)
    max_pods    = optional(number, 32)
    spot        = optional(bool, false)
    labels      = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
  }))
}

variable "coder_chart_version" {
  description = "Version of the Coder Helm chart"
  type        = string
  default     = "2.37.0"
}

variable "coder_edition" {
  description = "Coder edition this deployment is licensed for. Drives the coderd replica count, because running more than one replica usefully depends on licensed coordination"
  type        = string
  default     = "community"

  validation {
    condition     = contains(["community", "premium"], var.coder_edition)
    error_message = "coder_edition must be \"community\" or \"premium\"."
  }
}

variable "coder_replicas" {
  description = "Override for the coderd replica count. Leave null to derive it from coder_edition, which is the intended path"
  type        = number
  default     = null
}

variable "coder_resources" {
  description = "CPU and memory for coderd. CPU requests a floor and may burst to its limit; memory is a single value because request must equal limit for it. Sized for the lab machine type, not the reference architecture"
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })
  default = {
    # CPU is requested and limited separately because coderd's load is bursty,
    # not sustained. CODER_PROVISIONER_DAEMONS forks a terraform process per
    # concurrent build *into coderd's own cgroup*, so a single figure has to be
    # either a reservation that sits idle between builds or a ceiling that
    # throttles during them. At 500m for both, coderd was throttled in 48.6% of
    # scheduling periods -- which is what made template pushes and workspace
    # builds slow.
    cpu_request = "500m"
    cpu_limit   = "2000m"

    # One value, deliberately: memory is incompressible, so a pod over its
    # request can be OOM-killed while inside its own limit. Equal request and
    # limit is the only safe shape, and making that impossible to get wrong is
    # worth more than the flexibility. 4Gi, not 2Gi: peak was 1.37Gi under light
    # load with one workspace -- 68% of the old limit -- and three concurrent
    # provisioner terraform processes are what close that gap. The control nodes
    # have the headroom, and an OOM here takes the control plane down rather
    # than merely slowing it.
    memory = "4Gi"
  }
}

variable "postgres_resources" {
  description = "CPU and memory for the in-cluster PostgreSQL. Same shape as coder_resources: CPU requests a floor and may burst to its limit, memory is a single value because request must equal limit for it"
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })
  default = {
    # Same reasoning as coderd, one layer down. PostgreSQL idles at roughly 40m
    # and then absorbs a burst of queries whenever coderd runs a build, so a
    # single figure throttled it in 14% of scheduling periods -- latency handed
    # straight back to the thing that was already the slowest part. Raising only
    # the limit costs no reservation, so the scheduler still packs by 250m.
    cpu_request = "250m"
    cpu_limit   = "1000m"

    # One value for the same reason as coderd: memory is incompressible, so a
    # pod over its request can be OOM-killed while inside its own limit, and the
    # type should make that unrepresentable. 1Gi is generous -- peak is under
    # 100Mi -- but the headroom is free on an e2-standard-4 and this is the one
    # stateful component in the deployment.
    memory = "1Gi"
  }
}

variable "postgres_chart_version" {
  description = "Version of the Bitnami PostgreSQL Helm chart. 15.5.38 ships PostgreSQL 16.4.0, matching the architecture's PG16 baseline and the pinned legacy image tag"
  type        = string
  default     = "15.5.38"
}

variable "postgres_storage_size" {
  description = "Size of the PostgreSQL persistent volume"
  type        = string
  default     = "20Gi"
}

variable "cloud_armour_enabled" {
  description = "Front the load balancer with a Cloud Armor policy"
  type        = bool
  default     = true
}

variable "deletion_protection" {
  description = "Block accidental deletion of the GKE cluster"
  type        = bool
  default     = false
}
