###
# Alerting on the Coder control plane.
#
# Unlike modules/k8s this reads nothing from the cluster -- Cloud Monitoring
# evaluates the PromQL server-side against series GMP has already ingested -- so
# it needs no depends_on and configures no kubernetes or helm provider. It is
# still a separate phase because the policies are only meaningful once coderd is
# up and being scraped.
#
# The address is var.coder_admin_email rather than a dedicated alerting variable:
# on this lab the owner of the deployment and the person who wants to hear about
# it are the same, and a second copy of the value is a second thing to drift.
###
module "monitoring" {
  source = "./modules/monitoring"

  project     = var.project
  unique_id   = module.prereqs.unique_id
  alert_email = var.coder_admin_email

  # The no-provisioners alert counts coderd's in-process daemons, which premium
  # sets to zero, so it would fire permanently there. It is left out in premium
  # until the external-daemon series has been checked on a live deployment.
  premium = local.premium

  # A monthly budget on this project, alerting the same email channel. The
  # google.billing alias carries the quota project the Budget API requires.
  budget_enabled  = var.budget_enabled
  budget_amount   = var.budget_amount
  budget_currency = var.budget_currency

  providers = {
    google         = google
    google.billing = google.billing
  }
}
