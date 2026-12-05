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
# Template variables. Supplied at push time by
# task coder:template:push:gce-gpu-96gb, because the subnetwork and service
# account names carry the deployment's random suffix.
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
  # The same zone as the pod pool and the gce template, deliberately.
  # g4-standard-48 is offered in both europe-west1-b and -c -- checked against
  # the API rather than the GPU locations page, which lists only -c and is out
  # of date -- so there is no reason to open a second failure domain for GPU
  # workspaces. europe-west1-d does not offer it, so this is not a free choice
  # across the whole region.
  default = "europe-west1-b"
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
  # Cost, surfaced through coder_metadata because this is the most expensive
  # thing the deployment can create and the dashboard otherwise says nothing
  # about it. Figures are europe-west1 list prices from the Cloud Billing
  # Catalog API, checked 2026-09-09, and they are estimates: they exclude
  # network egress, snapshots and any discount an account carries. Price a real
  # commitment at https://cloud.google.com/products/calculator instead.
  #
  # A map rather than a bare string, and numbers rather than preformatted
  # strings. There is one machine type today; the map is what makes a second
  # GPU shape one more entry rather than a figure that quietly stops matching
  # the instance beside it, and keeping it numeric is what lets the disk be
  # added to it below.
  #
  # The GPU is a THIRD billing component, not part of the machine type's price.
  # This was got wrong once: the absence of a guest_accelerator block below says
  # the GPU is implicit in the machine type, and it is easy to carry that over
  # into billing and assume core plus RAM is the whole instance. It is not --
  # "RTX 6000 96GB attached to Spot Preemptible VMs running in Belgium" is its
  # own SKU, and Google's docs name vCPU, memory and the GPU as three distinct
  # components for billing and committed-use purposes. Omitting it understated
  # a running workspace by $0.58/hr, about 40%.
  #
  # Spot is roughly 60% off, and there is no sustained-use discount to be had
  # either way -- accelerator machine types do not earn one.
  ###
  instance_hourly_cost = {
    # 48 vCPU x $0.020290 + 180 GiB x $0.002436 + 1 GPU x $0.583300, all Spot.
    # That sum is also exactly the published machine-type Spot rate on
    # cloud.google.com/products/compute/pricing/accelerator-optimized, so the
    # component SKUs and the bundle agree to the last digit -- which is the
    # check worth repeating if this is ever revised, because it catches a
    # missing or double-counted term immediately.
    #
    # On demand the same three are $0.053801, $0.006457 and $1.205215, giving
    # ~$4.95/hr. g4-standard-48 carries one full card; g4-standard-6 takes an
    # eighth of one, so a second shape needs its own rate rather than a scaling
    # of this one.
    "g4-standard-48" = 1.9957
  }

  # Hyperdisk Balanced capacity in Belgium, $0.088/GiB-month. Capacity only:
  # the template provisions no IOPS or throughput above the free baseline.
  # 730 hours is the month Google bills against.
  disk_monthly_cost = data.coder_parameter.disk_size.value * 0.088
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

# One option today. Kept as a parameter rather than hardcoded so coder_metadata
# reads the same way as in the gce template and a second GPU shape is one more
# option block -- the fractional g4-standard-6 among them, if a second region's
# subnet, Cloud Router, NAT and allowlist entries are ever built for it.
data "coder_parameter" "machine_type" {
  name         = "machine_type"
  display_name = "Machine type"
  description  = "g4 series, one full NVIDIA RTX PRO 6000 Blackwell. The instance is billed while running, whatever the GPU is doing -- including while it is idle"
  default      = "g4-standard-48"
  mutable      = true

  option {
    name  = "g4-standard-48 (48 vCPU, 180 GB, 96 GB VRAM)"
    value = "g4-standard-48"
  }
}

data "coder_parameter" "disk_size" {
  name         = "disk_size"
  display_name = "Boot disk size"
  description  = "GB of Hyperdisk. Survives a stop and is billed while the workspace exists, running or not"
  type         = "number"
  # The G4 floor is 40 GiB, but a CUDA image plus model weights needs materially
  # more: gemma4:31b alone is ~20 GB at Q4 and ~62 GB unquantised.
  default = "200"
  # mutable = false, as in the gce template: initialize_params.size is ForceNew,
  # so a mutable control here would offer the user a slider that wipes the disk.
  mutable = false

  validation {
    min = 100
    max = 1000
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

  # The driver can trail the agent -- the image ships it loaded, but an image
  # without one would install it on first boot and reboot -- so this has to
  # report rather than error while it is missing. An unguarded nvidia-smi would leave the metadata collector
  # showing a failure on a workspace that is merely still booting.
  metadata {
    display_name = "GPU Usage"
    key          = "gpu"
    script       = "nvidia-smi --query-gpu=utilization.gpu,memory.used --format=csv,noheader 2>/dev/null || echo 'driver not ready'"
    interval     = 10
    timeout      = 5
  }

  # The model now arrives *after* the workspace does, pulled in the background
  # by coder-gpu-demo.service. Without this the dashboard shows a healthy
  # workspace and leaves the user to guess why ollama run is slow on a fresh
  # one. The marker file is written only on a successful pull, so "downloading"
  # covers a retry as well as a first attempt.
  metadata {
    display_name = "Demo model"
    key          = "model"
    script       = "test -f /var/lib/coder-gpu-demo/model-pulled && echo 'gemma4:31b ready' || echo 'downloading (journalctl -u coder-gpu-demo)'"
    interval     = 30
    timeout      = 5
  }
}

# Deep Learning VM rather than stock Ubuntu: CUDA 12.9, driver 580, PyTorch 2.9
# with Lightning, JupyterLab, Docker and NVIDIA Docker, on Ubuntu 24.04 with
# Python 3.12. The NVIDIA driver is not in a stock Ubuntu image at all, and the
# image also ships runnable GPU material -- the Vertex AI notebooks under
# /usr/share/tutorials and the fast.ai book tutorials in the image user's home,
# which startup.sh symlinks into /home/coder.
data "google_compute_image" "gpu" {
  family  = "pytorch-2-9-cu129-ubuntu-2404-nvidia-580"
  project = "deeplearning-platform-release"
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
      # Family form, deliberately not data.google_compute_image.gpu.self_link.
      # The data source resolves the family to a *versioned* link that changes
      # every time Google publishes a new image; boot_disk is ForceNew and
      # auto_delete is on, so that diff replaces the instance and takes the
      # user's disk with it, on a plan nobody asked for. The provider's image
      # diff suppressor absorbs a moving family, but only in this form. The data
      # source stays because it still fails the plan loudly if the family goes.
      image = "deeplearning-platform-release/${data.google_compute_image.gpu.family}"
      size  = data.coder_parameter.disk_size.value
      # Hard requirement, not a performance choice: G4 instances accept no
      # Persistent Disk type at all, so the gce template's pd-balanced fails at
      # create here. Hyperdisk Balanced has a 40 GiB floor, below disk_size's.
      type = "hyperdisk-balanced"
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

  # Spot, and that is what makes this template usable at all rather than a cost
  # preference. Standard G4 capacity draws on GPUS_PER_GPU_FAMILY, which starts
  # at zero and needs an increase request that is reviewed rather than granted;
  # Spot draws on PREEMPTIBLE_NVIDIA_RTX_PRO_6000_GPUS, which a project gets a
  # non-zero default limit on. The same card, a different quota, and the second
  # one is already there.
  #
  # What it costs is certainty: Compute Engine can reclaim the instance at any
  # time, with 30 seconds of notice and none at all in practice for a workspace.
  # instance_termination_action = "STOP" is what makes that survivable here --
  # the instance is stopped rather than deleted, so the boot disk and everything
  # on it persists and the workspace restarts, which is the same shape as the
  # stop this template already models with desired_status.
  #
  # automatic_restart MUST be false: Compute Engine rejects a Spot instance that
  # asks to be restarted automatically, so the value that was right for a
  # standard instance is an apply-time error here. on_host_maintenance stays
  # TERMINATE because a GPU instance cannot live migrate either way.
  #
  # preemptible = true is REQUIRED here and is not the redundant legacy twin of
  # provisioning_model it looks like. Removing it was tried and fails the build
  # in about a second, before any capacity or quota check:
  #
  #   Error 400: Invalid value for field 'resource.scheduling.provisioningModel':
  #   'SPOT'. preemptible=false and provisioning_model=SPOT is contradicting.
  #
  # preemptible is a plain bool in the provider's schema, so an omitted field is
  # not an absent one -- it serialises as preemptible: false, and GCE rejects
  # that against SPOT rather than ignoring it. The two are set together or the
  # instance is not created. This is also the shape Google's own provider
  # documentation gives for a Spot instance.
  scheduling {
    provisioning_model          = "SPOT"
    preemptible                 = true
    automatic_restart           = false
    on_host_maintenance         = "TERMINATE"
    instance_termination_action = "STOP"
  }

  # There is no guest_accelerator block, and its absence is deliberate: on the
  # G4 series the GPU is implicit in the machine type. Attaching one is only for
  # vWS licensing, and asking for it here fails the create.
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

    # Belt-and-braces on the pinned -nvidia-580 family, which ships the driver
    # loaded: nvidia-smi answers ~12s into boot with no install and no reboot.
    # On an image without the driver this key is what makes Compute Engine
    # install it on first boot and then reboot (3-5 minutes, re-running
    # startup.sh). It costs nothing when the driver is already there.
    install-nvidia-driver = "TRUE"

    # The serial console carries the startup script's output, and is the only
    # way to debug an instance whose agent never registers. It is also where
    # startup.sh prints the nvidia-smi banner, which is what tells a working
    # GPU from a missing one on a workspace that registers either way.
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
    key   = "gpu"
    value = "NVIDIA RTX PRO 6000 Blackwell (96 GB VRAM)"
  }

  item {
    key   = "zone"
    value = var.zone
  }

  # Surfaced in the dashboard because it changes what the workspace is, not just
  # what it costs: Compute Engine can reclaim a Spot instance at any time, and a
  # user who does not know that reads the stop as a fault. Kept short because
  # these render in a narrow column -- the README carries the consequence.
  item {
    key   = "provisioning"
    value = "Spot -- reclaimable at any time"
  }

  item {
    key   = "disk size"
    value = "${data.coder_parameter.disk_size.value} GB"
  }

  # Two figures rather than one, because the second is the one that surprises
  # people: stopping the workspace stops the instance, not the disk, and
  # task nodepool:stop does not reach a VM workspace at all. Delete the
  # workspace to stop paying for it.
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
