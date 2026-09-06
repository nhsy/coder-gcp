###
# These read through APIs this module itself enables, so they must not be
# evaluated during the first plan. depends_on defers the read to apply time
# while google_project_service is still pending; once the APIs are on, they
# resolve normally.
###
data "google_project" "current" {
  project_id = var.project

  depends_on = [google_project_service.default]
}

data "google_compute_zones" "available" {
  project = var.project
  region  = var.region

  depends_on = [google_project_service.default]
}
