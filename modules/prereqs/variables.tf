variable "project" {
  type = string
}

variable "region" {
  type = string

  validation {
    condition     = can(regex("^(europe-west1|europe-west2|us-central1)$", var.region))
    error_message = "The region must be one of: europe-west1, europe-west2, us-central1."
  }
}

variable "dns_domain" {
  type = string
}

variable "services" {
  type = list(string)
  default = [
    "artifactregistry.googleapis.com",
    "certificatemanager.googleapis.com",
    "cloudkms.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "compute.googleapis.com",
    "container.googleapis.com",
    "dns.googleapis.com",
    "iam.googleapis.com",
    "logging.googleapis.com",
    "monitoring.googleapis.com",
    "networksecurity.googleapis.com",
    "secretmanager.googleapis.com",
    # Enabled unconditionally, even in in-cluster mode. Enabling an API is
    # idempotent and costs nothing while unused, and gating these two would mean
    # threading database_mode into a module that otherwise knows nothing about
    # where the database lives.
    "servicenetworking.googleapis.com",
    "sqladmin.googleapis.com",
  ]
}

variable "node_pool_names" {
  type = list(string)
}

variable "node_roles" {
  type = list(string)
  default = [
    "roles/artifactregistry.reader",
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/stackdriver.resourceMetadata.writer",
  ]
}

variable "coderd_roles" {
  type = list(string)
  default = [
    "roles/monitoring.metricWriter",
    "roles/secretmanager.secretAccessor",
    # The Cloud SQL Auth Proxy runs as a native sidecar in the coderd pod, so it
    # shares the pod's Kubernetes service account and therefore this identity --
    # there is no second account it could authenticate as. Granted
    # unconditionally: cloudsql.client confers nothing when no instance exists.
    "roles/cloudsql.client",
  ]
}

variable "secret_ids" {
  type = list(string)
  default = [
    "coder-db-password",
    "coder-oidc-client-secret",
    "coder-license",
    # Owner account bootstrap. The email and username are written from the
    # variables below; the password is generated out of band by
    # scripts/coder-admin-secrets.sh, so this module creates its shell only.
    "coder-admin-email",
    "coder-admin-username",
    "coder-admin-password",
  ]
}

variable "coder_admin_email" {
  description = "Email address of the initial Coder owner account"
  type        = string
}

variable "coder_admin_username" {
  description = "Username of the initial Coder owner account"
  type        = string
}

variable "premium" {
  description = "True when coder_edition is premium. Moves the workspace compute role and actAs from coderd to the external provisioners' own identity"
  type        = bool
  default     = false
}

variable "coder_license" {
  description = "Coder Premium licence (JWT). Written to the coder-license secret write-only, in premium"
  type        = string
  ephemeral   = true
  default     = null
}

variable "coder_license_version" {
  description = "Bumped to write a renewed licence, since Terraform cannot diff a write-only value"
  type        = number
  default     = 1
}
