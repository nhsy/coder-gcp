# Architecture

As-built description of the Coder on GKE deployment in this repository.

This documents what the Terraform actually creates. It derives from a target-state design sized for 1,000 users; where the two differ, this document is authoritative for the code, and [Divergences from the reference architecture](#12-divergences-from-the-reference-architecture) explains why.

---

## 1. Overview

A single Google Cloud project hosts a regional GKE Standard cluster. The Coder control plane (`coderd`) runs as a Deployment on a static node pool; developer workspaces run as pods on a separate autoscaling pool that keeps one warm node. PostgreSQL is an in-cluster Helm release by default, or a private-IP Cloud SQL instance with `database_mode = "cloudsql"` — which the example tfvars selects. Traffic enters through a global external Application Load Balancer configured via Gateway API, protected by Cloud Armor and terminated with a Certificate Manager wildcard certificate.

![Architecture: developer traffic enters through a global external load balancer fronted by Cloud Armor; in-VPC callers reach coderd through a regional internal load balancer via a private DNS zone, and pod workspace agents dial coderd's in-cluster Service; workspaces run as gVisor-sandboxed pods or as off-cluster VM and GPU instances, with Cloud NAT for outbound internet traffic](architecture.png)

Rendered from [`architecture.svg`](architecture.svg).

### Component responsibilities

| Component | Runs as | Notes |
|---|---|---|
| `coderd` | Deployment, 1 replica (community) or 3 (premium) | Dashboard, REST API, websocket relay, agent coordination. The only component that talks to the database. Filesystem is ephemeral. |
| `provisionerd` | In-process inside `coderd` (community); `coder-provisioner` Deployment (premium) | Community: `CODER_PROVISIONER_DAEMONS=3`. Premium: `0` in-process, and `provisioner_replicas` (default 3) external pods on the tainted `provisioner` pool, authenticated by a Terraform-generated PSK. See [Scheduling](#scheduling). |
| Workspace agent | Process inside each workspace pod | Dials out to `coderd`; workspaces need no inbound ports. |
| Workspace (pod) | Deployment + PVC | Created by the Terraform template in `coder-templates/kubernetes`. |
| Workspace (VM) | GCE instance + boot disk | Created by `coder-templates/gce`. Off-cluster, so unaffected by node pool scaling. |
| Workspace (GPU VM) | GCE `g4-standard-48` + Hyperdisk | Created by `coder-templates/gce-gpu-96gb`. One NVIDIA RTX PRO 6000 Blackwell, 96 GB VRAM. Same zone, subnet, identity and egress as the VM above — see [§8](#8-identity-and-templates). |
| PostgreSQL | Helm release, single primary + PVC, or a private-IP Cloud SQL instance | `var.database_mode` selects which. The variable defaults to `in-cluster`; `environments/dev.tfvars` sets `cloudsql` — see [§7](#7-data-layer). |
| Cloud SQL Auth Proxy | Native sidecar in the `coderd` pod | Only in `cloudsql` mode. Holds the connection to the instance; `coderd` reaches it on `127.0.0.1:5432`. |

---

## 2. Project and identity

Everything lands in one project (`var.project`). No Shared VPC, no host/service split, no separate non-production project.

Service accounts are created in `modules/prereqs`. No service account keys exist anywhere.

| Service account | Bound to | Roles |
|---|---|---|
| `coder-node-control-<id>` | `control` node pool | `artifactregistry.reader`, `logging.logWriter`, `monitoring.metricWriter`, `stackdriver.resourceMetadata.writer` |
| `coder-node-workspaces-<id>` | `workspaces` node pool | same set |
| `coder-node-provisioner-<id>` | `provisioner` node pool (premium only) | same set |
| `coderd-<id>` | KSA `coder/coder` via Workload Identity | `secretmanager.secretAccessor`, `monitoring.metricWriter`, `cloudsql.client`; in community also `coderWorkspaceCompute_<id>` and `iam.serviceAccountUser` on `workspace-vm-<id>`, because it runs the provisioners |
| `provisioner-<id>` (premium only) | KSA `coder/coder-provisioner` via Workload Identity | `coderWorkspaceCompute_<id>` and `iam.serviceAccountUser` on `workspace-vm-<id>` — the rights coderd holds in community |
| `workspace-vm-<id>` | GCE workspace instances | none — it exists so the metadata server mints an instance identity token (§8) |
| *(none)* | — | The default Compute Engine service account is deliberately unused; it is over-privileged for node identity. |

### One node identity per pool

Node service accounts are created with `for_each` over the `node_pools` keys, so adding a pool creates its identity automatically and `modules/gke` looks it up by the same key.

The roles are **identical across pools today** — they are the standard set a GKE node needs to function, so this is not privilege reduction, and it would be misleading to present it as such. What it buys is:

- **Audit attribution.** Node activity is traceable to the pool it came from rather than to one cluster-wide identity.
- **The ability to diverge later without a rebuild.** `service_account` is immutable on `google_container_node_pool`, so moving from a shared identity to per-pool identities forces replacement of every pool. Doing it up front means a future decision to restrict, say, workspace nodes' Artifact Registry access is a role change rather than a cluster rebuild.

The split matters because the pools have genuinely different trust levels: control nodes run `coderd` and the database, workspace nodes run untrusted developer code.

The `coderd` Kubernetes service account is created by Terraform rather than the Helm chart, so the Workload Identity annotation and the IAM binding stay in one place. The chart key for this is `serviceAccount.disableCreate: true` — `create: false` looks plausible but is silently ignored, and the chart then renders its own `ServiceAccount` named `coder`, colliding with the Terraform-managed one and failing the release.

Secret Manager holds shells for `coder-db-password`, `coder-oidc-client-secret` and the owner identity (`coder-admin-email`, `coder-admin-username`, `coder-admin-password`); the OIDC version is populated out of band. The Premium licence has no secret: `coder_license` in the gitignored tfvars is an ephemeral variable Terraform only validates, and `task coder:license` reads it from there and applies it through Coder's API.

---

## 3. Network

| Resource | Value | Notes |
|---|---|---|
| VPC | `vpc-<id>`, custom mode | |
| GKE subnet | `10.64.0.0/22` | Nodes; private Google access, flow logs at 50% |
| Secondary range `coder-pods` | `10.80.0.0/17` | Sized for workspace density |
| Secondary range `coder-services` | `10.65.0.0/22` | |
| Proxy subnet | `10.66.0.0/23` | `REGIONAL_MANAGED_PROXY`, for the internal Gateway's regional internal ALB |
| Internal Gateway address | from the GKE subnet | `SHARED_LOADBALANCER_VIP`; the private zone's apex and wildcard point here |
| Control plane | `172.16.0.32/28` | Private endpoint |
| Cloud NAT | Static, `nat_ip_count` addresses (default 2) | Egress for private nodes |
| Workspace VM subnet | `10.68.0.0/22` | `workspace-snet-<id>` for the `gce` templates; private Google access, flow logs at 50% |
| PSA allocation | `10.67.0.0/22` | `cloudsql` mode only; the range Cloud SQL draws its private IP from |

### In-VPC traffic stays in the VPC: split-horizon DNS

`coderd`, every workspace agent and anything inside a workspace are configured with the public `CODER_ACCESS_URL`. Outside the VPC that name resolves to the global external load balancer and Cloud Armor. Inside it, a **private Cloud DNS zone** with the same name (`modules/k8s/internal-dns.tf`) answers the apex and the wildcard with the address of a **regional internal Application Load Balancer**, so the same URL and TLS hostname reach `coderd` without leaving the VPC. Workspace VMs resolve through the metadata server, which serves private zones authorised for the VPC; pods resolve through kube-dns, which forwards non-cluster names to the node's resolver — the same metadata server.

The internal load balancer is a second Gateway in `charts/coder-prereqs`, class `gke-l7-rilb`, and it differs from the external one in four ways that are each forced:

- **Its own Service, `coder-internal`.** `GCPBackendPolicy` and `HealthCheckPolicy` attach to a Service, and the external one carries a global Cloud Armor policy that a regional load balancer cannot take. GKE's guidance is a distinct Service per Gateway class, so the two Gateways never share a backend.
- **A regional certificate, named per listener.** Regional Google-managed certificates accept only a `PER_PROJECT_RECORD` DNS authorization in the same region, and `gke-l7-rilb` takes the certificate through `networking.gke.io/cert-manager-certs` in each listener's `tls.options` — the certificate map annotation is global-only.
- **A reserved `SHARED_LOADBALANCER_VIP`** in the node subnet (`modules/network`), so the private zone can point at a stable address.
- **A proxy-only subnet** (`REGIONAL_MANAGED_PROXY`). Every request reaches `coderd` from that range, so it is trusted for `X-Forwarded-For` and allowed by the `coderd-ingress` NetworkPolicy. The Gateway controller creates the matching `gkegw1-l7-<network>-<region>` firewall rule itself.

**Pod workspaces skip the load balancer for the agent connection altogether.** The `kubernetes` template rewrites the access URL in the agent's bootstrap script to `http://coder.<namespace>.svc.cluster.local` — `var.coder_namespace`, which `task coder:template:push` fills from the Taskfile's `NAMESPACE` — which moves both the binary download and `CODER_AGENT_URL`. It is a `replace()` with a precondition rather than `provider "coder" { url }`, because the provider setting also changes `data.coder_workspace.me.access_url`, which the JetBrains module puts in the link a user's laptop opens. That hop is plain HTTP; the `coderd-ingress` NetworkPolicy bounds who can reach port 8080 — the workspaces and `coder` namespaces, the proxy-only subnet, and Google's health-check and front-end ranges — and in-transit encryption between nodes is a separate decision. DERP still uses the access URL's hostname from the DERP map, so a pod's relay traffic goes to the internal Gateway, which is why `workspace-egress` admits the internal address on 443 despite its RFC1918 exception.

**Upgrading a deployment built before split horizon cuts in-VPC callers off for a while.** One apply drops the NAT addresses from Cloud Armor and creates the private records, and the records do not wait for the regional certificate. Running agents and `gce` VMs therefore get 403 from the public load balancer until the records exist, then fail TLS at the internal Gateway until the certificate is `ACTIVE` — 15–30 minutes here. A fresh build has no running callers and is unaffected. To upgrade in place without the gap, issue the certificate first:

```bash
task tf:apply -- -target=module.k8s.google_certificate_manager_certificate.internal
task cert:status        # wait for the regional certificate to show ACTIVE
task tf:apply
```

### Static NAT addresses

Cloud NAT uses `MANUAL_ONLY` allocation with reserved `google_compute_address` resources rather than `AUTO_ONLY`, because the GKE control plane's authorised networks reference them. They are **not** on the Cloud Armor allowlist: with split horizon nothing in the VPC reaches the public load balancer, so a request arriving there from a NAT address is denied like any other unlisted source.

```hcl
management_authorized_cidrs = concat([local.management_ip], local.nat_cidrs, var.gke_authorized_networks)
coder_allowed_cidrs         = concat([local.management_ip], var.coder_client_cidrs)
```

**Rule ordering matters.** Cloud Armor stops at the first rule whose match succeeds, so a rule matching `*` with `conform_action = "allow"` placed above the default deny would admit every source and leave the deny unreachable — an allowlist that enforces nothing. Ingress is confined to the allowlist, which is what bounds exposure here. With the NAT addresses gone the allowlisted sources are distinct callers again, so a per-IP rate limit is viable; it is not configured.

`local.management_ip` comes from `data.http.management_ip` unless `management_ip_override` is set. It is re-read on every plan, so changing networks produces a diff in both allowlists and revokes your own control plane access until the next apply.

Each path has its own check. `task internal:check` curls the Coder URL from a throwaway pod in the workspaces namespace — through the same egress policy a pod workspace has — and passes only if the connection went to the internal address *and* returned 200, so a missing private zone (still going public) and a Gateway that is not serving yet are reported as different faults; `-- --vm <workspace>` runs the same curl inside a `gce` workspace. `task gateway:check` curls the apex and a wildcard label from the operator's machine, so it exercises `local.management_ip` — and, incidentally, public resolution and the served certificate chain. It reports public and local resolution as two columns, because they answer different questions: `dig` against a public resolver says whether the records exist, while the operating system's stub resolver — `dscacheutil` on macOS, `getent ahostsv4` elsewhere — says whether `curl` will find them, and a resolver that SERVFAILed while the records were being created keeps serving that failure locally long after the public answer is correct.

Both paths are subject to propagation delay — the regional and global certificates, the load balancers and Cloud Armor all come up on their own schedule — so `task internal:wait` and `task gateway:wait` poll each for fifteen minutes. The internal one retries only the probe; an unreachable cluster fails immediately, since waiting does not create one.

They are also the last gating steps of `task all`, which makes the whole sequence end on the paths a workspace agent and a browser use rather than on the last API call Terraform makes. `task pod:wait` runs immediately before them, so that a control plane which is not serving fails by name rather than as a 502 attributed to a load balancer. Fifteen minutes is well short of issuance on a first build — 15–30 minutes is typical here, and Google documents anything from several minutes to a few hours — and deliberately so: a wait long enough to always pass would be long enough to hide a genuine fault.

### Firewall and policy

This stack writes no VPC firewall rules of its own. GKE creates the control-plane-to-node rules for the cluster (443 and 10250; a webhook served on another port would need a rule of its own, targeting the nodes' GKE-generated tag), and the Gateway controller creates the `gkegw1-l7-<network>-<region>` rule for the proxy-only subnet. Pod-level rules are handled by Dataplane V2 NetworkPolicy — see [§9](#9-security-posture).

---

## 4. Ingress, TLS and load balancing

Gateway API rather than the classic Ingress controller, using `gatewayClassName: gke-l7-global-external-managed`. The objects live in the local Helm chart `charts/coder-prereqs` because they are GKE-specific CRDs; managing them with `kubernetes_manifest` would require a live API server at plan time and break the phased workflow described in [§11](#11-phased-apply).

| Object | Purpose |
|---|---|
| `Gateway` | Two HTTPS listeners — apex and wildcard — bound to the static global address and the certificate map |
| `HTTPRoute` | Both hostnames to the `coder` Service |
| `GCPBackendPolicy` | **`timeoutSec: 86400`**, connection draining, Cloud Armor policy reference |
| `HealthCheckPolicy` | HTTP `/healthz` on 8080 |
| `PodMonitoring` | Google Managed Prometheus scrape of `:2112` |

The backend timeout is the setting most likely to be overlooked, though the mechanism is narrower than it looks. On a *global* external ALB `timeoutSec` does not govern an **active** websocket at all — those are capped at 24 hours whatever it is set to. What the 30-second default closes is an **idle** one, which is exactly what a web terminal or an IDE tunnel becomes the moment its user stops typing. `timeoutSec: 86400` therefore buys idle tolerance rather than raising a ceiling on active connections, and it sits at the 24 hours Google advises not exceeding for this load balancer type.

`externalTrafficPolicy` is not used to preserve client IPs; instead `coderd` trusts `X-Forwarded-For` from the Google proxy ranges (`130.211.0.0/22`, `35.191.0.0/16`), so the audit log records real client addresses.

### TLS

Certificate Manager, issued by Google Trust Services, validated by DNS. Not cert-manager, not Let's Encrypt, and nothing self-signed.

1. `google_certificate_manager_dns_authorization` on the apex — a single authorization covers both the apex and its wildcard
2. `google_dns_record_set` writes the validation record into the zone this stack creates
3. `google_certificate_manager_certificate` for `["coder.<domain>", "*.coder.<domain>"]`
4. `google_certificate_manager_certificate_map` + entry, referenced by the Gateway annotation

Certificate Manager is required rather than preferred: classic Google-managed certificates cannot issue wildcards, and Coder's per-workspace applications are served from the wildcard. Without it, workspace apps fall back to path-based routing, which breaks some IDE integrations.

Traffic between the ALB and `coderd` is plain HTTP inside the VPC. Coder imposes no TLS requirement on its backend.

### DNS

`modules/prereqs` owns the whole of DNS: the public managed zone, the static global address the load balancer fronts Coder on, and the apex and wildcard A records pointing at it.

The address is reserved here rather than beside the Gateway in `modules/k8s` because the A records belong with the zone, and the zone is created here. Declaring the address in `modules/k8s` and feeding its name back to `modules/prereqs` would be a cycle, since `modules/k8s` already consumes this module's outputs. Reserving it in phase 1 has a second benefit: the address is known before the cluster exists, so the records can propagate while the rest of the stack is built. `modules/k8s` receives the reserved name as `var.lb_ip_address_name` and hands it to the Gateway.

A newly created zone is authoritative for nothing until its nameservers are registered at the registrar. Until that delegation resolves, the DNS authorization cannot validate and the certificate remains in `PROVISIONING` with no useful error. This is the single most likely place for a build to stall, and it is a manual step between phase 1 and phase 5. `task all` therefore does not simply fail past it: it polls for the delegation for five minutes after phase 1, printing the expected nameservers on every attempt, so registering them at the registrar in a second window is enough to let a single invocation carry on through.

---

## 5. Compute

### Cluster

| Property | Value |
|---|---|
| Mode | Standard, regional (3 zones) |
| Release channel | `REGULAR` |
| Nodes | Private; control plane endpoint public but allowlisted |
| Dataplane | Dataplane V2 (`ADVANCED_DATAPATH`) |
| Workload Identity | Enabled, `GKE_METADATA` on all pools |
| Shielded nodes | Secure boot and integrity monitoring |
| Autoscaler profile | `OPTIMIZE_UTILIZATION` |
| Gateway API | `CHANNEL_STANDARD` |
| Managed Prometheus | Enabled |

### Node pools

Every pool comes from one `google_container_node_pool` resource driven by `for_each` over `local.node_pools`: `var.node_pools`, whose `default` in `variables.tf` carries the lab's two pools, plus `var.provisioner_node_pool` in premium. Changing a machine type, or adding a provisioner or GPU pool, is a variable change with no resource code touched — either by editing that default or by overriding the whole map in a tfvars, since a `map(object)` has no partial override.

| Pool | Machine | Nodes | Taint / label |
|---|---|---|---|
| `control` | `e2-standard-4` | static, 1 per zone (3 total) | **no taint** · `coder.com/pool=control` |
| `workspaces` | `e2-standard-4`, **gVisor** | autoscale 1 to 3, pinned to one zone, `max_pods_per_node: 32` | `workload=workspace:NoSchedule` · `coder.com/pool=workspace`, plus GKE's `sandbox.gke.io/runtime=gvisor` taint and label |
| `provisioner` (premium only) | `e2-standard-4`, `pd-ssd` | autoscale 0 to 1 per zone | `workload=provisioner:NoSchedule` · `coder.com/pool=provisioner` |

Two constraints are enforced by variable validation, because the provider-level errors are opaque:

- exactly one of `node_count` (static) or `min_count` (autoscaling) per pool
- `max_count` required alongside `min_count`

**The control pool must not autoscale.** Autoscaler scale-down of a `coderd` replica drops the long-lived websockets it holds open to every connected client and agent.

**The control pool must also stay untainted**, which is why the table above shows a label and no taint. Placement onto it is by the `coder.com/pool` nodeSelector alone. GKE's managed addons — `kube-dns`, `metrics-server`, `konnectivity-agent`, `l7-default-backend`, `event-exporter`, `gmp-operator` — tolerate only `CriticalAddonsOnly` and `components.gke.io/gke-managed-components`, and `remove_default_node_pool = true` has already deleted the one untainted pool they would otherwise land on. Tainting every declared pool therefore leaves every addon `Pending` cluster-wide while DaemonSets carry on normally — a failure that presents as a scheduling puzzle and is really a taint problem.

**Node counts are per zone, for static and autoscaling pools alike.** On a regional cluster `node_count = 1` produces three nodes, and `min_count`/`max_count` map to the provider's `min_node_count`/`max_node_count`, which the API defines *per zone*. So `max_count = 2` on a three-zone pool is a ceiling of six nodes, not two.

This is the single most surprising thing about the node pool configuration, and it matters because `max_count` is what bounds lab spend. The provider offers `total_min_node_count`/`total_max_node_count` for cluster-wide totals — mutually exclusive with the per-zone pair — which this module does not currently use.

In practice the ceiling is rarely approached: `location_policy = "ANY"` makes the autoscaler favour utilisation over even spread, so it fills one zone before adding nodes elsewhere, and workspace resource requests gate scale-up long before the node ceiling does.

Setting `node_locations` to a single zone collapses a pool to one zone — the lever for reducing idle cost, and the only way to make a per-zone limit equal a total. `single_zone = true` does the same without naming the zone: `local.node_pools` in `main.tf` fills `node_locations` from `data.google_compute_zones.available.names[0]`, so the pin follows `var.region` instead of going stale when it changes. An explicit `node_locations` still wins.

The `workspaces` pool uses it, which is what makes its `min_count = 1` / `max_count = 3` a floor of one node and a ceiling of three rather than three and nine.

**A floor is not a starting size.** `min_node_count` is what the autoscaler will not scale below; it does not provision up to it, so an autoscaled pool is created empty and grows only when a pod is pending. The module therefore sets `initial_node_count` from `min_count` as well. Without it the `workspaces` pool sat at zero on a fresh cluster — the first workspace triggered a `0->1` scale-up and paid the ~85s node boot the warm node exists to avoid, and only from then on did the floor hold. `initial_node_count` is ForceNew and read only at creation, since the autoscaler owns the count afterwards, so it is listed in the pool's `ignore_changes`: the attribute shapes new pools without replacing existing ones.

### Why the workspace pool is one regional pool, not three zonal ones

Workspace home PVCs are zonal, so a workspace is pinned to a zone for its lifetime. That makes zone placement matter more than it would for stateless pods, and invites the idea of a pool per zone.

It is not needed. The cluster autoscaler simulates scheduling including volume node affinity, so when a stopped workspace restarts and its PVC lives in a particular zone, the pod is unschedulable anywhere else and the autoscaler adds a node in that zone specifically. Per-zone limits also mean a single regional pool already behaves as three independently capped zonal groups.

Per-zone pools earn their keep when machine type availability varies by zone — GPUs especially, since a given accelerator is not offered in every zone — or when binding zonal reservations. Against that, they triple the surface for taints, labels, versions and (given the per-pool identity design in §2) service accounts. The trade-off accepted here: a workspace restarting into a scaled-to-zero zone waits an extra minute or two for node provisioning.

### Scheduling

`coderd` carries the control nodeSelector and toleration, with required pod anti-affinity across `topology.kubernetes.io/zone`. In community it runs as a **single replica**, which makes it a single point of failure — alongside the database, in `in-cluster` mode: draining its node interrupts the dashboard and API until it reschedules.

That is a licensing constraint rather than a sizing one. More than one `coderd` requires the replicas to coordinate — shared agent connections and a single leader for background work — and that coordination is a Premium feature. The binary is the same in both editions; the licence is what unlocks it, applied by `task coder:license` in premium. Extra replicas without one are not high availability.

Coder's own floor is three: the [validated architectures](https://coder.com/docs/admin/infrastructure/validated-architectures) hold `coderd` at 3 replicas from the smallest tier through 2,000 users, rising to 4 at 3,000. The count is therefore not set directly — `var.coder_edition` (`community` | `premium`, validated to reject anything else) selects it, and `local.coder_replicas` in `main.tf` resolves the pairing: one replica for community, three for premium. Buying a licence is two lines of tfvars — `coder_edition = "premium"` and `coder_license` — overriding the `community` default in `variables.tf`. `var.coder_replicas` remains as an override for what the edition cannot anticipate — a licensed deployment past 2,000 users, or a lab wanting a second replica to watch a rolling update — and is null by default. The anti-affinity rule is deliberately left in place so that raising the count puts one replica per zone without further change. Per-replica sizing is separately scaled down — a 500m request against the reference architecture's 2000m — because three replicas at the reference figures would not fit the lab's control pool.

**In premium, builds leave `coderd` entirely.** `CODER_PROVISIONER_DAEMONS` drops to `0` and the `coder-provisioner` chart runs `provisioner_replicas` pods on the `provisioner` pool, so terraform's CPU bursts never land beside `coderd` or the database. The pool is the separation: the `coder.com/pool=provisioner` nodeSelector places the pods and the `workload=provisioner` taint keeps everything else off, so there is no anti-affinity rule against `coderd`. There is no anti-affinity between provisioners either: the autoscaler consolidates under-used nodes, so a spread would only be undone, evicting a build each time. Each pod runs one build at `1000m` / `1Gi`, so concurrency is the replica count, and the pods pack onto as few `e2-standard-4` nodes as fit them. `min_count = 0` is a floor rather than an idle state — the Deployment runs continuously, so its nodes stay up while the release exists. The pods reach `coderd` on the in-cluster Service, off every load balancer. A provisioner that dials an unlicensed `coderd` gets a 403 and stops trying for good while its pod stays Running, so `task coder:license` restarts the Deployment whenever fewer daemons are connected than it has replicas. The chart has no probes, so the release's `wait = false` costs nothing: Helm's wait could not have proved registration.

There is deliberately **no PodDisruptionBudget**: chart 2.38.7 exposes no value for one, and the `coder.podDisruptionBudget` key that looks like it should work is silently ignored. Adding real protection means a separate `kubernetes_pod_disruption_budget_v1` resource, which is not currently declared.

Workspace pods carry the workspace nodeSelector and toleration, with *preferred* anti-affinity on hostname so workspaces spread rather than pack — a small cost premium for markedly better noisy-neighbour behaviour.

### Workspace isolation: GKE Sandbox

Workspaces run untrusted developer code, so the `workspaces` pool runs it under **GKE Sandbox with gVisor**. A userspace kernel services the pod's system calls, which limits how much of the node's kernel the pod can reach. Inside a workspace, `uname -r` reports `4.19.0-gvisor`.

**How it is wired:**
- The pool variables take a `sandbox` field, which is null or `"gvisor"`, and `modules/gke` renders it as `sandbox_config`.
- GKE then adds the `sandbox.gke.io/runtime=gvisor` label and `NoSchedule` taint to the pool's nodes.
- A pod that sets `runtimeClassName: gvisor` gets the matching toleration and affinity from GKE automatically.
- The `kubernetes` template sets that field from its `runtime_class` variable, which is `"gvisor"` or `"runc"` and has no default.
  - `task coder:template:push` fills it from the `workspace_runtime_class` output, so the template follows the pool rather than hardcoding it.
  - Only the first push without it fails. After that coderd carries the previous version's value forward, so a hand-run `coder templates push` that omits it reuses the old runtime. Push through the task, which always passes it.
  - Both the output and `task internal:check` find the pool by its key, `workspaces`, and validation keeps that key from being renamed.
- A mismatch in either direction fails quietly, behind a green build:
  - A `gvisor` pod with no gVisor node sits Pending. The RuntimeClass exists cluster-wide whether or not any pool uses it, so the API server doesn't reject the pod.
  - A runc pod doesn't tolerate the sandbox taint, so it also sits Pending.

**Two pools stay on runc, both enforced by validation:**
- **`control`**: GKE requires one non-sandbox pool with a node, and the managed addons, `coderd` and PostgreSQL live there.
- **The provisioner pool** (premium only): the provisioner chart sets no `runtimeClassName`, so its pods would never tolerate the sandbox taint.

Neither loses anything by it: `coderd` and the provisioners are trusted first-party workloads, so a sandbox would buy them nothing.

**Toggling the sandbox replaces the pool.** `sandbox_config` is immutable, so changing `sandbox` deletes the `workspaces` pool and recreates it.
- Stop pod workspaces first.
- Home volumes survive, because the single-zone pin re-derives the same zone.
- Push the template with `task coder:template:push`, not by hand, so `runtime_class` follows the new pool rather than the last version's value.
- Run `coder update` on every existing workspace after the template push. A workspace stays on the template version it was built with, so without the update it renders the old runtime and never schedules.

**Measured cost**, on `e2-standard-4`:
- **CPU:** all four vCPUs stay usable. GKE's docs warn that gVisor nodes may switch off hyper-threading on Intel machine types, but capacity and a 4-way CPU test show it isn't the case here. Parallel work carries roughly 15–20% overhead.
- **I/O on the home volume:**

| Operation | Slowdown vs runc |
|---|---|
| Creating or stat-ing many small files | about 3× |
| git and pip | 1.2–1.6× |
| Sequential writes | none |

That is why the template README points heavy builds at `gce`.

**What gVisor rules out inside a workspace:**
- privileged containers
- `hostPath` and raw block volumes
- `kubectl port-forward` (Coder's port forwarding runs over tailnet and is unaffected)
- sysctls
- seccomp and AppArmor: they are accepted and ignored, which is why the internal probe's restricted security context still runs
- `perf`, eBPF and FUSE
- per-container memory metrics: `kubectl top` shows pod-level memory only
- host-kernel tooling such as Falco, Tetragon or Container Threat Detection, which cannot observe system calls made inside the sandbox
- Coder's web terminal, which the template hides under gVisor (below)

**Why the web terminal is hidden.** Under gVisor the web terminal draws the prompt and then accepts no input. The agent's reconnecting-PTY loop (`readConnLoop` in `agent/reconnectingpty`, unchanged from v2.38.7 to Coder's `main`) writes each browser message's `data` to the PTY master before it handles any resize. The browser sends a resize-only message as soon as it fits the terminal, so the agent makes a zero-byte write. Linux returns 0 from that write and gVisor blocks for good, which wedges the loop: no keystroke or resize after it is ever read, while output still flows back. This was confirmed with a goroutine dump showing the loop parked in `write(ptm, "", 0)`, and with a three-line Python repro that returns on a Linux kernel and hangs in the workspace. `coder ssh`, VS Code and JetBrains go through the agent's SSH server, which never makes that write, so they are unaffected.

The template therefore sets `display_apps { web_terminal = var.runtime_class != "gvisor" }`, so the button returns by itself on a runc pool. Hidden is not disabled: the workspace's terminal URL still opens a PTY, which freezes the same way and leaves a stuck shell behind until the workspace restarts. Either upstream fix would let the button come back: Coder skipping empty writes, or gVisor returning 0 as Linux does.

**Not chosen:**
- **MicroVM sandboxes**, which give each pod its own Kata VM. They need GKE 1.37 or later and nested virtualisation, which E2 doesn't support.
- **The Agent Sandbox controller** (`Sandbox`/`SandboxClaim` CRDs). Coder already owns the workspace pod's lifecycle through the template's Deployment.

---

## 6. Resource sizing

Requests are sized for the lab machine type, not for the reference architecture.

| Workload | Request | Limit |
|---|---|---|
| `coderd` | 500m / 4Gi | 2000m / 4Gi (burstable CPU, fixed memory) |
| PostgreSQL | 250m / 1Gi | 1000m / 1Gi (burstable CPU, fixed memory) |
| Workspace | half the chosen CPU / all the chosen memory | template parameter, up to 4 CPU / 8Gi |

The reference architecture specifies `2000m` / `8Gi` for `coderd`. On the original `e2-standard-2` control nodes that would not schedule at all, leaving the pod `Pending` with no obvious cause — the most likely way a first deployment fails to start. The pool is now `e2-standard-4`, which fits one such replica but not the three a premium edition would ask for.

**`coderd` and PostgreSQL both request a CPU floor and burst above it.** Its load is bursty rather than sustained: `CODER_PROVISIONER_DAEMONS` forks a `terraform` process per concurrent build *into coderd's own cgroup*, so a single figure has to be either a reservation that sits idle between builds or a ceiling that throttles during them. At 500m for both it was the latter — measured at **48.6% of scheduling periods throttled**, which is what made template pushes and workspace builds slow. It now requests 500m and may burst to 2000m. Memory keeps request equal to limit, so the pod is Burstable only in the dimension where overrun means throttling rather than a kill; `var.coder_resources` exposes memory as a single value to make the unsafe shape unrepresentable. 4Gi, not 2Gi, because peak was 1.37Gi under light load with one workspace and concurrent provisioner processes are what close that gap.

PostgreSQL had the same problem one layer down, and `var.postgres_resources` takes the same shape. It idles near `40m` and then absorbs a burst of queries whenever coderd runs a build, so a fixed `250m` throttled it in **14% of scheduling periods** — latency handed straight back to the component that was already the slowest. Its request is unchanged, so the scheduler still packs by `250m`; only the ceiling moved. Its memory is left at `1Gi` against a peak under `100Mi`, because the headroom costs nothing on an `e2-standard-4` and this is the one stateful component in the deployment.

Neither figure was guessed. Both came from reading `cpu.stat` in the running pods' cgroups — `kubectl top` reports an instantaneous sample and showed both workloads looking comfortably idle while they were in fact being throttled in a large fraction of scheduling periods.

### Workspace requests track the node, not a fixed floor

Workspace **memory request equals its limit**. Memory is incompressible, so overcommitting it means the kubelet OOM-kills a workspace that is still inside its own limit. **CPU is requested at half the limit** and allowed to burst, since CPU is compressible and throttling is a far milder failure.

This matters because the scheduler packs by requests. A fixed `250m` / `1Gi` request against a `4 CPU` / `8Gi` limit is a 16× gap, and it placed workspaces on nodes that could never serve them — the pod schedules cleanly and then degrades or dies later, which is much harder to diagnose than a `Pending` pod.

The workspace pool is `e2-standard-4` for the same reason. After GKE node reservations and DaemonSets (Dataplane V2, fluentbit, the GMP agent, the PD CSI driver), roughly **3.5 vCPU and 12.7 GiB** remain of the nominal 4 / 16:

| Workspace size | Requests | Per node | Notes |
|---|---|---|---|
| 2 CPU / 4 GiB (default) | 1000m / 4Gi | 3 | fits comfortably |
| 4 CPU / 8 GiB (max) | 2000m / 8Gi | 1 | memory fits; the CPU *limit* sits ~12% above what one node can deliver, so a fully loaded workspace throttles slightly |

On an `e2-standard-2` the same 4 CPU / 8 GiB option was unservable in both dimensions — roughly 2.3× the available CPU and above total allocatable memory, so it OOM-killed rather than throttled.

---

## 7. Data layer

In the default `in-cluster` mode PostgreSQL runs as a pod: Bitnami chart `15.5.38`, single primary, PVC on the `coder-workspace-ssd` StorageClass, scheduled onto the control pool with a matching toleration.

The image is pinned to `bitnamilegacy/postgresql:16.4.0-debian-12-r9`. Since August 2025 the primary Bitnami catalogue publishes only a rolling `latest` tag for free use, which is not reproducible. Chart `15.5.38` ships PostgreSQL 16.4.0, matching the reference architecture's PG16 baseline and the pinned tag.

### The Cloud SQL seam

`coderd` reads a connection URL from the Kubernetes secret `coder-db-url` and does not care where the database lives. `var.database_mode` (`in-cluster` | `cloudsql`) is the switch, and the two modes are deliberately close to identical on the cluster side: the same secret, under the same key, consumed by the same `secretKeyRef` in the same `env:` block. Only the host inside the URL differs — `postgres-postgresql.coder.svc.cluster.local` in one, `127.0.0.1:5432` in the other. `modules/k8s/coder.tf` is untouched by the switch, which is the point of the seam and the reason it can be flipped with one line of tfvars.

Cloud SQL itself lives in `modules/cloudsql`, not in `modules/k8s/postgres.tf`. An instance and its Private Service Access peering are Google resources rather than Kubernetes ones, so putting them behind the `kubernetes` and `helm` providers would make the database unapplyable until the cluster exists — the wrong dependency for the layer that holds the system of record. The module needs `google` only — the password is `random_password.db` in the root `database.tf` — and every resource in it carries `count = var.create ? 1 : 0` with the root setting `create = var.database_mode == "cloudsql"`. In the default mode it holds nothing and plans as nothing.

The PSA allocation — a `google_compute_global_address` with `purpose = "VPC_PEERING"` and the `google_service_networking_connection` that consumes it — lives in that module too rather than in `modules/network`, even though it is a property of the VPC. That keeps one gate over every Cloud SQL resource and leaves the VPC byte-identical between the two modes, so switching a deployment does not turn up as a network diff. The range is `10.67.0.0/22`, the next free block in the existing scheme rather than a fresh region of the address space (see [§3](#3-network)); `/22` clears Google's `/24` minimum with room for further managed services on the same peering.

**The instance has no public IP, and that is hardcoded rather than a variable.** `ipv4_enabled = false` means no public address is ever assigned, so the instance is unreachable from the internet regardless of firewall rules or a mistaken authorised network — there is no `authorized_networks` block at all, since it applies only to the public endpoint and its absence here is a decision rather than an omission. A public IP is not a sizing choice this deployment offers, so it is not exposed as one.

Four settings on the instance are not the obvious ones and are load-bearing:

- **`settings.edition` is set explicitly to `ENTERPRISE`.** Left unset, the provider defaults PostgreSQL 16 and later to `ENTERPRISE_PLUS`, which accepts only the `db-perf-optimized-N-*` machine types — so the lab's shared-core `db-g1-small` fails at create with `Invalid Tier (...) for (ENTERPRISE_PLUS) Edition` — as would `db-custom-1-3840`, the dedicated-core step up. The edition and the tier have to be chosen together, and the default chooses one of them for you.
- **`ip_configuration.allocated_ip_range` names the PSA address.** Without it Google picks whichever allocation happens to exist on the VPC, which is correct here only by luck and stops being so the moment a second managed service reserves a range.
- **`settings[0].disk_size` is in `ignore_changes`.** `disk_autoresize` is on, so the instance grows its own disk, and a literal `disk_size` in the configuration then reads as drift — every later apply plans the disk back down to the declared figure. The variable sets the starting size and nothing more.
- **Both `deletion_protection` flags come from one variable.** The Terraform-side flag blocks the plan; `settings.deletion_protection_enabled` is the API-side one and blocks the call. A teardown needs both off, so they are never set apart.

Two `deletion_policy` arguments settle the teardown, and both are about a delete rather than an apply. `google_service_networking_connection` carries `REMOVE_PEERING`, so the VPC peering is actually torn down with the connection instead of being left behind to block the next build's PSA setup. `google_sql_user` carries `ABANDON`, because a PostgreSQL role that owns objects cannot be dropped through the API — Terraform would otherwise try to delete the user ahead of the instance and fail on a database it is about to destroy anyway.

`coderd` reaches the instance through a **Cloud SQL Auth Proxy native sidecar** — an init container with `restartPolicy: Always`, so it starts before `coderd` and terminates after it. A pod can in principle dial the private IP directly, and the reference design does, but that depends on the peering exporting routes for the pod CIDR and on GKE's IP masquerade behaviour for RFC1918 destinations; the proxy is IAM-authenticated, holds TLS 1.3 to the instance, and depends on neither. A standalone proxy Deployment was the other option and is worse on its own terms: it puts cleartext PostgreSQL on the cluster network and gives every pod in the namespace a path to the database.

That choice is what decides the identity. A sidecar shares the pod, therefore the Kubernetes service account, therefore the Google one — so `roles/cloudsql.client` is held by `coderd-<id>` and the `coder-db-<id>` account that earlier versions of this document reserved for a standalone proxy has been deleted rather than left inert. A second identity cannot be used in this shape, and an unused one is a claim about the architecture that is no longer true. The grant is unconditional: `cloudsql.client` confers nothing when there is no instance to connect to.

Nothing else is needed for Workload Identity. `modules/k8s` already annotates the `coder` KSA to the `coderd` GSA and grants `workloadIdentityUser`, and every node pool sets `workload_metadata_config { mode = "GKE_METADATA" }`, so the sidecar authenticates with no additional wiring.

**One password serves both modes, and it is generated in the root rather than in either module.** `random_password.db` in `database.tf` is consumed by whichever database the build stands up — the Bitnami release's values in `in-cluster` mode, `google_sql_user.coder` in `cloudsql` mode. Generating it per mode meant two resources that could never both exist, which `modules/k8s` then had to reconcile with a conditional and a `one()` around an index into a possibly-empty list; a single uncounted resource costs a string in state on the path that does not consume it and removes the reconciliation entirely. Nothing is shared *between* modes by this — only one database is ever built — so this is a simplification of the configuration, not a credential reused across two live systems.

**The password reaches `coderd` through the `coder-db-url` Kubernetes Secret in both modes**, and is also written to Secret Manager as `coder-db-password-<id>` — the shell `modules/prereqs` creates and, until this change, nothing populated. That version is Terraform's, which is the deliberate opposite of `coder-admin-password`: the owner's password is generated out of band by `scripts/coder-admin-secrets.sh` precisely so that no value anyone chose reaches a file or state, whereas this one is machine-generated and in `terraform.tfstate` by construction, so a version adds no exposure and makes the credential recoverable without the state file. `secret_data` is ForceNew, hence `create_before_destroy`: a rotation must not leave the secret with no accessible version.

Mounting the password into the pod from Secret Manager through the CSI add-on — rather than through the Kubernetes Secret — remains a real hardening step and a known one. It needs a cluster add-on, a `SecretProviderClass` and a `/bin/sh` wrapper overriding the chart's `command`, and it would make the two modes diverge sharply for a secret that is already only readable by the `coder` namespace. It is deferred on that basis, not overlooked. The state file holding the value is local and gitignored.

Data does not migrate between the modes in either direction. Switching a live deployment points `coderd` at an empty database, and switching back points it at whatever the in-cluster volume still holds. The seam is a build-time choice, not a migration path.

### Storage

`coder-workspace-ssd`: `pd-balanced`, `WaitForFirstConsumer`, expansion allowed, `Delete` reclaim policy. Late binding provisions the disk in the zone the pod actually lands in.

A zonal disk pins its workspace to one zone for the workspace's lifetime. This is accepted: regional PD costs more with no benefit for development data.

**The in-cluster database is the single-zone component of this deployment.** Its PVC pins it regardless of how the control pool spreads, so losing that zone means restoring from backup rather than failing over. That is the honest limit of PostgreSQL as a pod, and the reason the Cloud SQL seam exists — though `cloudsql_availability_type` defaults to `ZONAL` and buys nothing here on that axis until it is set to `REGIONAL` — a one-line tfvars override, a doubled bill, and only valid once the tier has a dedicated core. Workspace home directories are likewise not durable — code is expected to live in git.

---

## 8. Identity and templates

Authentication is Coder's built-in first-user and password flow. OIDC is deferred; `modules/prereqs` creates the Secret Manager shell for the client secret so wiring it later needs no new infrastructure.

The deployment is created with no users at all. `task coder:init` bootstraps the owner account through `coder login`'s first-user mode, taking `coder_admin_email` and `coder_admin_username` from `environments/dev.tfvars` and the password from the `coder-admin-password` secret, which `task coder:admin:secrets` generates rather than accepts. The email and username are mirrored into `coder-admin-email` and `coder-admin-username` by `modules/prereqs`, so the owner identity survives without the repository; only the password's shell is left empty for the script to fill. It is idempotent by probing `GET /api/v2/users/first`, so it can be re-run against a claimed deployment without error.

The workspace template in `coder-templates/kubernetes` is pushed with `task coder:template:push`, which needs that session to exist first — and, for the pod template, needs `task image:mirror` to have run, since `var.image` is required and has no default. It exposes CPU, memory and home volume size as parameters, targets the workspace pool, runs as UID 1000 non-root, and removes the pod entirely on stop via `count = data.coder_workspace.me.start_count`.

Three details of that template are load-bearing rather than stylistic:

- **Objects are named from the workspace UUID, not from the owner and workspace names.** Both names are mutable, and the PVC name is ForceNew against a StorageClass with `reclaim_policy = "Delete"` — so a rename would delete the home volume and its disk on a green build, while the Deployment's selector is immutable and could not be updated at all. The UUID also keeps the `app.kubernetes.io/instance` label value inside its 63-character limit, which `coder-<owner>-<workspace>` could exceed at 71. The `com.coder.*` labels carry the names for `kubectl`, and `spec.hostname` carries the workspace name into the shell prompt.
- **`strategy { type = "Recreate" }`.** CPU and memory are mutable parameters, so changing either updates the pod template of a running workspace. A RollingUpdate would start the replacement before terminating the original, and it cannot mount the ReadWriteOnce home volume the outgoing pod still holds — a Multi-Attach error that never converges, under a `wait_for_rollout = false` that reports success anyway.
- **The image is a required variable holding a pinned tag, pulled `IfNotPresent`.** See [Image provenance](#image-provenance).

### Three templates

`coder-templates/` holds three, and users choose at create time:

| Template | Workspace is | Suits |
|---|---|---|
| `kubernetes` | a pod on the `workspaces` node pool | most work; fast start on the warm node, home volume persists |
| `gce` | a GCE instance on `workspace-snet-<id>` | anything a pod cannot do — Docker, kernel work, a whole machine |
| `gce-gpu-96gb` | a `g4-standard-48` on the same subnet and zone | GPU work — training, inference, CUDA |

The GCE template turns on capability the cluster cannot offer, and costs more attention for it:

- **The provisioner's identity is whichever pod runs it.** In community `coderd` runs provisioners
  in-process, so the template's `google` provider authenticates as `coderd` through the Workload
  Identity binding in `modules/k8s/main.tf`. In premium it is `provisioner-<id>`, bound to the
  chart's `coder-provisioner` service account in `modules/k8s/provisioner.tf`, and `coderd` holds
  neither the compute role nor actAs. There is no template-specific credential and no key.
- **A custom role, not `roles/compute.instanceAdmin.v1`.** `coderWorkspaceCompute_<id>` in
  `modules/prereqs` grants instance and disk verbs only. The predefined role is project-wide and would
  let `coderd` stop or delete the GKE nodes the control plane runs on.
- **Instances carry `workspace-vm-<id>`, which holds no roles.** It exists so the metadata server will
  mint an instance identity token, letting the agent use `auth = "google-instance-identity"` instead of
  a token in instance metadata that anyone with `compute.instances.get` could read. Attaching it needs
  `roles/iam.serviceAccountUser` for the provisioner's identity — attaching a service account is itself privileged.
- **No external IP.** Google API calls go over Private Google Access; the agent's own registration
  resolves the Coder URL through the private zone to the internal Gateway, so it never leaves the VPC.
- **A stop leaves the instance in place.** `desired_status` flips to `TERMINATED` rather than the
  resource being destroyed, because destroying it would take the boot disk. Stopped, a workspace costs
  only its disk; running, it costs that plus the instance — figures in the template's own README.
  **`task nodepool:stop` does not touch VM workspaces** — they are not on the node pool, so a
  forgotten running VM keeps billing.
- **Docker is installed by `startup.sh` at first boot, not baked into an image.** The template stays
  on the stock Ubuntu image family, so the engine arrives as five packages from Docker's own apt
  repository rather than as Ubuntu's `docker.io`, which ships neither `buildx` nor `compose` as
  first-class plugins and trails upstream. The section sits **after** the agent unit is started, for
  the reason the GPU section does: it is a repository fetch plus a package install over Cloud NAT,
  and anything ahead of the agent delays the workspace becoming reachable on an instance that bills
  throughout. It is guarded on `command -v docker` and every step is non-fatal, because the script
  re-runs on every boot and the file keeps `set -euo pipefail` — an abort after the agent is up
  would present as a broken boot rather than as a slow mirror.
- **`usermod -aG docker coder` is followed by a restart of `coder-agent.service`**, and the restart
  is the load-bearing half. Supplementary groups are read once at process start, and every
  `coder ssh` session is a child of the agent unit, which started before the `docker` group existed.
  Without the restart the user is in the group everywhere except the one place they use it, and
  `docker ps` fails on socket permissions until the workspace is stopped and started. The restart is
  conditional on the membership not already holding, so a reboot does not drop live sessions to fix
  nothing. `docker.service` is enabled by the package, so the engine survives a stop/start and the
  install does not repeat.
- **PyCharm only**, the same single `jetbrains` module as the Kubernetes template: a narrower
  surface means fewer things installing themselves into the boot disk on every start.

`gce-gpu-96gb` inherits all of that except the Docker install — its `startup.sh` has no Docker
section — keeping the identity model, the base64 `init_script`, the
family-form image reference, the `ignore_changes` and the single IDE module — and adds only what an
accelerator forces. **It needs no networking and no IAM work**, which is why the machine type is
`g4-standard-48` rather than the fractional `g4-standard-6`: that shape is offered in `us-central1-b`
alone, and this deployment's subnet, Cloud NAT and Cloud Armor allowlist are all regional, so
reaching it would have meant standing a second region's worth of egress up. The full shape — 48
vCPU, 180 GB, one RTX PRO 6000 Blackwell with 96 GB of VRAM — is in `europe-west1-b`, inside the
existing region. `coderWorkspaceCompute_<id>` already grants the disk and instance verbs Hyperdisk
needs, and `compute.acceleratorTypes.*` would be required only for a `guest_accelerator` block G4
does not use.

Five deltas, each an apply-time or boot-time failure if dropped:

- **`var.zone` defaults to `europe-west1-b`**, the zone every other workspace uses. `g4-standard-48`
  is offered in `-b` and `-c` but not `-d`.
- **`hyperdisk-balanced`, not Persistent Disk.** G4 rejects every PD type outright, so this is a
  hard requirement rather than a performance choice.
- **`on_host_maintenance = "TERMINATE"`.** GPU instances cannot live migrate and the provider
  default of `MIGRATE` is refused.
- **No `guest_accelerator` block.** The GPU is implicit in the machine type; `--accelerator` covers
  vWS licensing only.
- **`install-nvidia-driver = "TRUE"` in the instance metadata.** Belt-and-braces rather than
  load-bearing here: the `-nvidia-580` Deep Learning VM family ships the driver already loaded, and
  a real boot confirms it — the kernel logs `nvidia-modeset` 580.173.02 and the banner lands about
  12 seconds in, with no install and no reboot. The key is what would trigger a first-boot install
  on an image that does not ship one, and it costs nothing when the driver is already present.

The reboot a driver install would need is what the startup script is written around, even though
the current image does not take it. The agent unit is started **before** the
whole GPU section, so the workspace becomes reachable while the driver is still coming up rather
than after it; every GPU step is idempotent, because after an install the script would run twice; and the Ollama model
pull is its own `coder-gpu-demo.service` rather than a backgrounded command, since `startup.sh` runs
inside `google-startup-scripts.service` and systemd reaps that cgroup's survivors when it exits. An
`nvidia-smi` banner goes to the serial console because a workspace that registers with **no** GPU
looks healthy in the dashboard, and that banner is the only thing that tells the two apart.

Two operational consequences follow from the shape rather than from the code. **The instance is
Spot, and quota is why.** Standard G4 capacity draws on `GPUS_PER_GPU_FAMILY`
(`compute.googleapis.com/gpus_per_gpu_family`, carrying `gpu_family:NVIDIA_RTX_PRO_6000` as a
*dimension*, so searching the console for the family name finds nothing), which starts at zero — not
merely low — and whose increase is reviewed rather than granted. Spot draws on
`PREEMPTIBLE_NVIDIA_RTX_PRO_6000_GPUS`, which carries a non-zero default limit, so the template
builds on a project that has asked for nothing. The cost is certainty: Compute Engine can reclaim
the instance at any time, which is why these are described as ephemeral demo machines rather than as
workspaces to depend on. `instance_termination_action = "STOP"` keeps a reclaim survivable — the
boot disk persists and the workspace restarts — and `automatic_restart` must be `false`, because
Compute Engine rejects a Spot instance that asks otherwise. And **cost is a different order to the
rest of this document**, Spot discount notwithstanding; see [§13](#13-cost).

The startup script hands the agent's `init_script` over **base64-encoded**. Inlining it into
`bash -c` requires an escaping scheme that survives both Terraform and the shell, and getting it wrong
collapses the multi-line script onto one line — which is exactly what happened first time round, and
presents as `BINARY_DIR: unbound variable` on the serial console rather than as a quoting error.

One IDE module from the Coder registry attaches to the agent, carrying the same `count` so it does not outlive a stopped workspace:

| Module | Reaches the pod via | Needs |
|---|---|---|
| `jetbrains` (`PY`) | JetBrains Toolbox on the user's machine | **PyCharm Professional licence** — Community cannot act as a remote backend — and Toolbox 2.7+ |

`code-server` and `vscode-desktop` were dropped: the narrower surface means fewer things installing themselves into the home volume on every start. The GCE template carries the same single module for the same reason.

It does not open a port: the backend is installed into the pod over Coder's own tunnel, so `default-deny-ingress` on the workspaces namespace is untouched. The IDE backend downloads roughly 1–2 GB into `/home/coder` on first connect and persists there on the home volume.

Defaults are 2 cores / 4 GB, with 4 cores / 8 GB — JetBrains' comfortable floor for a remote backend, and the template's own maximum — available as options.

The defaults are chosen for density, not for comfort, because CPU request is what caps it. A workspace requests half its chosen CPU and all of its memory, so a 4-core / 8 GB workspace asks for 2000m and 8Gi; two of those need 4000m against the ~3431m an `e2-standard-4` has left after GKE's DaemonSets, so one workspace filled a node and `max_count = 3` on a single-zone pool capped the whole deployment at **three concurrent workspaces**. At 2 cores / 4 GB three fit per node, which is nine. Anyone running the PyCharm backend should raise both and accept a node to themselves.

The node pool no longer follows it all the way down. `min_count = 1`, with `initial_node_count` matching it, keeps one warm node so that starting the first workspace of the day skips a cold start — measured at ~85s for the node to boot and join, plus ~23s to pull the 393 MB workspace image with no layer cache. That pull is now regional rather than transatlantic; see below. `task nodepool:stop` is now the only thing that takes the pool to zero.

### Image provenance

Workspace pods pull `IfNotPresent` from a tag mirrored into this deployment's Artifact Registry, not from Docker Hub. Three things drove that:

- **Pulls share one source address.** Workspace nodes reach the internet through Cloud NAT, so the entire cluster presents a single IP to Docker Hub and shares its anonymous allowance of 100 pulls per six hours — the same shared-address problem that once made a per-IP Cloud Armor rate limit unworkable. `image_pull_policy = "Always"` spent one of those pulls on every workspace start.
- **`IfNotPresent` demands a pinned tag.** With a rolling tag the policy caches per node, so two workspaces on the same template version could run different images depending on where they scheduled. `var.image` therefore has no default and rejects `:latest`, and the registry sets `immutable_tags = true` so that re-mirroring onto a live tag fails rather than causing this quietly.
- **The mirror must select the architecture explicitly.** `task image:mirror` performs a registry-to-registry `docker buildx imagetools` copy of a resolved `linux/amd64` digest. The obvious `docker pull --platform linux/amd64 && docker tag && docker push` is silently wrong from an arm64 workstation: if that tag is already in the local image store the pull short-circuits, `--platform` is ignored, and an arm64 image is pushed with an exit status of 0. It surfaces later as `CrashLoopBackOff` with `exec format error` on a node. The script verifies the pushed index declares exactly `linux/amd64` before reporting success.

`coderd`'s Kubernetes service account holds namespaced Roles only — no cluster-wide permissions. These are created by the Helm chart via `serviceAccount.workspaceNamespaces` rather than by hand, so the verbs track whatever the chart version actually needs instead of a copy that silently drifts.

---

## 9. Security posture

| Control | Implementation |
|---|---|
| Pod Security Admission | `restricted` on `coder`, `baseline` on `coder-workspaces` |
| Workspace ingress | NetworkPolicy default-deny; workspaces need no inbound ports |
| Metadata server | Excluded from workspace egress, preventing node service account token theft |
| RFC1918 egress | Excluded from workspace egress; cluster DNS and the `coder` namespace are allowed explicitly |
| Workspace kernel isolation | GKE Sandbox (gVisor) on the `workspaces` pool; workspace pods set `runtimeClassName: gvisor` ([§5](#workspace-isolation-gke-sandbox)) |
| Node identity | Dedicated service account, not the default Compute Engine one |
| Workload Identity | Enabled cluster-wide; no service account keys |
| Shielded nodes | Secure boot, integrity monitoring |
| Perimeter | Cloud Armor: allowlisted sources permitted, everything else denied 403. No rate limit configured; per-IP keying is viable now that in-VPC callers no longer arrive from the Cloud NAT addresses |
| Image provenance | Workspace image mirrored into Artifact Registry with immutable tags; pods pull a pinned tag `IfNotPresent` |

Not implemented: Binary Authorization, VPC Service Controls, CMEK, audit log sink to BigQuery, and Coder's `CODER_EXTERNAL_TOKEN_ENCRYPTION_KEYS`. These are listed in the reference architecture and are appropriate for production, not for this lab.

---

## 10. Observability and alerting

GKE ships metrics and logs to Cloud Operations: `SYSTEM_COMPONENTS` metrics, `SYSTEM_COMPONENTS` and `WORKLOADS` logs, and Google Managed Prometheus enabled on the cluster. `coderd` serves its own Prometheus metrics on `:2112` (`CODER_PROMETHEUS_ENABLE`), scraped every 30s by the `PodMonitoring` in `charts/coder-prereqs`. Coder's own telemetry — the phone-home to coder.com — is disabled in community and enabled in premium; disabled is what produces the `telemetry disabled, unable to notify of security issues` line at startup.

`modules/monitoring` turns those metrics into alerts: one email notification channel and five `google_monitoring_alert_policy` resources (four in premium, which omits `coderd_no_provisioners`), addressed to `var.coder_admin_email`. The same channel receives a monthly project budget (`modules/monitoring/budget.tf`) — see [§13](#13-cost).

| Alert | Condition | For |
|---|---|---|
| Control plane down | `min_over_time(up{job="coder"}[5m]) == 0 or absent_over_time(up{job="coder"}[10m])` | 5m |
| Disconnected from PostgreSQL | `coder_pubsub_connected == 0` | 5m |
| No provisioner daemons | `coderd_provisionerd_num_daemons == 0` | 10m |
| API error rate above 5% | ratio of `coderd_api_requests_processed_total{code=~"5.."}` to all requests | 15m |
| Workspace builds failing | `coderd_workspace_latest_build_status{status="failed"}` | 15m |

Scope is the control plane itself. Node, load balancer and certificate health have their own console surfaces; these are the failures that mean Coder is broken while nobody is watching a dashboard.

### Why Cloud Monitoring policies, not a GMP Rules CRD

Managed Service for Prometheus offers a `Rules` CRD evaluated in-cluster by `rule-evaluator`, which is the more idiomatic Prometheus shape and would sit naturally alongside the `PodMonitoring` in `charts/coder-prereqs`. Its alerts go to an Alertmanager, though — which means deploying one and holding its configuration in a Secret in `gmp-public`. A `google_monitoring_alert_policy` with a `condition_prometheus_query_language` runs the same PromQL server-side and delivers to a native notification channel with none of that, and stays in Terraform with the rest of the stack.

The consequence is that `modules/monitoring` touches only the `google` provider. It reads nothing from the cluster, so it configures neither the `kubernetes` nor the `helm` provider and imposes no ordering on the phased apply in [§11](#11-phased-apply).

### Two things the queries cannot be written without

`up{job="coder"} == 0` alone is insufficient. If the pod is deleted rather than failing, the series stops existing instead of going to zero, and the alert falls silent exactly when the control plane is most gone — hence the `absent_over_time` half.

The error-rate ratio needs `or vector(0)` on its numerator. With no 5xx at all the numerator is an empty vector, the division returns no series, and the condition reads as healthy by accident rather than by evaluation. Its 15-minute window is also deliberate: Google documents ratio conditions producing false incidents when the duration is under twice the evaluation interval.

Every condition sets `disable_metric_validation = true`. Cloud Monitoring refuses to create a PromQL policy whose metric has no descriptor yet, and `coderd_*` descriptors appear only once the deployment has been scraped — without the flag the module cannot be applied before Coder is running, which is an ordering constraint rather than a real dependency, since a condition on a missing metric simply evaluates empty.

A new email notification channel is created `UNVERIFIED`. Google mails a confirmation link to the address and delivery does not begin until it is acknowledged; incidents appear in the console regardless.

---

## 11. Phased apply

The `kubernetes` and `helm` providers configure from GKE outputs, so they cannot evaluate before the cluster exists. `-target=module.<name>` resolves this: it restricts the graph, and because each module consumes the previous one's outputs, targeting `module.gke` implicitly includes `prereqs` and `network`. `module.k8s` falls outside the targeted graph for those phases, so neither provider is configured.

`modules/k8s` retains a `var.create` gate on every resource, left at its default of true and wired to nothing. It survives as a manual escape hatch, not as part of the phased sequence.

| Phase | Target |
|---|---|
| 1 | `module.prereqs` |
| 2 | `module.network` |
| 2b | `module.cloudsql` — empty unless `database_mode = "cloudsql"` |
| 3 | `module.gke` |
| 4-5 | `module.k8s` |
| 6 | `module.monitoring` |
| — | full graph, untargeted |

Each phase's plan is cumulative, because every module consumes the previous one's outputs, and the full graph adds only the root-level `google_secret_manager_secret_version.db_password` in `database.tf`, a dependent of `random_password.db` that no targeted phase reaches. `module.monitoring` is a phase only by convention: it depends on nothing in the cluster and could be applied at any point, but its alerts describe a control plane that has to exist first to be worth watching. DNS in particular resolves from phase 1 onward, because the address and its records are created in `modules/prereqs` (see [§4](#dns)).

Targeted applies also write only the outputs reachable from the targeted module, so most `terraform output` values are absent until the full graph has been applied.

`terraform apply -target` prints a *"resource targeting is for exceptional circumstances"* warning on every run. That is expected here. `task tf:apply` runs the untargeted graph; a clean no-op there confirms the phased sequence produced the same state the full graph would.

Two data sources in `modules/prereqs` (`google_project`, `google_compute_zones`) read through APIs that the same module enables, so they carry an explicit `depends_on` that defers the read to apply time. Without it, the first plan against a fresh project fails with `SERVICE_DISABLED`.

### The sequence in practice

`task setup` → `task prereqs` → register the nameservers at the registrar → `task all` → `task coder:bootstrap`.

`task setup` leads because a fresh project cannot skip it: it is the only thing that runs the API bootstrap below, and starting at `task prereqs` on a new project fails with `SERVICE_DISABLED` on a configuration that is entirely correct. It is idempotent and `task all` runs it again as its own first step, so the two entry points agree.

`task all` is `setup`, `prereqs`, `delegation:wait`, `infra`, `tf:apply`, `pod:wait`, `internal:wait`, `gateway:wait`, `curl:check`. It has no `k8s` step: by the time it reaches `tf:apply` the cluster exists, so the untargeted graph covers `module.k8s` along with the rest.

Four of those are waits rather than applies, because an apply returns as soon as the API accepts the change. `delegation:wait` polls five minutes for the registrar step, the one part of the sequence Terraform cannot perform. `pod:wait` blocks until `coderd` is Ready, `internal:wait` until the Coder URL answers 200 through the internal Gateway from a pod, and `gateway:wait` until `gateway:check` passes from the operator's machine — so the sequence gates on the paths a workspace agent and a browser actually use rather than on Terraform's last API call. The second is not implied by the first: `internal:wait` proves the regional certificate and load balancer, and says nothing about the global ones that `task bootstrap` and the dashboard need.

`curl:check` then closes it, and is the one step that reports rather than gates: it prints one path's full response. `curl` without `-f` exits 0 on a 5xx, so it shows the status and does not fail the run.

`tf:init` and `validate` are `run: once`. Every phase task carries `deps: [validate]` and `validate` carries `deps: [tf:init]`, and Task's default `run: always` collapses a repeated dependency only within a single task's own resolution — a `- task:` entry in `cmds` is a fresh invocation that brings its deps with it. Without `once`, `task all` re-initialises and re-validates once per phase.

### Owner bootstrap

The deployment starts with no users, and a template push needs a session, so `task coder:bootstrap` follows the apply: generate the owner password into Secret Manager, create the owner with it, ensure a session, apply the licence (premium only), mirror the workspace image into Artifact Registry, push the templates. Every step is re-runnable. It sits outside `task all` because it depends on DNS, TLS and a healthy load balancer, none of which the apply waits for.

### Health report

`task status` composes the individual checks — delegation, certificate, Gateway objects, the database, the pods in both namespaces via `scripts/pod-health.sh`, the public endpoint — into one screen, and runs every section even when an earlier one fails, because the first failure is usually explained by a later line. It exits 0 regardless: a report rather than a gate, so nothing can depend on it.

### Teardown

Both teardown tasks open by dropping the Coder CLI session — `coder logout` deletes it server-side, so it only works while the deployment is still up, and a token left in the keyring points at a deployment that no longer exists; on `destroy:lite`, which keeps the domain, the rebuild answers on the same URL and the CLI presents the stale token to the next template push. It is guarded and non-fatal, since the Coder CLI is optional tooling. The first Terraform-side step is then `task gateway:teardown`, and it is what lets either complete in one run. `charts/coder-prereqs` attaches the Cloud Armor policy to a backend service the GKE Gateway controller creates and owns — the `gkegw1-*` one — and `helm uninstall` returns when the API server accepts deletion of the Gateway CR, not when the controller has finished tearing the load balancer down. Terraform's ordering is already correct, but it reaches `google_compute_security_policy` while that backend service still references it, and GCP answers `resourceInUseByAnotherResource`. That is a rejection rather than a stall, so the resource's 30-minute delete timeout never applies and Terraform does not retry. The task therefore uninstalls the Coder and Gateway releases on their own — in premium the provisioner release goes with them, as a dependent of `helm_release.coder` — and polls with `scripts/gateway-teardown.sh` until nothing references the policy and no regional `gkegw1-*` backend service is left — the internal Gateway's regional target proxy holds the regional certificate and its load balancer occupies the proxy-only subnet, both of which later steps delete. The script is gcloud-only, for the same reason `kubectl` and `helm` are optional tools; a failed lookup is fatal rather than empty, because `gcloud compute backend-services list` answers an unreachable project with no rows and exit status 0 — indistinguishable from the success case, and reading it as "the policy is free" would wave the destroy straight into the error the script exists to prevent.

`task destroy` then targets `monitoring`, then `k8s`, then `gke` and `cloudsql` together in one step, then sweeps untargeted. The `cloudsql` target is not strictly required — the untargeted sweep reaches the instance, as does `-target=module.network`, since it is a dependent of the VPC — and the peering hazard behind it is already handled in the module by `REMOVE_PEERING` and `ABANDON` (see [§7](#7-data-layer)). It is there to make the ordering deterministic rather than to avoid a failure: the instance goes before the connection that carries its address, so a stalled teardown shows up ahead of the network step rather than inside it. It shares a step with `gke` because neither depends on the other: one destroy plan takes both down in parallel and saves a full Terraform run. Both `deletion_protection` flags on the instance have to be off for it to succeed, and that is the step's real gate. `task destroy:lite` is the same shape but ends at `-target=module.network`, which leaves `modules/prereqs` standing — targeting in a destroy plan reaches a target's *dependents*, never its dependencies. The DNS zone survives with its delegation intact, so a rebuild skips the registrar step. It preserves neither the database nor anything inside the cluster. Every workspace and the certificate go with `module.k8s`, so a rebuild still waits on Certificate Manager; the database and its users go with whichever module owns them — `module.k8s` in `in-cluster` mode, `module.cloudsql` in `cloudsql` mode, where the instance is not in the cluster at all and is reached again as a dependent of the VPC at the final step.

### Provider versions

All providers are constrained to current major versions and verified against the Terraform registry. For the root graph and its modules the constraint is the whole of the pinning: `.terraform.lock.hcl` is gitignored there, so each `terraform init` resolves within these ranges rather than reproducing a recorded version.

| Provider | Constraint |
|---|---|
| `hashicorp/google` | `~> 8.0` |
| `hashicorp/google-beta` | `~> 8.0` |
| `hashicorp/kubernetes` | `~> 3.0` |
| `hashicorp/helm` | `~> 3.0` |
| `hashicorp/http` | `~> 3.4` |
| `hashicorp/random` | `~> 3.6` |
| `coder/coder` | `~> 2.0` — workspace templates only |

**The three workspace templates are the exception, and their locks are committed.** A template lock is not a local artefact at all: `coder templates push` tars it into the template version, and coderd reads it to cache providers per version, so an untracked one makes a deployment input out of whatever the pushing machine happened to have on disk. That is not hypothetical — `kubernetes` was pushed carrying no lock while `gce` and `gce-gpu-96gb` shipped locks whose `h1:` hashes covered `darwin_arm64` alone, and the provisioner runs in-cluster on `linux_amd64` — inside coderd in community, in its own pods in premium —, where a lock holding only the workstation's platform fails provider verification outright rather than merely missing the cache. The fix is a lock carrying both platforms rather than no lock: with nothing to verify against, every build re-downloads instead, measured at 14–22s per build. All three were regenerated with `terraform -chdir=coder-templates/<name> providers lock -platform=linux_amd64 -platform=darwin_arm64`, which is also how they must be regenerated after any provider or module version change — and the push has to follow, because the lock ships in the tar rather than being read from the repository.

Three breaking changes across the google 6 to 8 and kubernetes 2 to 3 jumps affect this configuration. All are already accommodated:

| Change | Version | Status |
|---|---|---|
| `google_project_service.disable_on_destroy` lost its `true` default | google 7.0.0 | Set explicitly to `false` in `modules/prereqs`, which is also the safer behaviour: destroying the lab must not disable APIs the wider project relies on |
| `google_compute_subnetwork.enable_flow_logs` removed in favour of `log_config` | google 7.0.0 | `modules/network` uses `log_config` |
| Unversioned Kubernetes resource names deprecated | kubernetes 3.0.0 | Every Kubernetes resource uses the `_v1` suffix, in both `modules/k8s` and the workspace template |

Two further changes are benign here. `google_container_cluster.logging_config.enable_components` and `monitoring_config.enable_components` became sets in google 8.0.0 — only list-index references break, and nothing references them. `google_compute_global_forwarding_rule.load_balancing_scheme` changed its default to `EXTERNAL_MANAGED`, which is irrelevant because the GKE Gateway controller creates the forwarding rule, not Terraform.

### API bootstrap

`google_project_service` cannot enable the APIs that `google_project_service` itself depends on. `task setup` closes that gap by enabling three APIs directly with `gcloud`:

| API | Why it must precede Terraform |
|---|---|
| `serviceusage.googleapis.com` | The API that enables other APIs |
| `cloudresourcemanager.googleapis.com` | Required to read and modify project configuration |
| `compute.googleapis.com` | Enablement propagates slowly; the most common first-run failure |

Every other API the stack uses is declared in `var.services` in `modules/prereqs/variables.tf` and enabled by Terraform. The Taskfile deliberately does not duplicate that list, so the two cannot drift.

All are set `disable_on_destroy = false`, so tearing down the lab does not disable services other work in the project may depend on.

This and the environment checks in `task deps` are the whole of `task setup`. It deliberately does not run `terraform init` — every phase task reaches `tf:init` through `validate`, so a phase initialises whether or not setup ran — and it does not install the commit hooks, because setup is on the path of `task all` and a deploy has no business registering git hooks.

---

## 12. Divergences from the reference architecture

| Reference architecture | This build | Reason |
|---|---|---|
| Cloud SQL, regional HA, private IP | Private-IP Cloud SQL at lab sizing (`ZONAL`, no PITR); `database_mode = "in-cluster"` falls back to PostgreSQL via Helm | Only the HA sizing diverges — `REGIONAL` with PITR is a tfvars edit. The in-cluster mode is the variable's default and the no-cost path; the example tfvars selects `cloudsql` |
| `coder-prod` / `coder-nonprod` / Shared VPC | Single project | Lab scope |
| 3 node pools incl. provisioner, optional GPU | 2 pools in community; premium adds the `provisioner` pool | External provisioners need a Premium licence |
| `n4-standard-16` workspaces, up to 100 nodes | `e2-standard-4`, 1 to 3, one zone | Lab scope; `node_pools` is a map, so production sizing is a variable change. The pool keeps one warm node rather than scaling to zero |
| `coderd` 4 x (4 vCPU, 12 GB) at 3,000 users ([sizing](https://coder.com/docs/install/plan/sizing/3k-users/)) | 1 (community) or 3 (premium) x 500m request / 2000m limit / 4Gi | Fits the lab machine type |
| GKE Ingress + `BackendConfig` | Gateway API + `GCPBackendPolicy` | Modern path; carries the same timeout and Cloud Armor settings |
| Pre-existing DNS zone | Zone created by this stack | Self-contained; adds the NS delegation gate |
| OIDC SSO from day one | Built-in password auth | Deferred; Secret Manager shell already provisioned |
| External Secrets Operator | Terraform-managed Kubernetes secrets | Fewer moving parts at this scale |

Retained from the reference architecture without change: regional Standard cluster with private nodes, Dataplane V2, Workload Identity with no keys, static control pool, wildcard certificate via Certificate Manager, `timeoutSec: 86400`, trusted proxy headers, Pod Security Admission split, and the position that IAP must not front Coder.

---

## 13. Cost

**A budget watches the bill.** `google_billing_budget` in `modules/monitoring` sets a monthly budget of
`budget_amount` (in `budget_currency`, defaults in `variables.tf`) on this project alone, and emails the
alert address at 50%, 90% and 100% of actual spend and when spend is forecast to pass 100%. It alerts and
nothing more: it never stops spending, and billing data lags by hours. Being scoped to one project, it
needs only the project's Owner or Editor to create, not a role on the billing account.

**No figures here, deliberately.** Prices move, and a number repeated across the repository goes
stale everywhere except the one place someone remembers to update — which is what happened to the
workspace figure this section used to carry. Cost lives in exactly two places: the two VM template
READMEs, [`gce`](../coder-templates/gce/README.md#cost) and
[`gce-gpu-96gb`](../coder-templates/gce-gpu-96gb/README.md#cost), which are also where the
`coder_metadata` shown on a workspace page comes from. For everything else — the cluster itself —
price your own region and configuration in the
[pricing calculator](https://cloud.google.com/products/calculator).

What is worth recording is the *shape* of the bill, since that is what the design decides and it
does not change when the prices do:

| Item | Runs | Notes |
|---|---|---|
| Control pool | always, while the cluster exists | Three `e2-standard-4` on a regional cluster — the largest standing line. Collapsing it to one zone via `node_locations` cuts it by two thirds, at the HA posture in [§5](#5-compute) |
| Regional GKE control plane fee | always | Flat, and continues through `task nodepool:stop` — the cluster still exists |
| NAT addresses, load balancer | always | Static, small, and reserved whether or not anything is served |
| Workspace pool | one warm node, more while workspaces run | `min_count = 1` keeps one node; the autoscaler drains anything above it once no workspace runs. The warm node is a deliberate purchase: one node's standing cost to remove a ~2 minute wait from the first start of the day |
| Provisioner pool | premium only, while the cluster is up | The provisioner Deployment runs continuously, so the pool never reaches zero on its own despite `min_count = 0`; `task nodepool:stop` parks it so it does |
| Cloud SQL | `cloudsql` mode only | `db-g1-small` under `coder_edition = "community"`; premium selects `db-custom-1-3840`, several times more and also the floor for `REGIONAL` |
| VM workspaces | while running, plus disk while stopped | **Outside the cluster entirely.** `task nodepool:stop` does not reach them |

Three consequences follow, and they matter more than any figure:

**A stopped GPU workspace is not a free one.** It still bills for its Hyperdisk, 200 GB by default,
and `gce-gpu-96gb` is by a wide margin the most expensive thing this deployment can create.
`task coder:workspaces` is the check; stopping from the dashboard is the control, and deleting is
what actually stops the disk.

**Node counts are per zone.** `min_count = 1` / `max_count = 3` on the pinned single-zone workspace
pool means one node to three. Spread across three zones the same numbers mean three to nine — the
trap worth remembering whenever a pool has no `single_zone` or `node_locations`.

**Destroying between sessions is the real control**, since it is the only thing that removes the
control plane fee. See the shutdown options below for why nightly teardown is nonetheless
impractical.

### Out-of-hours shutdown

```bash
task nodepool:stop                    # every pool -> 0, Coder offline
task nodepool:start                   # restore declared sizes
task nodepool:resize -- 2 workspaces  # one pool, any count
```

`nodepool:stop` resizes every pool in the cluster, discovered from the API rather than from a hard-coded list, so a pool added to `node_pools` is covered without touching the script. The workspace pool usually holds just its warm node — the autoscaler drains anything above `min_count` once no workspace is running — and resizing it explicitly takes that node too and evicts anything still up, which is the point of an evening shutdown.

It uses `gcloud` rather than Terraform, deliberately. Terraform's declared `node_count` is left untouched, so `terraform plan` reports drift while the lab is down — and `nodepool:start` simply runs `task gke`, restoring the pools by reconciling exactly that drift. Shutting down never edits the source of truth for what "up" means.

Manually resizing an autoscaling pool is permitted here; the autoscaler simply takes over again once pods are pending. **That is why premium parks the provisioners first.** They are a Deployment, so emptying their pool leaves their pods Pending and the autoscaler adds a node straight back. `scripts/provisioner-scale.sh` scales the `coder-provisioner` Deployment to zero before the resize, recording its replica count in a `coder-gcp/parked-replicas` annotation, and `nodepool:start` restores that count once `task gke` has the pools back — no licence step needed, since `coderd` is already licensed. Verified live: five minutes after a stop, every pool, `provisioner` included, was still at zero. In community there is no Deployment and both steps are no-ops, decided by the edition without asking kubectl. In premium a kubectl that cannot reach the cluster fails the step, since treating it as "no Deployment" left the provisioners parked behind a green `nodepool:start`.

Counts are per zone, as everywhere else here, so a count of 1 restores three nodes.

Persistent volumes and the database survive a stop; running workspaces do not. Overnight and at weekends this reclaims most of the node cost, but the control plane fee continues while the cluster exists, as do disks and reserved addresses.

Nightly `task destroy` would remove the control plane fee too, but is impractical: Certificate Manager re-provisioning has taken 15–30 minutes each morning here before Coder is reachable again, and Google documents a range extending to a few hours. `task destroy:lite` does not change that — it keeps the DNS zone and its delegation, but the certificate lives in `modules/k8s` and is destroyed with the rest. What it saves is the registrar step, not the morning wait.

Pinning the workspace pool to one zone makes its limits literal: `min_count = 1` / `max_count = 3` is one node to three. Were the pool still spread across three zones those same numbers would mean three nodes to nine — the trap worth remembering whenever a pool has no `single_zone` or `node_locations`.

The warm node is a deliberate purchase: one node's standing cost to remove a ~2 minute wait from the first workspace start after an idle period. `task nodepool:stop` reclaims it out of hours.
