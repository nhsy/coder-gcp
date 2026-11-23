variable "create" {
  type    = bool
  default = true
}

variable "project" {
  type = string
}

variable "unique_id" {
  type = string
}

variable "namespace" {
  type    = string
  default = "coder"
}

variable "workspace_namespace" {
  type    = string
  default = "coder-workspaces"
}

variable "coder_fqdn" {
  type = string

  validation {
    condition     = length(var.coder_fqdn) <= 63
    error_message = "Coder FQDN max length 63 characters."
  }
}

variable "coder_wildcard_fqdn" {
  type = string
}

variable "coder_url" {
  type = string
}

variable "dns_zone_name" {
  type = string
}

# Reserved in modules/prereqs alongside the DNS records that resolve to it.
variable "lb_ip_address_name" {
  type = string
}

variable "region" {
  type = string
}

# The VPC the private zone is visible to.
variable "network_self_link" {
  type = string
}

# Reserved in modules/network; the internal Gateway takes it by name and the
# private zone's records point at the address.
variable "internal_lb_ip_address_name" {
  type = string
}

variable "internal_lb_ip_address" {
  type = string
}

# Source of every request arriving through the internal load balancer.
variable "proxy_subnet_cidrs" {
  type = list(string)
}

variable "internal_gateway_name" {
  type    = string
  default = "coder-internal"
}

variable "coder_chart_version" {
  type = string
}

variable "coder_chart_repository" {
  type    = string
  default = "https://helm.coder.com/v2"
}

variable "coder_replicas" {
  type = number
}

variable "coder_resources" {
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })
}

variable "postgres_resources" {
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })
}

variable "coderd_service_account" {
  type = string
}

variable "coder_service_account_name" {
  type    = string
  default = "coder"
}

variable "postgres_chart_version" {
  type = string
}

variable "postgres_image_repository" {
  type    = string
  default = "bitnamilegacy/postgresql"
}

variable "postgres_image_tag" {
  type    = string
  default = "16.4.0-debian-12-r9"
}

variable "postgres_database" {
  type    = string
  default = "coder"
}

variable "postgres_username" {
  type    = string
  default = "coder"
}

variable "postgres_storage_size" {
  type = string
}

variable "storage_class_name" {
  type    = string
  default = "coder-workspace-ssd"
}

variable "cloud_armour_enabled" {
  type    = bool
  default = true
}

variable "cloud_armour_whitelist_cidrs" {
  type = list(string)
}

variable "gateway_name" {
  type    = string
  default = "coder"
}

variable "database_mode" {
  type    = string
  default = "in-cluster"

  validation {
    condition     = contains(["in-cluster", "cloudsql"], var.database_mode)
    error_message = "database_mode must be one of: in-cluster, cloudsql."
  }
}

# Generated in the root and used by whichever database this build stands up:
# the Bitnami release below in in-cluster mode, google_sql_user in cloudsql
# mode. Deliberately not a cloudsql_* value -- one credential serves both modes,
# so no default and no branch.
variable "db_password" {
  type      = string
  sensitive = true
}

###
# Cloud SQL. Every value is empty in in-cluster mode, where module.cloudsql has
# no instances and its outputs are null; postgres.tf only reads them on the
# cloudsql branch.
###
variable "cloudsql_instance_connection_name" {
  type    = string
  default = ""
}

variable "cloudsql_database_name" {
  type    = string
  default = ""
}

variable "cloudsql_username" {
  type    = string
  default = ""
}

variable "cloudsql_proxy_resources" {
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })
  default = {
    cpu_request = "100m"
    cpu_limit   = "500m"
    memory      = "256Mi"
  }
}

variable "cloudsql_proxy_image" {
  type    = string
  default = ""

  validation {
    # Same hazard as the workspace image: a rolling tag in the database path
    # means two nodes can run different proxy builds. The empty default is
    # allowed because in-cluster mode renders no sidecar at all.
    condition     = var.cloudsql_proxy_image == "" || (can(regex(":", var.cloudsql_proxy_image)) && !endswith(var.cloudsql_proxy_image, ":latest"))
    error_message = "cloudsql_proxy_image must carry an explicit, non-latest tag."
  }
}

###
# External provisioners (premium). In community none of these are read: the
# release, its PSK and its identity binding all count to zero.
###
variable "premium" {
  description = "True when coder_edition is premium: run builds on external provisioner pods instead of inside coderd"
  type        = bool
  default     = false
}

variable "coder_provisioner_daemons" {
  description = "In-process provisioner daemons per coderd replica. Zero in premium, where the external provisioners take every build"
  type        = number
  default     = 3
}

variable "provisioner_replicas" {
  type    = number
  default = 3
}

variable "provisioner_resources" {
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })
  default = {
    cpu_request = "1000m"
    cpu_limit   = "1000m"
    memory      = "1Gi"
  }
}

# Null in community, where there is no provisioner identity to bind.
variable "provisioner_service_account" {
  type    = string
  default = null
}

variable "provisioner_service_account_name" {
  description = "Kubernetes service account the provisioner chart creates. The chart renders its workspace RBAC only when it owns the account, so Terraform names it rather than creating it"
  type        = string
  default     = "coder-provisioner"
}
