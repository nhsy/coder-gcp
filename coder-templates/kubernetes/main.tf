terraform {
  required_version = ">= 1.9.0"

  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0"
    }
  }
}

provider "coder" {}

provider "kubernetes" {
  # coderd runs in-cluster and reaches the API server via its service account.
  config_path = null
}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}

locals {
  # Unique per workspace. Deployment selectors are immutable and namespace-wide,
  # so a shared value would make every workspace's ReplicaSet select every other
  # workspace's pods and fight over them.
  #
  # Built from the workspace UUID rather than the owner and workspace names,
  # because both names are mutable and every use of this value is either
  # immutable or destructive to change. Renaming would give the PVC a new name,
  # so Terraform would delete the home volume and hand the user an empty one;
  # the Deployment's selector Kubernetes refuses to update at all. The UUID also
  # keeps the instance *label* inside its 63-character ceiling -- codersdk's
  # NameValid caps the owner and workspace names at 32 each, so the old join
  # could reach 71 and be rejected by the API server at apply time.
  #
  # Nothing is lost to readability: the com.coder.* labels below carry the names,
  # and the pod takes its hostname from the workspace name further down.
  #
  # Changing this scheme was a one-time destructive migration. Workspaces built
  # on an earlier version own a PVC under the old name, and metadata.name is
  # ForceNew, so their first build on this version deletes it -- and
  # coder-workspace-ssd sets reclaim_policy = "Delete" (modules/k8s/main.tf), so
  # the backing disk goes too. Silently, and with a green build. It was accepted
  # deliberately for this lab; anywhere with live work in a home volume needs the
  # PVs snapshotted or retained first.
  instance = "coder-${data.coder_workspace.me.id}"

  # The agent dials coderd's in-cluster Service rather than the access URL: a
  # pod workspace runs in the same cluster as coderd, so even the internal
  # Gateway is a hop it does not need. The rewrite covers the agent binary
  # download and the exported CODER_AGENT_URL together, since bootstrap_linux.sh
  # builds both from one ACCESS_URL. Plain HTTP, bounded by the coderd-ingress
  # NetworkPolicy (modules/k8s/networkpolicy.tf). DERP still uses the access
  # URL's hostname from the DERP map, which the private zone resolves to the
  # internal Gateway.
  #
  # Not `provider "coder" { url = ... }`, which Coder documents for this: it
  # also sets data.coder_workspace.me.access_url, and the jetbrains module
  # builds its jetbrains:// link from that, so the PyCharm button would send the
  # user's laptop to svc.cluster.local. Not a CODER_AGENT_URL env var either:
  # the bootstrap script exports it from ACCESS_URL unconditionally. The
  # replace() is a string rewrite of a generated script, so the precondition on
  # the Deployment fails the build if it ever stops matching, rather than
  # silently putting agents back on the load balancer.
  #
  # The template is pushed on its own and has no view of modules/k8s, so the
  # namespace comes in as a variable that task coder:template:push fills from
  # the Taskfile's NAMESPACE. The chart's Service is named coder and listens
  # on 80.
  agent_url         = "http://coder.${var.coder_namespace}.svc.cluster.local"
  agent_init_script = replace(coder_agent.main.init_script, trimsuffix(data.coder_workspace.me.access_url, "/"), local.agent_url)

  # Attribution, so that `kubectl get pvc -L com.coder.workspace.name` answers
  # the question the UUID no longer does. Applied to object metadata and the pod
  # template, and deliberately *not* to the Deployment's selector: a selector is
  # immutable, so anything derived from a renameable value must stay out of it.
  # Email is an annotation because "@" is not legal in a label value.
  coder_labels = {
    "com.coder.resource"       = "true"
    "com.coder.workspace.id"   = data.coder_workspace.me.id
    "com.coder.workspace.name" = data.coder_workspace.me.name
    "com.coder.user.id"        = data.coder_workspace_owner.me.id
    "com.coder.user.username"  = data.coder_workspace_owner.me.name
  }

  coder_annotations = {
    "com.coder.user.email" = data.coder_workspace_owner.me.email
  }
}

variable "namespace" {
  description = "Namespace workspace pods are created in"
  type        = string
  default     = "coder-workspaces"
}

# Where coderd's Service lives, for the in-cluster agent URL above. Must match
# var.namespace in modules/k8s; otherwise agents dial a Service that does not
# exist, and the precondition cannot tell, since the rewrite itself succeeds.
variable "coder_namespace" {
  description = "Namespace coderd runs in; pod agents connect to its in-cluster Service"
  type        = string
  default     = "coder"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$", var.coder_namespace))
    error_message = "coder_namespace must be a valid Kubernetes namespace name (RFC 1123 label)."
  }
}

# Required, with no default, for the same reason subnetwork and service_account
# are required in the GCE template: the registry name carries the deployment's
# random suffix. A default would also have to be a rolling tag like
# :ubuntu, which the IfNotPresent policy below turns into per-node caching --
# so a hand-run `coder templates push` that forgot the variable would leave
# workspaces running whichever image their node happened to have. Failing the
# push is better than that. task coder:template:push supplies it.
variable "image" {
  description = "Workspace container image, as a pinned tag in this deployment's Artifact Registry. Mirror one with task image:mirror"
  type        = string

  validation {
    condition     = can(regex(":", var.image)) && !endswith(var.image, ":latest")
    error_message = "The image must carry an explicit, non-latest tag: it is pulled IfNotPresent, so a rolling tag would be cached per node."
  }
}

# The GKE Sandbox runtime the workspaces pool runs, filled by
# task coder:template:push from the workspace_runtime_class output so the two
# cannot drift. A mismatch fails quietly either way: a gvisor pod with no gVisor
# node, or a runc pod without the sandbox toleration, sits Pending while
# wait_for_rollout = false reports the build green.
#
# Required, with no default, for the reason image is: a default would have to
# guess the pool's runtime. That only protects the first push, though: coderd
# carries a variable's value forward from the previous version when a push
# omits it, so a later hand-run `coder templates push` without it reuses the
# old runtime and can ship the quiet mismatch above. Push through
# task coder:template:push, which always passes it. "runc" rather than an
# empty string, so an omitted value and a deliberate runc choice cannot look
# alike.
variable "runtime_class" {
  description = "Runtime for workspace pods: \"gvisor\" when the workspaces pool is sandboxed, \"runc\" otherwise. task coder:template:push supplies it"
  type        = string

  validation {
    condition     = contains(["gvisor", "runc"], var.runtime_class)
    error_message = "runtime_class must be \"gvisor\" or \"runc\"."
  }
}

data "coder_parameter" "cpu" {
  name         = "cpu"
  display_name = "CPU"
  description  = "Cores"

  # 2, not 4. Requests are half the chosen CPU below, so this asks the scheduler
  # for 1000m and the pod may still burst to 2 -- CPU is compressible, so the
  # limit throttles rather than kills.
  #
  # CPU, not memory, is what caps workspace density here. Two 4-core pods would
  # request 4000m against the ~3431m an e2-standard-4 has left after GKE's
  # DaemonSets, so a node took exactly one workspace and the pool's max_count = 3
  # capped the whole deployment at three. At 2 cores and 4 GB three fit per node,
  # which is nine. Users who want JetBrains' comfortable floor for a remote
  # backend can still pick 4 cores and 8 GB; it just costs a node to itself.
  default = "2"
  mutable = true

  option {
    name  = "2 cores"
    value = "2"
  }

  option {
    name  = "4 cores"
    value = "4"
  }
}

data "coder_parameter" "memory" {
  name         = "memory"
  display_name = "Memory"
  description  = "GB of RAM"

  # 4, not 8. Memory request equals the limit, so this reserves exactly what it
  # says. At 8 a single pod took 8.88 GiB of a workspace node's 12.96 GiB of
  # allocatable memory, so one pod filled a node and the pool's max_count = 3
  # meant three concurrent workspaces for the whole deployment. At 4 two fit per
  # node on memory. The PyCharm backend is the hungry part, so anyone doing
  # heavy remote development should raise it -- that is why 8 stays an option.
  default = "4"
  mutable = true

  option {
    name  = "4 GB"
    value = "4"
  }

  option {
    name  = "8 GB"
    value = "8"
  }
}

data "coder_parameter" "home_disk_size" {
  name         = "home_disk_size"
  display_name = "Home volume size"
  description  = "GB of persistent storage for /home/coder"
  type         = "number"
  default      = "20"
  mutable      = false

  validation {
    min = 10
    max = 100
  }
}

resource "coder_agent" "main" {
  os   = "linux"
  arch = "amd64"

  # No dir. The provider deprecated it, and it defaults to $HOME -- which is
  # already /home/coder in this image, so setting it only bought a warning. The
  # GCE template omits it for the same reason.

  # No web terminal under gVisor: it freezes after drawing the prompt. The
  # agent writes every browser message's data to the pty, so a resize-only
  # message is a zero-byte write to the pty master. Linux returns 0 and gVisor
  # blocks for good, wedging the input loop. SSH and the IDEs never send one.
  display_apps {
    web_terminal = var.runtime_class != "gvisor"
  }

  startup_script = <<-EOT
    set -e
    # Code lives in git: the home volume is convenience, not durable storage.

    # TERM fallback. Ghostty advertises xterm-ghostty and kitty xterm-kitty,
    # neither of which this image carries a terminfo entry for, and `coder ssh`
    # passes the client's TERM straight through to the remote pty -- so tput,
    # clear, less and anything curses-based break on an otherwise healthy
    # workspace. The guard is written into the shell rc rather than exported
    # here: this script runs once, in its own process, while TERM is set per
    # session by the SSH pty request. It replaces only a TERM with no terminfo
    # entry, so a valid one -- iTerm, Terminal.app, VS Code, the Coder web
    # terminal -- is left alone. /home/coder persists across restarts, so
    # the marker grep is what stops every start appending another copy.
    if ! grep -q coder-term-fallback "$HOME/.bashrc" 2>/dev/null; then
      cat >>"$HOME/.bashrc" <<'RC'

    # coder-term-fallback -- see the template's startup_script.
    if ! infocmp "$TERM" >/dev/null 2>&1; then export TERM=xterm-256color; fi
    RC
    fi

    # ...and a .profile to source it from, which this template needs and the gce
    # ones do not. ssh and the web terminal both start a LOGIN shell, and a login
    # shell reads .profile, .bash_profile or .bash_login -- never .bashrc. On the
    # VMs useradd --create-home copies /etc/skel, whose .profile sources .bashrc,
    # so the guard above is reached. Here the home PVC is mounted over the
    # image's /home/coder and hides that skel copy, so a fresh workspace has no
    # .profile at all and a login shell reads nothing: the guard is installed
    # correctly and never runs. That is why htop failed under Ghostty on a pod
    # while the same fix worked on a VM.
    #
    # Written only when absent, so a user's own .profile is never overwritten,
    # and it fixes every later .bashrc customisation too rather than just TERM.
    if [ ! -f "$HOME/.profile" ]; then
      cat >"$HOME/.profile" <<'P'
    # Sourced by login shells. The home volume is mounted over the image's
    # /home/coder and hides the /etc/skel copy, so without this a login shell
    # reads nothing at all -- see the template's startup_script.
    [ -n "$BASH_VERSION" ] && [ -f "$HOME/.bashrc" ] && . "$HOME/.bashrc"
    P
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

  # home_disk_size is fixed at create time, so a full volume is the likeliest
  # way for a workspace to stop working. Without this it is invisible until the
  # IDE backend starts failing to write.
  metadata {
    display_name = "Home Disk"
    key          = "disk"
    script       = "coder stat disk --path /home/coder"
    interval     = 60
    timeout      = 1
  }
}

# PyCharm, published as a button on the workspace page that hands off to
# JetBrains Toolbox locally; Toolbox then installs the IDE backend into this pod
# over Coder's own tunnel. Nothing is exposed inbound, so the namespace's
# default-deny-ingress policy is untouched, and the ~1-2 GB backend download
# lands under /home/coder and persists on the home volume across restarts.
#
# PY is PyCharm Professional. Community cannot act as a remote backend at all --
# JetBrains restrict remote development to the Professional tier -- so this
# button needs a JetBrains licence to be useful. Users also need Toolbox 2.7+.
#
# count matches the deployment below: without it the module's resources outlive
# a stopped workspace.
module "jetbrains" {
  count    = data.coder_workspace.me.start_count
  source   = "registry.coder.com/coder/jetbrains/coder"
  version  = "1.4.0"
  agent_id = coder_agent.main.id
  folder   = "/home/coder"
  default  = ["PY"]
}

resource "kubernetes_persistent_volume_claim_v1" "home" {
  metadata {
    name      = "${local.instance}-home"
    namespace = var.namespace

    labels = merge(local.coder_labels, {
      "app.kubernetes.io/name"     = "coder-pvc"
      "app.kubernetes.io/instance" = local.instance
    })

    annotations = local.coder_annotations
  }

  wait_until_bound = false

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "coder-workspace-ssd"

    resources {
      requests = {
        storage = "${data.coder_parameter.home_disk_size.value}Gi"
      }
    }
  }
}

# Parity with the GCE template, which surfaces the same three on the workspace
# page. home_disk_size in particular is fixed at create time and otherwise
# appears nowhere the user can see it.
resource "coder_metadata" "workspace" {
  count       = data.coder_workspace.me.start_count
  resource_id = kubernetes_deployment_v1.workspace[0].id

  item {
    key   = "CPU"
    value = "${data.coder_parameter.cpu.value} cores"
  }

  item {
    key   = "memory"
    value = "${data.coder_parameter.memory.value} GB"
  }

  item {
    key   = "home volume"
    value = "${data.coder_parameter.home_disk_size.value} GB"
  }
}

resource "kubernetes_deployment_v1" "workspace" {
  # Scale to zero when the workspace is stopped -- this is what makes the
  # workspace node pool return to zero and stop costing money.
  count = data.coder_workspace.me.start_count

  wait_for_rollout = false

  lifecycle {
    precondition {
      condition     = strcontains(local.agent_init_script, local.agent_url)
      error_message = "The agent init script no longer contains the access URL, so the in-cluster agent URL rewrite did not apply. Check the coder provider's bootstrap script format."
    }
  }

  metadata {
    name        = local.instance
    namespace   = var.namespace
    labels      = merge(local.coder_labels, { "app.kubernetes.io/name" = "coder-workspace" })
    annotations = local.coder_annotations
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app.kubernetes.io/instance" = local.instance
      }
    }

    # Recreate, not the default RollingUpdate. cpu and memory are both mutable,
    # so changing either updates the pod template of a running workspace -- and
    # a rolling update starts the replacement before terminating the original,
    # which cannot mount a ReadWriteOnce volume the outgoing pod still holds on
    # another node. It fails as a Multi-Attach error and never converges, while
    # wait_for_rollout = false lets Terraform report success over the top of it.
    strategy {
      type = "Recreate"
    }

    template {
      metadata {
        labels = merge(local.coder_labels, {
          "app.kubernetes.io/name"     = "coder-workspace"
          "app.kubernetes.io/instance" = local.instance
        })

        annotations = local.coder_annotations
      }

      spec {
        # Without this the pod would take its name from the Deployment, and the
        # shell prompt inside the workspace would read as a UUID. Safe as a DNS
        # label: codersdk caps workspace names at 32 alphanumeric-with-hyphens.
        hostname = data.coder_workspace.me.name

        # Workspaces run untrusted developer code, and nothing in one needs to
        # talk to the Kubernetes API. Left at its default of true, every
        # container would carry a mountable API credential -- the same class of
        # reachable-credential hole that the NetworkPolicy blackholing
        # 169.254.169.254 exists to close for the node metadata server.
        automount_service_account_token = false

        # gVisor, when the pool is sandboxed. GKE adds the matching toleration
        # and node affinity to a pod that names the RuntimeClass, so the
        # selector and toleration below need nothing extra for it.
        runtime_class_name = var.runtime_class != "runc" ? var.runtime_class : null

        # Targets the autoscaling workspace pool, never the control pool.
        node_selector = {
          "coder.com/pool" = "workspace"
        }

        toleration {
          key      = "workload"
          operator = "Equal"
          value    = "workspace"
          effect   = "NoSchedule"
        }

        # Spread rather than pack: trades a little cost for markedly better
        # noisy-neighbour behaviour.
        affinity {
          pod_anti_affinity {
            preferred_during_scheduling_ignored_during_execution {
              weight = 1

              pod_affinity_term {
                topology_key = "kubernetes.io/hostname"

                label_selector {
                  match_expressions {
                    key      = "app.kubernetes.io/name"
                    operator = "In"
                    values   = ["coder-workspace"]
                  }
                }
              }
            }
          }
        }

        security_context {
          run_as_user     = 1000
          fs_group        = 1000
          run_as_non_root = true
        }

        container {
          name  = "dev"
          image = var.image

          # IfNotPresent, not Always. Always re-pulls on every workspace start,
          # and those pulls leave through Cloud NAT -- so the whole cluster
          # presents one source address to Docker Hub and shares its anonymous
          # limit of 100 pulls per six hours, the same shared-address problem
          # the Cloud Armor rate limit ran into. It also adds the pull to every
          # cold start on a pool that scales to zero. Safe because the image is
          # passed as a pinned tag; a mutable tag would now be cached per node.
          image_pull_policy = "IfNotPresent"
          command           = ["sh", "-c", local.agent_init_script]

          env {
            name  = "CODER_AGENT_TOKEN"
            value = coder_agent.main.token
          }

          # Memory request equals its limit: memory is incompressible, so
          # overcommitting it means the kubelet OOM-kills a workspace that is
          # within its own limit. CPU is compressible, so it is requested at
          # half the limit and allowed to burst.
          #
          # This also makes the scheduler pack by numbers that reflect real
          # consumption. Requesting 250m/1Gi against a 4 CPU / 8 GiB limit let
          # it place workspaces a node could never actually serve.
          resources {
            requests = {
              "cpu"    = "${tonumber(data.coder_parameter.cpu.value) * 500}m"
              "memory" = "${data.coder_parameter.memory.value}Gi"
            }
            limits = {
              "cpu"    = data.coder_parameter.cpu.value
              "memory" = "${data.coder_parameter.memory.value}Gi"
            }
          }

          volume_mount {
            mount_path = "/home/coder"
            name       = "home"
            read_only  = false
          }
        }

        volume {
          name = "home"

          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.home.metadata[0].name
            read_only  = false
          }
        }
      }
    }
  }
}
