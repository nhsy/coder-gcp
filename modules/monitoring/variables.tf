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
