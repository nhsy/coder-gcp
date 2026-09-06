output "notification_channel_id" {
  value = try(google_monitoring_notification_channel.email[0].id, null)
}

output "alert_policy_names" {
  value = [for policy in google_monitoring_alert_policy.default : policy.name]
}
