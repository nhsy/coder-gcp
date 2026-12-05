terraform {
  required_version = ">= 1.9.0"

  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.0"
    }
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
  }
}

provider "coder" {}

# No credentials block. ADC resolves through the GKE metadata server to whichever
# identity runs the provisioner -- coderd in community, the external provisioner
# in premium -- and that service account carries the coderWorkspaceCompute
# custom role created by modules/prereqs.
provider "google" {
  project = var.project
  region  = var.region
  zone    = var.zone
}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

###
# Template variables. Supplied at push time by task coder:template:push:gce,
# because the subnetwork and service account names carry the deployment's
# random suffix.
###
variable "project" {
  description = "GCP project the workspace instances are created in"
  type        = string
}

variable "region" {
  description = "Region the workspace instances are created in"
  type        = string
  default     = "europe-west1"
}

variable "zone" {
  description = "Zone the workspace instances are created in. Instances are zonal, so a workspace lives and dies with this zone"
  type        = string
  default     = "europe-west1-b"
}

variable "subnetwork" {
  description = "Name of the workspace subnet. Private Google Access is on and there is no external IP, so egress to Google APIs stays internal"
  type        = string
}

variable "service_account" {
  description = "Email of the service account attached to workspace VMs. Holds no roles; it exists so the metadata server will mint an instance identity token for the agent"
  type        = string
}

locals {
  # Instance names are per-project and must be RFC1035: lowercase, starting
  # with a letter, no trailing hyphen, and 63 characters at most. Coder allows
  # 32 characters for each of the owner and workspace names, so the join can
  # reach 71 and has to be truncated -- and the cut can land on a hyphen, which
  # GCE rejects with a validation error that names neither cause.
  instance_name = "coder-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
  instance      = replace(substr(local.instance_name, 0, 63), "/-+$/", "")

  # A stopped workspace keeps its disk, so the instance resource has to exist
  # in both states -- see the comment on desired_status below.
  running = data.coder_workspace.me.start_count == 1

  ###
  # Cost, surfaced through coder_metadata for the same reason the gce-gpu-96gb
  # template does it: a VM workspace is not on a node pool, so nothing in the
  # cluster's cost story covers it and task nodepool:stop does not reach it.
  # The figures are small here, and that is worth showing rather than leaving
  # to be assumed -- the contrast with the GPU template is the useful part.
  #
  # europe-west1 list prices from the Cloud Billing Catalog API, checked
  # 2026-09-09. Estimates: E2 earns no sustained-use discount, so list price is
  # what a month costs, and they exclude egress and snapshots. Price a real
  # commitment at https://cloud.google.com/products/calculator instead.
  ###
  # Numbers rather than preformatted strings, so the disk can be added to them
  # below. E2 core $0.02399337/h, RAM $0.00321609/GiB-h, both EMEA-wide.
  instance_hourly_cost = {
    "e2-standard-2" = 0.0737 # 2 vCPU, 8 GiB
    "e2-standard-4" = 0.1474 # 4 vCPU, 16 GiB
  }

  # Balanced PD capacity, $0.10/GiB-month. 730 hours is the month Google bills
  # against.
  disk_monthly_cost = data.coder_parameter.disk_size.value * 0.10
  disk_hourly_cost  = local.disk_monthly_cost / 730

  # A running workspace bills for the instance AND its disk, so the running
  # figure has to carry both -- quoting the instance alone understates what the
  # workspace actually costs, and the disk is the term that does not stop when
  # the instance does. Stopped is the disk on its own.
  running_hourly_cost = local.instance_hourly_cost[data.coder_parameter.machine_type.value] + local.disk_hourly_cost

  # Both items carry both units. A per-hour running cost beside a per-month
  # stopped one invites exactly the wrong comparison -- "~$5.00/mo" reads as
  # larger than "~$0.08/hr" at a glance, when it is about a twelfth of it. The
  # hourly figure is what an ephemeral workspace is billed by; the monthly is
  # what makes the two states comparable. Neither alone does both jobs.
  #
  # 730 hours is the month Google bills against. The hourly precision is
  # adaptive because a stopped workspace costs well under a cent an hour, and
  # "%.2f" would render that as "$0.00" -- a figure that is not merely imprecise
  # but says the opposite of the thing this item exists to say.
  running_monthly_cost = local.running_hourly_cost * 730

  cost_running = format("~$%s/hr · ~$%s/mo",
    format(local.running_hourly_cost < 0.01 ? "%.3f" : "%.2f", local.running_hourly_cost),
  replace(format("%.0f", local.running_monthly_cost), "/^(\\d)(\\d{3})$/", "$1,$2"))

  cost_stopped = format("~$%s/hr · ~$%s/mo",
    format(local.disk_hourly_cost < 0.01 ? "%.3f" : "%.2f", local.disk_hourly_cost),
  replace(format("%.0f", local.disk_monthly_cost), "/^(\\d)(\\d{3})$/", "$1,$2"))

}

data "coder_parameter" "machine_type" {
  name         = "machine_type"
  display_name = "Machine type"
  description  = "e2 series. The instance is billed while running, whatever the workspace is doing"
  default      = "e2-standard-2"
  mutable      = true

  option {
    name  = "e2-standard-2 (2 vCPU, 8 GB)"
    value = "e2-standard-2"
  }

  option {
    name  = "e2-standard-4 (4 vCPU, 16 GB)"
    value = "e2-standard-4"
  }
}

data "coder_parameter" "disk_size" {
  name         = "disk_size"
  display_name = "Boot disk size"
  description  = "GB of persistent disk. Survives a stop and is billed while the workspace exists, running or not"
  type         = "number"
  default      = "50"
  mutable      = false

  validation {
    min = 30
    max = 200
  }
}

resource "coder_agent" "main" {
  os   = "linux"
  arch = "amd64"

  # Instance identity rather than a token. The agent asks the metadata server
  # for a signed JWT and coderd verifies it against Google's public
  # certificates, so no credential is written into instance metadata where
  # anyone holding compute.instances.get could read it. This is the whole
  # reason the workspace VMs carry a service account at all.
  auth = "google-instance-identity"

  startup_script = <<-EOT
    set -e
    # Code lives in git: the boot disk is convenience, not durable storage.

    # TERM fallback. Ghostty advertises xterm-ghostty and kitty xterm-kitty,
    # neither of which this image carries a terminfo entry for, and `coder ssh`
    # passes the client's TERM straight through to the remote pty -- so tput,
    # clear, less and anything curses-based break on an otherwise healthy
    # workspace. The guard is written into the shell rc rather than exported
    # here: this script runs once, in its own process, while TERM is set per
    # session by the SSH pty request. It replaces only a TERM with no terminfo
    # entry, so a valid one -- iTerm, Terminal.app, VS Code, the Coder web
    # terminal -- is left alone. The boot disk survives a stop/start, so the
    # marker grep is what stops every start appending another copy.
    if ! grep -q coder-term-fallback "$HOME/.bashrc" 2>/dev/null; then
      cat >>"$HOME/.bashrc" <<'RC'

    # coder-term-fallback -- see the template's startup_script.
    if ! infocmp "$TERM" >/dev/null 2>&1; then export TERM=xterm-256color; fi
    RC
    fi
  EOT

  metadata {
    display_name = "CPU Usage"
    key          = "cpu"
    script       = "coder stat cpu"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "RAM Usage"
    key          = "mem"
    script       = "coder stat mem"
    interval     = 10
    timeout      = 1
  }

  metadata {
    display_name = "Disk Usage"
    key          = "disk"
    script       = "coder stat disk --path /"
    interval     = 60
    timeout      = 1
  }
}

data "google_compute_image" "ubuntu" {
  family  = "ubuntu-2404-lts-amd64"
  project = "ubuntu-os-cloud"
}

# Deliberately NOT gated on start_count, unlike the pod in the kubernetes
# template. Destroying the instance would take the boot disk with it, so a stop
# has to leave the resource in place and change its run state instead.
resource "google_compute_instance" "workspace" {
  name         = local.instance
  machine_type = data.coder_parameter.machine_type.value
  zone         = var.zone

  desired_status = local.running ? "RUNNING" : "TERMINATED"

  # Required for two mutable things here: machine_type, which GCE will not
  # change on a running instance, and the service_account block.
  allow_stopping_for_update = true

  boot_disk {
    auto_delete = true

    initialize_params {
      # Family form, deliberately not data.google_compute_image.ubuntu.self_link.
      # The data source resolves the family to a *versioned* link that changes
      # every time Canonical publishes a new image; boot_disk is ForceNew and
      # auto_delete is on, so that diff replaces the instance and takes the
      # user's disk with it, on a plan nobody asked for. The provider's image
      # diff suppressor absorbs a moving family, but only in this form. The data
      # source stays because it still fails the plan loudly if the family goes.
      image = "ubuntu-os-cloud/${data.google_compute_image.ubuntu.family}"
      size  = data.coder_parameter.disk_size.value
      type  = "pd-balanced"
    }
  }

  network_interface {
    subnetwork = var.subnetwork
    # No access_config, so no external IP. Google API calls go over Private
    # Google Access; other internet traffic leaves through Cloud NAT. The
    # agent's connection to the Coder URL never leaves the VPC: the private
    # zone resolves it to the internal Gateway.
  }

  # scopes is required by the provider even though the account holds no roles,
  # so a token minted with cloud-platform scope still authorises nothing.
  service_account {
    email  = var.service_account
    scopes = ["cloud-platform"]
  }

  metadata = {
    # Read verbatim, with no templatefile() and no interpolation, so that the
    # script stays valid bash and shellcheck lints it like anything in scripts/.
    # A .tftpl would work only until it grew a shell variable of its own.
    startup-script = file("${path.module}/startup.sh")

    # base64, not an inlined script. The init script is multi-line and carries
    # quotes of its own, so passing it to bash -c means picking an escaping
    # scheme that survives Terraform and the shell -- and getting it wrong
    # collapses it onto one line, where the first variable it sets is never
    # assigned and the agent dies on "unbound variable". Encoding sidesteps
    # quoting and heredoc dedent alike: the payload is one line of
    # [A-Za-z0-9+/=] whatever the script contains.
    #
    # No token appears here either: init_script authenticates via instance
    # identity, so this is a script, not a credential.
    coder-init-b64 = base64encode(coder_agent.main.init_script)

    # The serial console carries the startup script's output, and is the only
    # way to debug an instance whose agent never registers.
    serial-port-logging-enable = "TRUE"

    block-project-ssh-keys = "TRUE"
  }

  labels = {
    coder-workspace = lower(data.coder_workspace.me.name)
    coder-owner     = lower(data.coder_workspace_owner.me.name)
  }

  lifecycle {
    # Both attributes are ForceNew, and auto_delete on the boot disk makes any
    # replacement data loss. name is derived from the owner and workspace names,
    # so a rename would otherwise rebuild the VM; image is belt-and-braces on
    # top of the family reference above.
    ignore_changes = [
      name,
      boot_disk[0].initialize_params[0].image,
    ]
  }
}

resource "coder_metadata" "workspace" {
  resource_id = google_compute_instance.workspace.id

  item {
    key   = "machine type"
    value = data.coder_parameter.machine_type.value
  }

  item {
    key   = "zone"
    value = var.zone
  }

  item {
    key   = "disk size"
    value = "${data.coder_parameter.disk_size.value} GB"
  }

  # Two figures rather than one, because stopping the workspace stops the
  # instance and not the disk.
  item {
    key   = "est. cost running"
    value = local.cost_running
  }

  item {
    key   = "est. cost stopped"
    value = local.cost_stopped
  }

  item {
    key   = "internal IP"
    value = google_compute_instance.workspace.network_interface[0].network_ip
  }
}

###
# PyCharm only, the same single jetbrains module as the kubernetes template:
# this template exists for work that needs a VM, and
# a narrower surface means fewer things installing themselves into the boot
# disk on every start.
#
# PY is PyCharm Professional; Community cannot act as a remote backend. The
# handoff is client-side over the agent's tunnel, so no port is opened.
###
module "jetbrains" {
  count    = data.coder_workspace.me.start_count
  source   = "registry.coder.com/coder/jetbrains/coder"
  version  = "1.4.0"
  agent_id = coder_agent.main.id
  folder   = "/home/coder"
  default  = ["PY"]
}
