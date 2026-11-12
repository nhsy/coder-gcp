variable "create" {
  type    = bool
  default = true
}

variable "project" {
  type = string
}

variable "unique_id" {
  type = string
}

variable "alert_email" {
  type = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alert_email))
    error_message = "Alert email must be a valid address."
  }
}

###
# Creating the channel is separate from creating the policies. Google sends a
# verification mail to the address and the channel delivers nothing until the
# link in it is clicked, so a deployment that nobody is watching can turn the
# mail off and still keep the policies -- incidents remain visible in the
# console either way.
###
variable "notification_enabled" {
  type    = bool
  default = true
}

# coderd_no_provisioners counts coderd's in-process daemons, which premium sets
# to zero, so it would fire permanently there. Premium leaves it out until the
# external-daemon series has been checked on a live deployment.
variable "premium" {
  type    = bool
  default = false
}

###
# The project budget (budget.tf). Monthly, in the billing account's currency.
###
variable "budget_enabled" {
  type    = bool
  default = true
}

variable "budget_amount" {
  type    = number
  default = 50
}

variable "budget_currency" {
  type    = string
  default = "GBP"
}
