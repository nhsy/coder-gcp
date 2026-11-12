###
# A monthly budget on this project, alerting the same email channel as the
# coderd policies.
#
# It alerts and nothing more: a budget never stops spending, and billing data
# lags by hours, so an alert can arrive after the money has gone. Its job is to
# say the lab has been left running, or that a GPU workspace was not stopped.
#
# Scoped to this one project, which is what lets the project's Owner create it
# without any role on the billing account. Budgets belong to the billing
# account rather than the project, so this resource is the only thing that
# removes it at teardown.
#
# Both calls go through the google.billing provider alias: the Budget API, and
# the Cloud Billing API behind the project's billing account, reject requests
# from user credentials that carry no quota project.
###
data "google_project" "billing" {
  count    = var.create && var.budget_enabled ? 1 : 0
  provider = google.billing

  project_id = var.project
}

resource "google_billing_budget" "project" {
  count    = var.create && var.budget_enabled ? 1 : 0
  provider = google.billing

  billing_account = data.google_project.billing[0].billing_account
  display_name    = "Coder lab (${var.unique_id})"

  budget_filter {
    projects        = ["projects/${data.google_project.billing[0].number}"]
    calendar_period = "MONTH"
  }

  # The currency must match the billing account's own. It is set explicitly
  # so a mismatch fails the apply, rather than quietly creating a budget of the
  # same number in whatever currency the account bills in.
  amount {
    specified_amount {
      currency_code = var.budget_currency
      units         = tostring(var.budget_amount)
    }
  }

  threshold_rules {
    threshold_percent = 0.5
    spend_basis       = "CURRENT_SPEND"
  }

  threshold_rules {
    threshold_percent = 0.9
    spend_basis       = "CURRENT_SPEND"
  }

  threshold_rules {
    threshold_percent = 1.0
    spend_basis       = "CURRENT_SPEND"
  }

  # The early warning: projected to pass the budget before the month is out.
  threshold_rules {
    threshold_percent = 1.0
    spend_basis       = "FORECASTED_SPEND"
  }

  # To the alert address alone. If the email channel is turned off, there is
  # nowhere else to send them, so the billing account's admins get them
  # instead rather than nobody.
  all_updates_rule {
    monitoring_notification_channels = google_monitoring_notification_channel.email[*].id
    disable_default_iam_recipients   = var.notification_enabled
  }
}
