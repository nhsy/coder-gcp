variable "create" {
  description = "Create the Cloud SQL instance and its private services access peering. False leaves the VPC byte-identical to an in-cluster deployment"
  type        = bool
  default     = true
}

variable "project" {
  type = string
}

variable "region" {
  type = string
}

variable "unique_id" {
  type = string
}

variable "network_id" {
  description = "Self link or id of the VPC the instance is peered into. Private IP is reachable only from this network"
  type        = string
}

variable "database_version" {
  description = "PostgreSQL major version. Matches the version the in-cluster chart runs, so the two modes are the same database"
  type        = string
  default     = "POSTGRES_16"
}

variable "edition" {
  description = "Cloud SQL edition. ENTERPRISE is required for shared-core and db-custom-* tiers; the API defaults PostgreSQL 16 and later to ENTERPRISE_PLUS, which rejects them"
  type        = string
  default     = "ENTERPRISE"

  validation {
    condition     = contains(["ENTERPRISE", "ENTERPRISE_PLUS"], var.edition)
    error_message = "edition must be \"ENTERPRISE\" or \"ENTERPRISE_PLUS\"."
  }
}

variable "tier" {
  description = "Machine type for the instance. Shared-core (db-g1-small, db-f1-micro) or db-custom-<vcpu>-<mb> under the ENTERPRISE edition; the db-perf-optimized-N-* series under ENTERPRISE_PLUS. Shared-core carries no SLA and cannot take a REGIONAL standby"
  type        = string
  default     = "db-g1-small"
}

variable "availability_type" {
  description = "ZONAL for a single-zone instance, REGIONAL for a synchronous standby in a second zone. REGIONAL is the production shape and doubles the cost"
  type        = string
  default     = "ZONAL"

  validation {
    condition     = contains(["ZONAL", "REGIONAL"], var.availability_type)
    error_message = "availability_type must be \"ZONAL\" or \"REGIONAL\"."
  }

  # A standby needs a dedicated core: shared-core instances cannot be made
  # REGIONAL. Both values are individually legal, so nothing else catches the
  # pair -- and without this the plan is clean and the Google API rejects the
  # instance mid-apply, after the PSA address and peering it depends on have
  # already been created. That leaves the module half-built and reports the
  # tier rather than the setting that was actually changed.
  #
  # Cross-variable validation, which needs terraform 1.9. It has to live here
  # rather than at the root, where the tier is local.cloudsql_tier and a
  # validation block cannot reference a local.
  validation {
    condition     = var.availability_type != "REGIONAL" || !can(regex("^db-(f1|g1)-", var.tier))
    error_message = "availability_type REGIONAL needs a dedicated-core tier; shared-core machine types such as db-g1-small and db-f1-micro cannot take a standby. Raise coder_edition to premium, or set cloudsql_tier to a db-custom-* machine type."
  }
}

variable "disk_size" {
  description = "Size of the data disk in GB. A floor rather than a ceiling while disk_autoresize is on"
  type        = number
  default     = 20
}

variable "disk_autoresize" {
  description = "Grow the data disk automatically when it fills. disk_size is held in ignore_changes so a grown disk is never shrunk back on the next apply"
  type        = bool
  default     = true
}

variable "backup_enabled" {
  description = "Take automated daily backups"
  type        = bool
  default     = true
}

variable "backup_start_time" {
  description = "HH:MM UTC at which the daily backup window opens"
  type        = string
  default     = "03:00"
}

variable "pitr_enabled" {
  description = "Retain write-ahead logs for point-in-time recovery. Restarts the instance when switched on after creation"
  type        = bool
  default     = false
}

variable "maintenance_window" {
  description = "One-hour UTC window in which Google may restart the instance to apply updates. day is 1-7 from Monday"
  type = object({
    day          = number
    hour         = number
    update_track = string
  })
  default = {
    day          = 7
    hour         = 4
    update_track = "stable"
  }
}

variable "deletion_protection" {
  description = "Block deletion of the instance. Applied twice on purpose: once Terraform-side and once through the API flag, because either alone leaves a route to deleting it"
  type        = bool
  default     = false
}

variable "psa_address" {
  description = "First address of the range reserved for private services access. Google allocates the instance's private IP out of this block"
  type        = string
  default     = "10.67.0.0"
}

variable "psa_prefix_length" {
  description = "Prefix length of the private services access allocation. /24 is Google's minimum; /16 is the conventional production size"
  type        = number
  default     = 22
}

variable "database_name" {
  description = "Name of the database Coder's migrations run against"
  type        = string
  default     = "coder"
}

variable "username" {
  description = "Built-in PostgreSQL user coderd connects as"
  type        = string
  default     = "coder"
}

variable "password" {
  description = "Password for the built-in user. Supplied by the root so that both database modes share one generated credential rather than one each"
  type        = string
  sensitive   = true
}
