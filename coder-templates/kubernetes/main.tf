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
  instance = "coder-${lower(data.coder_workspace_owner.me.name)}-${lower(data.coder_workspace.me.name)}"
}

variable "namespace" {
  description = "Namespace workspace pods are created in"
  type        = string
  default     = "coder-workspaces"
}

data "coder_parameter" "cpu" {
  name         = "cpu"
  display_name = "CPU"
  description  = "Cores"

  # 4, not 2: the PyCharm backend runs inside this pod and JetBrains put 4
  # cores / 8 GB at the comfortable floor for remote development. Requests are
  # half the chosen CPU below, so this asks the scheduler for 2.
  default = "4"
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

  # The IDE backend is the memory-hungry part; 4 GB leaves very little for the
  # code being worked on. Memory request equals the limit, so this reserves 8.
  default = "8"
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
  dir  = "/home/coder"

  startup_script = <<-EOT
    set -e
    # Code lives in git: the home volume is convenience, not durable storage.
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

    labels = {
      "app.kubernetes.io/name"     = "coder-pvc"
      "app.kubernetes.io/instance" = local.instance
    }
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

resource "kubernetes_deployment_v1" "workspace" {
  # Scale to zero when the workspace is stopped -- this is what makes the
  # workspace node pool return to zero and stop costing money.
  count = data.coder_workspace.me.start_count

  wait_for_rollout = false

  metadata {
    name      = local.instance
    namespace = var.namespace
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        "app.kubernetes.io/instance" = local.instance
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"     = "coder-workspace"
          "app.kubernetes.io/instance" = local.instance
        }
      }

      spec {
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
          name              = "dev"
          image             = "codercom/enterprise-base:ubuntu"
          image_pull_policy = "Always"
          command           = ["sh", "-c", coder_agent.main.init_script]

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
