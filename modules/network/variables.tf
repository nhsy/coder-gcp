variable "project" {
  type = string
}

variable "region" {
  type = string
}

variable "unique_id" {
  type = string
}

variable "network_name" {
  type = string
}

variable "routing_mode" {
  type    = string
  default = "REGIONAL"
}

variable "auto_create_subnetworks" {
  type    = bool
  default = false
}

variable "delete_default_internet_gateway_routes" {
  type    = bool
  default = false
}

variable "description" {
  type    = string
  default = null
}

variable "subnets" {
  type = map(object({
    subnet_name                      = string
    subnet_cidr                      = string
    subnet_region                    = string
    subnet_private_access            = optional(string, "false")
    subnet_flow_logs                 = optional(string, "false")
    subnet_flow_logs_interval        = optional(string, "INTERVAL_5_SEC")
    subnet_flow_logs_sampling        = optional(string, "0.5")
    subnet_flow_logs_metadata        = optional(string, "INCLUDE_ALL_METADATA")
    subnet_flow_logs_filter          = optional(string, "true")
    subnet_flow_logs_metadata_fields = optional(list(string), [])
    secondary_ranges                 = optional(map(string), {})
    description                      = optional(string)
    purpose                          = optional(string)
    role                             = optional(string)
  }))
}

variable "router_name" {
  type    = string
  default = "cr-nat-router"
}

variable "router_nat_name" {
  type    = string
  default = "rn-nat-gateway"
}

variable "nat_ip_count" {
  type    = number
  default = 2

  validation {
    condition     = var.nat_ip_count >= 1
    error_message = "At least one NAT address is required; the addresses are allowlisted downstream."
  }
}

variable "master_ipv4_cidr_block" {
  type = string
}

# Key into var.subnets for the subnet the internal Gateway's address comes from.
variable "internal_lb_subnet" {
  type = string

  validation {
    condition     = contains(keys(var.subnets), var.internal_lb_subnet)
    error_message = "internal_lb_subnet must name a key of var.subnets."
  }
}
