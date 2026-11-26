variable "project" {
  description = "Project ID to deploy into"
  type        = string
}

variable "region" {
  description = "The region to deploy to"
  type        = string

  # No default, deliberately, which makes it the third required variable
  # alongside project and dns_domain. The Taskfile reads region out of the
  # tfvars with awk to pass to gcloud and to the workspace template pushes, and
  # a default here would let the file omit it -- leaving those tasks with an
  # empty region while terraform itself planned perfectly well. Required in both
  # places or neither; this is the half terraform can enforce.
}

variable "dns_domain" {
  description = "Public DNS zone created by this stack, and the FQDN Coder is served on. Workspace apps are served from the wildcard beneath it"
  type        = string
}

# Read two ways, deliberately. task coder:init pulls them out of the tfvars
# file with awk, the same way PROJECT and DOMAIN are read, so the bootstrap
# works after a targeted apply when outputs do not exist yet. modules/prereqs
# also writes them into Secret Manager, which is what makes the owner identity
# recoverable without the repository.
variable "coder_admin_email" {
  description = "Email address of the initial Coder owner account, created by task coder:init"
  type        = string
  default     = ""
}

variable "coder_admin_username" {
  description = "Username of the initial Coder owner account. Lowercase alphanumerics and hyphens only"
  type        = string
  default     = "admin"
}

variable "gke_cluster_name" {
  description = "Base name of the GKE cluster; a unique suffix is appended"
  type        = string
  default     = "coder"
}

variable "gke_subnet_cidr" {
  description = "Primary CIDR range for the GKE node subnet"
  type        = string
  default     = "10.64.0.0/22"
}

variable "gke_pods_cidr" {
  description = "Secondary CIDR range for GKE pods. Sized for workspace density"
  type        = string
  default     = "10.80.0.0/17"
}

variable "workspace_subnet_cidr" {
  description = "Primary CIDR range for the GCE workspace subnet. Sized for VM workspaces, which take one address each"
  type        = string
  default     = "10.68.0.0/22"
}

variable "gke_services_cidr" {
  description = "Secondary CIDR range for GKE services"
  type        = string
  default     = "10.65.0.0/22"
}

variable "proxy_subnet_cidr" {
  description = "CIDR range for the REGIONAL_MANAGED_PROXY subnet used by the regional internal Application Load Balancer behind the internal Gateway"
  type        = string
  default     = "10.66.0.0/23"
}

variable "master_ipv4_cidr_block" {
  description = "CIDR range for the private GKE control plane endpoint"
  type        = string
  default     = "172.16.0.32/28"
}

variable "nat_ip_count" {
  description = "Number of static external IPs reserved for Cloud NAT. Raise if NAT port exhaustion appears in logs"
  type        = number
  default     = 2
}

variable "gke_authorized_networks" {
  description = "Additional CIDRs permitted to reach the GKE control plane, on top of the operator IP and the Cloud NAT addresses"
  type        = list(string)
  default     = []
}

variable "coder_client_cidrs" {
  description = "Additional CIDRs permitted through Cloud Armor to reach Coder, on top of the operator IP"
  type        = list(string)
  default     = []
}

variable "management_ip_override" {
  description = "Pin the operator CIDR instead of looking it up over HTTP. Avoids plan churn when moving between networks"
  type        = string
  default     = null
}

variable "node_pools" {
  description = "GKE node pools. node_count is per zone; set node_count for a static pool or min_count/max_count for an autoscaling one, never both"
  type = map(object({
    machine_type   = string
    node_count     = optional(number)
    min_count      = optional(number)
    max_count      = optional(number)
    disk_size_gb   = optional(number, 50)
    disk_type      = optional(string, "pd-balanced")
    node_locations = optional(list(string))

    # Pin the pool to one zone, chosen from data.google_compute_zones rather
    # than named here. Set node_locations directly to choose the zone yourself.
    single_zone = optional(bool, false)
    max_pods    = optional(number, 32)
    spot        = optional(bool, false)
    labels      = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])

    # GKE Sandbox runtime for the pool: null for runc, or "gvisor". Immutable
    # on the node pool, so changing it replaces the pool. Lowercase because it
    # is also the RuntimeClass name pods ask for.
    sandbox = optional(string)
  }))

  # Found by this key, not by label: the workspace_runtime_class output the
  # template push reads and the pool task internal:check describes both name it.
  # A rename would leave the template on runc while the nodes stay sandboxed.
  validation {
    condition     = contains(keys(var.node_pools), "workspaces")
    error_message = "node_pools must keep a pool named \"workspaces\": the template push and task internal:check look it up by that name."
  }

  validation {
    condition     = alltrue([for pool in values(var.node_pools) : pool.sandbox == null || pool.sandbox == "gvisor"])
    error_message = "A node pool's sandbox must be null or \"gvisor\"."
  }

  # GKE requires one unsandboxed pool with a node, and its managed addons only
  # tolerate their own taints -- a sandbox taint on control would leave
  # kube-dns, metrics-server and coderd itself with nowhere to schedule. The key
  # is required too: coderd's nodeSelector names it, and a renamed pool would
  # otherwise slip past the sandbox check.
  validation {
    condition     = try(var.node_pools["control"].sandbox == null, false)
    error_message = "node_pools must keep an unsandboxed pool named \"control\": coderd is placed on it by name, and it hosts the GKE managed addons."
  }

  # Demo lab sizing. node_count is per zone on a regional cluster, so the control
  # pool below is three nodes -- one in each zone. Set node_locations to a single
  # zone to collapse it to one node and drop idle cost to roughly a third.
  default = {
    # Deliberately untainted. Both pools carrying a taint leaves the GKE managed
    # addons -- kube-dns, metrics-server, konnectivity-agent, l7-default-backend --
    # unschedulable, because they only tolerate CriticalAddonsOnly and
    # components.gke.io/gke-managed-components. remove_default_node_pool deletes
    # the one untainted pool they would otherwise land on, so control has to host
    # them. coderd and postgres are still pinned here by the coder.com/pool
    # nodeSelector, which is what actually places them; the taint was only ever
    # belt-and-braces.
    control = {
      # e2-standard-4, not -2. GKE's managed addons all land here (see above), and
      # on a 2-core node they leave under 250m free -- less than PostgreSQL asks
      # for. Because the database's PVC pins it to one zone, it only takes both
      # kube-dns replicas landing on that zone's node for PostgreSQL to go
      # Pending, coderd to fail readiness, and the load balancer to answer every
      # request with 503 "unconditional drop overload".
      machine_type = "e2-standard-4"
      node_count   = 1
      disk_size_gb = 100
      labels       = { "coder.com/pool" = "control" }
    }

    workspaces = {
      # e2-standard-4, not -2: the workspace template offers up to 4 CPU / 8 GiB
      # as pod limits, which a 2-core / 8 GiB node cannot honour -- ~1.7 vCPU and
      # ~5.5 GiB remain after GKE reservations and DaemonSets.
      machine_type = "e2-standard-4"

      # One warm node, so the first workspace of the day skips the ~85s node boot
      # and the ~23s pull of codercom/enterprise-base. A second concurrent
      # workspace still pays it, since the pool has to grow again to host it.
      #
      # min_count and max_count are PER ZONE, exactly as node_count is. Without
      # node_locations this pool spans all three, so min_count = 1 would mean
      # three idle e2-standard-4s rather than one -- roughly $300 a month against
      # $100. Pinning the pool to one zone is what makes the warm node singular.
      #
      # Pinning is right on its own merits. coder-workspace-ssd binds
      # WaitForFirstConsumer, so each home volume is created in whichever zone the
      # pod first landed in and is stuck there. Across a multi-zone pool a
      # restarted workspace can have its node scaled up in the wrong zone and sit
      # unschedulable against its own disk. One zone removes that class of
      # failure; the cost is that a zone outage takes the workspaces with it.
      #
      # The zone itself comes from data.google_compute_zones, not from here, so
      # changing var.region does not leave a stale zone name behind. Set
      # node_locations instead to choose a specific one.
      single_zone = true
      min_count   = 1
      max_count   = 3

      disk_size_gb = 100
      max_pods     = 32
      labels       = { "coder.com/pool" = "workspace" }
      taints       = [{ key = "workload", value = "workspace", effect = "NO_SCHEDULE" }]

      # Workspaces run untrusted developer code, so gVisor puts a userspace
      # kernel between it and the node's. GKE adds its own
      # sandbox.gke.io/runtime=gvisor taint and label; the template asks for
      # runtimeClassName gvisor, which tolerates both. Measured on this machine
      # type: all four vCPUs stay usable, and small-file I/O on the home volume
      # is roughly 3x slower -- heavy builds belong on the VM templates.
      sandbox = "gvisor"
    }
  }
}

variable "coder_chart_version" {
  description = "Version of the Coder Helm chart"
  type        = string
  default     = "2.38.7"
}

variable "coder_edition" {
  description = "Coder edition this deployment is licensed for. Drives the coderd replica count, because running more than one replica usefully depends on licensed coordination"
  type        = string

  # It also picks the Cloud SQL machine type, one layer down: three replicas put
  # three times the provisioner load on the database, so the tier follows the
  # edition through cloudsql_tier_by_edition. The two pairings are overridable
  # independently -- coder_replicas for the count, cloudsql_tier for the machine
  # type -- and both are null by default so the edition decides unless told
  # otherwise.
  default = "community"

  validation {
    condition     = contains(["community", "premium"], var.coder_edition)
    error_message = "coder_edition must be \"community\" or \"premium\"."
  }

}

# Declared for its validation alone: nothing in Terraform consumes the licence,
# and as an ephemeral variable it is never recorded in state or a plan file.
# task coder:license reads it straight from environments/dev.tfvars and applies
# it through Coder's API -- coderd has no environment variable or Helm value
# that loads a licence, so neither chart needs it.
#
# Unused by design, which tflint reports: a validation's reference to its own
# variable does not count as a use.
# tflint-ignore: terraform_unused_declarations
variable "coder_license" {
  description = "Coder Premium licence (JWT), set in the gitignored environments/dev.tfvars. Required when coder_edition is premium. Applied by task coder:license, never by Terraform"
  type        = string
  ephemeral   = true
  default     = null

  # Premium moves every build to external provisioners and sets coderd's
  # in-process count to zero, so an unlicensed premium deployment queues every
  # build forever. Fail at plan instead, naming the input that is missing.
  #
  # On this variable rather than on coder_edition: a validation that reads an
  # ephemeral value is only honoured on the ephemeral variable itself.
  validation {
    condition     = var.coder_edition != "premium" || trimspace(var.coder_license == null ? "" : var.coder_license) != ""
    error_message = "coder_edition = \"premium\" needs coder_license set in environments/dev.tfvars."
  }
}

# The edition-to-replica pairing, as data rather than as a conditional -- the
# same shape as cloudsql_tier_by_edition, and for the same reason: a new
# edition is a map entry, not another branch in main.tf.
variable "coder_replicas_by_edition" {
  description = "coderd replica count per Coder edition. Community runs one because extra replicas cannot coordinate without a licence; premium runs three, Coder's validated-architecture floor"
  type        = map(number)

  default = {
    community = 1
    premium   = 3
  }

  # Every edition var.coder_edition accepts has to resolve to a count, or the
  # lookup in main.tf fails at plan with a bare index error rather than naming
  # the gap.
  validation {
    condition     = length(setsubtract(["community", "premium"], keys(var.coder_replicas_by_edition))) == 0
    error_message = "coder_replicas_by_edition must have a key for every edition coder_edition accepts: \"community\" and \"premium\"."
  }
}

variable "coder_replicas" {
  description = "Override for the coderd replica count. Leave null to take the value coder_replicas_by_edition holds for the selected coder_edition, which is the intended path"
  type        = number
  default     = null
}

# Premium only. Merged into node_pools by local.node_pools in main.tf, so the
# pool gets its own node service account the same way every other pool does and
# community renders exactly the pools it always has. Same object type as
# node_pools so the two maps merge.
variable "provisioner_node_pool" {
  description = "The dedicated pool external provisioners run on in premium. Tainted so nothing else lands there, and selected by the coder.com/pool label"
  type = map(object({
    machine_type   = string
    node_count     = optional(number)
    min_count      = optional(number)
    max_count      = optional(number)
    disk_size_gb   = optional(number, 50)
    disk_type      = optional(string, "pd-balanced")
    node_locations = optional(list(string))
    single_zone    = optional(bool, false)
    max_pods       = optional(number, 32)
    spot           = optional(bool, false)
    labels         = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
    sandbox = optional(string)
  }))

  # Present only so the type matches node_pools for the merge. The provisioner
  # chart sets no runtimeClassName, so its pods would not tolerate the sandbox
  # taint and would sit Pending on a sandboxed pool.
  validation {
    condition     = alltrue([for pool in values(var.provisioner_node_pool) : pool.sandbox == null])
    error_message = "The provisioner pool must not be sandboxed: the provisioner chart sets no runtimeClassName, so its pods would never schedule."
  }

  default = {
    provisioner = {
      # Provisioner pods are 1000m / 1Gi each and pack onto as few nodes as
      # fit them; max_count bounds how far the pool can grow.
      machine_type = "e2-standard-4"

      # Per zone, as everywhere else. min_count = 0 is a floor rather than an
      # idle state: the provisioner Deployment runs continuously, polling for
      # jobs, so its pods keep their nodes up whenever the release exists.
      min_count = 0
      max_count = 1

      # Coder's sizing guidance notes provisioners benefit from SSDs: every
      # build runs terraform init and writes provider plugins to local disk.
      disk_type = "pd-ssd"

      labels = { "coder.com/pool" = "provisioner" }
      taints = [{ key = "workload", value = "provisioner", effect = "NO_SCHEDULE" }]
    }
  }
}

variable "provisioner_replicas" {
  description = "External provisioner pods in premium. Each runs one build at a time, so this is the number of concurrent builds"
  type        = number
  default     = 3

  validation {
    condition     = var.provisioner_replicas >= 1
    error_message = "provisioner_replicas must be at least 1, or every premium build queues."
  }
}

variable "provisioner_resources" {
  description = "CPU and memory for each external provisioner pod. Same shape as coder_resources; memory is one value because request must equal limit for it"
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })

  # The reference architecture's figure. Unlike coderd, a provisioner pod runs
  # exactly one terraform process at a time, so there is no burst to reserve
  # headroom for. 1Gi is a floor: a template with heavy providers can need more.
  default = {
    cpu_request = "1000m"
    cpu_limit   = "1000m"
    memory      = "1Gi"
  }
}

variable "coder_resources" {
  description = "CPU and memory for coderd. CPU requests a floor and may burst to its limit; memory is a single value because request must equal limit for it. Sized for the lab machine type, not the reference architecture"
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })
  default = {
    # CPU is requested and limited separately because coderd's load is bursty,
    # not sustained. CODER_PROVISIONER_DAEMONS forks a terraform process per
    # concurrent build *into coderd's own cgroup*, so a single figure has to be
    # either a reservation that sits idle between builds or a ceiling that
    # throttles during them. At 500m for both, coderd was throttled in 48.6% of
    # scheduling periods -- which is what made template pushes and workspace
    # builds slow.
    cpu_request = "500m"
    cpu_limit   = "2000m"

    # One value, deliberately: memory is incompressible, so a pod over its
    # request can be OOM-killed while inside its own limit. Equal request and
    # limit is the only safe shape, and making that impossible to get wrong is
    # worth more than the flexibility. 4Gi, not 2Gi: peak was 1.37Gi under light
    # load with one workspace -- 68% of the old limit -- and three concurrent
    # provisioner terraform processes are what close that gap. The control nodes
    # have the headroom, and an OOM here takes the control plane down rather
    # than merely slowing it.
    memory = "4Gi"
  }
}

variable "postgres_resources" {
  description = "CPU and memory for the in-cluster PostgreSQL. Same shape as coder_resources: CPU requests a floor and may burst to its limit, memory is a single value because request must equal limit for it"
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })
  default = {
    # Same reasoning as coderd, one layer down. PostgreSQL idles at roughly 40m
    # and then absorbs a burst of queries whenever coderd runs a build, so a
    # single figure throttled it in 14% of scheduling periods -- latency handed
    # straight back to the thing that was already the slowest part. Raising only
    # the limit costs no reservation, so the scheduler still packs by 250m.
    cpu_request = "250m"
    cpu_limit   = "1000m"

    # One value for the same reason as coderd: memory is incompressible, so a
    # pod over its request can be OOM-killed while inside its own limit, and the
    # type should make that unrepresentable. 1Gi is generous -- peak is under
    # 100Mi -- but the headroom is free on an e2-standard-4 and this is the one
    # stateful component in the deployment.
    memory = "1Gi"
  }
}

variable "cloudsql_proxy_resources" {
  description = "CPU and memory for the Cloud SQL Auth Proxy sidecar. Same shape as coder_resources: CPU requests a floor and may burst to its limit, memory is a single value because request must equal limit for it"
  type = object({
    cpu_request = string
    cpu_limit   = string
    memory      = string
  })
  default = {
    # The proxy is a TCP relay, not a workload: it idles at a few millicores and
    # spikes only while opening connections. The floor is small and the ceiling
    # is not, for the same reason it is not on coderd -- a throttled proxy is
    # latency on every query coderd makes.
    cpu_request = "100m"
    cpu_limit   = "500m"

    # One value, for the reason coderd and PostgreSQL carry one: memory is
    # incompressible, so a container over its request can be OOM-killed while
    # inside its own limit. That matters more here than anywhere else in the
    # pod. The proxy is a native sidecar, so it shares coderd's lifecycle and
    # its eviction ranking -- and it is coderd's only route to its data, so
    # killing it to reclaim memory takes the control plane down with it.
    memory = "256Mi"
  }
}

variable "postgres_chart_version" {
  description = "Version of the Bitnami PostgreSQL Helm chart. 15.5.38 ships PostgreSQL 16.4.0, matching the architecture's PG16 baseline and the pinned legacy image tag"
  type        = string
  default     = "15.5.38"
}

variable "postgres_storage_size" {
  description = "Size of the PostgreSQL persistent volume"
  type        = string
  default     = "20Gi"
}

variable "cloud_armour_enabled" {
  description = "Front the load balancer with a Cloud Armor policy"
  type        = bool
  default     = true
}

variable "deletion_protection" {
  description = "Block accidental deletion of the GKE cluster"
  type        = bool
  default     = false
}

###
# Database. in-cluster runs PostgreSQL as a Helm release on the control pool;
# cloudsql runs a private-IP Cloud SQL instance reached through an Auth Proxy
# sidecar in the coderd pod. Both modes deliver the connection URL through the
# same coder-db-url Kubernetes secret, so coderd is unaware of the difference.
#
# Data does not migrate between the modes in either direction. Switching an
# existing deployment starts from an empty database.
###
variable "database_mode" {
  description = "Where the Coder database lives. in-cluster is a Helm-released PostgreSQL; cloudsql is a private-IP Cloud SQL instance"
  type        = string
  default     = "in-cluster"

  validation {
    condition     = contains(["in-cluster", "cloudsql"], var.database_mode)
    error_message = "database_mode must be one of: in-cluster, cloudsql."
  }
}

variable "cloudsql_database_version" {
  description = "PostgreSQL major version for the Cloud SQL instance. Matches the version the in-cluster chart runs"
  type        = string
  default     = "POSTGRES_16"
}

# PostgreSQL 16 and later default to ENTERPRISE_PLUS, which accepts only the
# db-perf-optimized-N-* machine types -- so the lab's db-custom-* tier needs
# ENTERPRISE stated explicitly or the instance fails to create.
variable "cloudsql_edition" {
  description = "Cloud SQL edition. ENTERPRISE is required for shared-core and db-custom-* tiers"
  type        = string
  default     = "ENTERPRISE"
}

# The edition-to-tier pairing, as data rather than as a conditional. Adding an
# edition is a change to this map and to var.coder_edition's validation, not to
# the expression in main.tf that reads it -- the same reason node_pools is one
# map variable rather than a set of per-pool arguments.
variable "cloudsql_tier_by_edition" {
  description = "Cloud SQL machine type per Coder edition. Community runs one coderd replica and can sit on a burstable shared core; premium runs three, and three times the provisioner load wants a dedicated one"
  type        = map(string)

  default = {
    community = "db-g1-small"
    premium   = "db-custom-1-3840"
  }

  # Every edition var.coder_edition accepts has to resolve to a tier, or the
  # lookup in main.tf fails at plan with an unhelpful index error rather than
  # naming the gap.
  validation {
    condition     = length(setsubtract(["community", "premium"], keys(var.cloudsql_tier_by_edition))) == 0
    error_message = "cloudsql_tier_by_edition must have a key for every edition coder_edition accepts: \"community\" and \"premium\"."
  }
}

# Null by default: the tier comes from the map above, keyed by coder_edition.
# Set this to pin a machine type the edition would not have chosen.
variable "cloudsql_tier" {
  description = "Machine type for the Cloud SQL instance. Null takes the value cloudsql_tier_by_edition holds for the selected coder_edition"
  type        = string
  default     = null
}

variable "cloudsql_availability_type" {
  description = "ZONAL for a single-zone instance, REGIONAL for a synchronous standby in a second zone. REGIONAL is the production shape and roughly doubles the cost"
  type        = string

  # ZONAL is not only the cheaper choice, it is the only valid one at the tier
  # coder_edition = "community" selects. A shared-core instance such as
  # db-g1-small cannot take a REGIONAL standby and is excluded from the Cloud SQL
  # SLA outright, so raising this alone fails at plan, on the validation in
  # modules/cloudsql.
  # Move coder_edition to premium first, or set cloudsql_tier to a dedicated core.
  default = "ZONAL"
}

variable "cloudsql_disk_size" {
  description = "Size of the Cloud SQL data disk in GB. A floor rather than a ceiling: the disk autoresizes and is never planned back down"
  type        = number
  default     = 20
}

variable "cloudsql_backup_start_time" {
  description = "HH:MM UTC at which the daily Cloud SQL backup window opens"
  type        = string
  default     = "03:00"
}

variable "cloudsql_pitr_enabled" {
  description = "Retain write-ahead logs for point-in-time recovery. Off for the lab; enabling it after creation restarts the instance"
  type        = bool
  default     = false
}

variable "cloudsql_deletion_protection" {
  description = "Block deletion of the Cloud SQL instance, both in Terraform and through the API. Both flags are driven from this one value, and both must be false before a teardown"
  type        = bool
  default     = false
}

# The next free block in the existing scheme, between the proxy subnet
# (10.66.0.0/23) and the workspace subnet (10.68.0.0/22), keeping one second
# octet per purpose the way every other range here is assigned. This is a
# private services access allocation, not a subnet: Google carves the instance's
# address out of it on the producer side of the VPC peering, and nothing in this
# VPC is ever given an address from it. /22 clears Google's /24 minimum with room
# for further managed services; widen it in tfvars for the conventional /16,
# since nothing above 10.80 is taken.
variable "cloudsql_psa_cidr" {
  description = "First address of the range reserved for private services access peering"
  type        = string
  default     = "10.67.0.0"
}

variable "cloudsql_psa_prefix_length" {
  description = "Prefix length of the private services access allocation. /24 is Google's minimum"
  type        = number
  default     = 22
}

# Pinned, and validated against :latest in modules/k8s for the same reason the
# workspace image is: the proxy sits directly in the database path, and a
# floating tag there means a pod restart can change what terminates coderd's
# only connection to its data.
variable "cloudsql_proxy_image" {
  description = "Cloud SQL Auth Proxy image run as a native sidecar in the coderd pod. Must be a pinned tag"
  type        = string
  default     = "gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.25.4"
}

variable "budget_enabled" {
  description = "Create a monthly budget on this project that emails the alert address at 50%, 90% and 100% of spend, and when spend is forecast to pass 100%. It alerts only; it never stops spending"
  type        = bool
  default     = true
}

variable "budget_amount" {
  description = "Monthly budget for this project, in budget_currency. Deliberately low for a lab that is parked most of the time, so a forgotten running cluster or GPU workspace shows up within days"
  type        = number
  default     = 50

  validation {
    condition     = var.budget_amount > 0
    error_message = "budget_amount must be greater than zero."
  }
}

variable "budget_currency" {
  description = "ISO 4217 code for budget_amount. Must match the billing account's currency, or the apply fails"
  type        = string
  default     = "GBP"
}
