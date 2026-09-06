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
  ]
}

variable "database_roles" {
  type = list(string)
  default = [
    # For the Cloud SQL Auth Proxy. Inert until a Cloud SQL instance exists.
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
