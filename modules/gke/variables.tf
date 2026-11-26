variable "project" {
  type = string
}

variable "region" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "network" {
  type = string
}

variable "subnetwork" {
  type = string
}

variable "pods_range_name" {
  type = string
}

variable "services_range_name" {
  type = string
}

variable "master_ipv4_cidr_block" {
  type = string
}

variable "authorized_networks" {
  type = list(string)
}

# One identity per pool, keyed by node_pools key.
variable "service_account_emails" {
  type = map(string)
}

variable "release_channel" {
  type    = string
  default = "REGULAR"
}

variable "deletion_protection" {
  type    = bool
  default = false
}

variable "node_pools" {
  type = map(object({
    machine_type   = string
    node_count     = optional(number)
    min_count      = optional(number)
    max_count      = optional(number)
    disk_size_gb   = optional(number, 50)
    disk_type      = optional(string, "pd-balanced")
    node_locations = optional(list(string))
    max_pods       = optional(number, 32)
    spot           = optional(bool, false)
    labels         = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
    sandbox = optional(string)
  }))

  # upper() below would turn any string into a sandbox_config type, so reject
  # anything but gvisor here rather than relying on the root's validation.
  validation {
    condition     = alltrue([for v in values(var.node_pools) : v.sandbox == null || v.sandbox == "gvisor"])
    error_message = "A node pool's sandbox must be null or \"gvisor\"."
  }

  # node_count and min_count/max_count are mutually exclusive. Caught here
  # because the provider-level error for setting both is opaque.
  validation {
    condition = alltrue([
      for k, v in var.node_pools :
      (v.node_count != null) != (v.min_count != null)
    ])
    error_message = "Each node pool must set exactly one of node_count (static) or min_count (autoscaling)."
  }

  validation {
    condition = alltrue([
      for k, v in var.node_pools :
      v.min_count == null || v.max_count != null
    ])
    error_message = "An autoscaling node pool must set max_count alongside min_count."
  }

  validation {
    condition = alltrue([
      for k, v in var.node_pools : alltrue([
        for t in v.taints : contains(["NO_SCHEDULE", "PREFER_NO_SCHEDULE", "NO_EXECUTE"], t.effect)
      ])
    ])
    error_message = "Taint effect must be one of NO_SCHEDULE, PREFER_NO_SCHEDULE, NO_EXECUTE."
  }
}

variable "node_oauth_scopes" {
  type    = list(string)
  default = ["https://www.googleapis.com/auth/cloud-platform"]
}
