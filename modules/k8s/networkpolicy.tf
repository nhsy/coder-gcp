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

    # The internal Gateway. Inside the VPC the Coder name resolves to this
    # address, which sits in the node subnet and so falls inside the RFC1918
    # exception above: without this rule DERP relaying, the Coder CLI and
    # anything else in a pod workspace that dials the URL would hang.
    egress {
      to {
        ip_block {
          cidr = "${var.internal_lb_ip_address}/32"
        }
      }

      ports {
        port     = "443"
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

###
# coderd ingress.
#
# Pod agents reach coderd over plain HTTP on the in-cluster Service, so the
# agent token crosses the pod network unencrypted. That is accepted for this
# lab, and this policy bounds it: selecting the coderd pods isolates them for
# ingress, so only the sources below reach port 8080. PostgreSQL and the other
# pods in the namespace are not selected and are unaffected.
#
# Dataplane V2 enforces this immediately and has no dry-run. A missing source
# shows as an UNHEALTHY gkegw1-* backend, not a log line.
###
resource "kubernetes_network_policy_v1" "coderd_ingress" {
  count = var.create ? 1 : 0

  metadata {
    name      = "coderd-ingress"
    namespace = kubernetes_namespace_v1.coder[0].metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name"     = "coder"
        "app.kubernetes.io/instance" = "coder"
      }
    }
    policy_types = ["Ingress"]

    ingress {
      # Pod agents, and in premium the external provisioners and the replica
      # mesh.
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = kubernetes_namespace_v1.workspaces[0].metadata[0].name
          }
        }
      }

      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = kubernetes_namespace_v1.coder[0].metadata[0].name
          }
        }
      }

      # Google health checks for both load balancers, and the external one's
      # GFE traffic with container-native NEGs.
      from {
        ip_block {
          cidr = "35.191.0.0/16"
        }
      }

      from {
        ip_block {
          cidr = "130.211.0.0/22"
        }
      }

      # Envoy proxies of the internal load balancer.
      dynamic "from" {
        for_each = var.proxy_subnet_cidrs

        content {
          ip_block {
            cidr = from.value
          }
        }
      }

      ports {
        port     = "8080"
        protocol = "TCP"
      }
    }

    # Managed Prometheus scraping /metrics.
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "gmp-system"
          }
        }
      }

      ports {
        port     = "2112"
        protocol = "TCP"
      }
    }
  }
}
