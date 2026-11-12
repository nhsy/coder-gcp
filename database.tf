###
# The database credential, shared by both modes.
#
# One password rather than one per mode. Only one of the two consumers is ever
# built -- the Bitnami release in modules/k8s or google_sql_user in
# modules/cloudsql -- so a per-mode resource meant modules/k8s reconciling two
# possibly-absent values with a conditional and a one() around an index into an
# empty list. Generating it here removes that reconciliation entirely and costs
# a string in state on whichever path does not consume it.
#
# Alphanumeric only. The value is interpolated into a postgres:// URL in
# modules/k8s, and anything from the special set would have to be
# percent-encoded there -- a step nothing would fail loudly for getting wrong.
###
resource "random_password" "db" {
  length  = 32
  special = false
}

###
# ...and written to the coder-db-password shell modules/prereqs creates.
#
# This is the deliberate exception to the rule stated against coder-admin-password
# in modules/prereqs/main.tf: no version is written there because that value is
# generated out of band precisely so that nothing anyone chose lands in a file or
# in state. This one is machine-generated and already in state by construction, so
# a version adds no exposure -- it only makes the credential recoverable without
# terraform.tfstate.
#
# secret_data is ForceNew, so a changed password destroys the version before
# creating its replacement. create_before_destroy inverts that: a rotation must
# never leave the secret with no accessible version.
#
# Created by the untargeted `task tf:apply`, not by `task prereqs` or `task infra`:
# it is a dependent of random_password.db, and targeting reaches a target's
# dependencies, never its dependents.
###
resource "google_secret_manager_secret_version" "db_password" {
  secret      = module.prereqs.secret_names["coder-db-password"]
  secret_data = random_password.db.result

  lifecycle {
    create_before_destroy = true
  }
}

# State migration for an existing deployment: the password was generated inside
# modules/cloudsql before it moved here, and without this the apply destroys it,
# generates a new value and updates both google_sql_user.coder and the
# coder-db-url secret -- which does not roll the coderd pods, so the running
# control plane keeps the old password and breaks at its next reconnect.
#
# This form is for a state in cloudsql mode; an in-cluster one needs
# module.k8s.random_password.postgres[0] as the source instead. Only one may be
# present -- two moved blocks sharing a destination is an error. Safe to delete
# once applied.
moved {
  from = module.cloudsql.random_password.db[0]
  to   = random_password.db
}
