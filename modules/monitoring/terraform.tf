terraform {
  required_version = ">= 1.9.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"

      # google.billing carries a quota project, which the Budget API requires
      # of user credentials. Only budget.tf uses it.
      configuration_aliases = [google.billing]
    }
  }
}
