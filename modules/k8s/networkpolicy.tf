###
# Workspace network policy (Phase 7 hardening).
#
# Workspaces require no inbound ports at all -- the agent dials out to coderd.
# Default-deny ingress therefore costs nothing and removes workspace-to-
# workspace reachability, which is the main lateral movement path in a shared
# development cluster.
###
resource "kubernetes_network_policy_v1" "workspace_default_deny" {
  count = var.create ? 1 : 0

  metadata {
    name      = "default-deny-ingress"
    namespace = kubernetes_namespace_v1.workspaces[0].metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress"]
  }
}

###
# Egress is permitted broadly -- developers legitimately reach git forges and
# package registries -- with the metadata server carved out. Without that
# exclusion a workspace can mint tokens for the node service account and
# bypass Workload Identity entirely.
###
resource "kubernetes_network_policy_v1" "workspace_egress" {
  count = var.create ? 1 : 0

  metadata {
    name      = "workspace-egress"
    namespace = kubernetes_namespace_v1.workspaces[0].metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Egress"]

    egress {
      to {
        ip_block {
          cidr = "0.0.0.0/0"
          except = [
            "169.254.169.254/32", # GCE metadata server
            "10.0.0.0/8",
            "172.16.0.0/12",
            "192.168.0.0/16",
          ]
        }
      }
    }

    # Cluster DNS.
    egress {
      to {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "kube-system"
          }
        }
      }

      ports {
        port     = "53"
        protocol = "UDP"
      }

      ports {
        port     = "53"
        protocol = "TCP"
      }
    }

    # The agent's connection back to the control plane.
    egress {
      to {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = var.namespace
          }
        }
      }
    }
  }
}
