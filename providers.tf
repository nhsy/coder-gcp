provider "google" {
  project = var.project
  region  = var.region
}

# Only for the project budget in modules/monitoring. The Cloud Billing Budget API
# rejects calls from user credentials without a quota project, so this alias
# bills its requests to the deployment's own project. It is an alias rather than
# a change to the default provider so that no other resource's API calls change.
provider "google" {
  alias                 = "billing"
  project               = var.project
  region                = var.region
  user_project_override = true
  billing_project       = var.project
}

provider "google-beta" {
  project = var.project
  region  = var.region
}

provider "kubernetes" {
  host                   = local.kube_host
  cluster_ca_certificate = local.kube_ca_certificate
  token                  = data.google_client_config.current.access_token
}

provider "helm" {
  kubernetes = {
    host                   = local.kube_host
    cluster_ca_certificate = local.kube_ca_certificate
    token                  = data.google_client_config.current.access_token
  }
}
