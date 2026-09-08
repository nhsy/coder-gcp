# Coder on GKE

Terraform for a [Coder](https://coder.com) control plane on GKE Standard, with developer workspaces running as pods on a separate autoscaling node pool.

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for the as-built architecture — what this Terraform creates, and why.

This is a **demo lab** build. It follows the architecture's topology but not its sizing: `e2-standard-4` control and workspace nodes, two node pools, and a lab-sized private-IP Cloud SQL instance — `database_mode` swaps that for an in-cluster PostgreSQL release. Every value is a variable, so the production figures in the architecture remain reachable from the same code.

![Architecture: developer traffic enters through Cloud DNS and a global external ALB fronted by Cloud Armor, reaches coderd via Gateway API on the control node pool, and workspaces run as pods on an autoscaling pool or as off-cluster GCE VMs including a GPU VM shape, all egressing through Cloud NAT](docs/architecture.png)

The diagram is generated from [`docs/architecture.dot`](docs/architecture.dot) — edit that and re-render rather than editing the PNG. Run it **from the repository root**, since the icon paths are relative to the working directory:

```bash
dot -Tpng -Gdpi=144 docs/architecture.dot -o docs/architecture.png
```

Icons under `docs/icons/` are the official Google Cloud and Kubernetes sets, vendored so the render needs nothing but Graphviz.

## Layout

| Path | Purpose |
|---|---|
| `modules/prereqs` | Project APIs, public DNS zone, Artifact Registry, service accounts, Secret Manager |
| `modules/network` | VPC, subnets with pod/service secondary ranges, proxy subnet, Cloud NAT with static IPs |
| `modules/cloudsql` | Private-IP Cloud SQL instance, its Private Service Access peering, database and user. Empty unless `database_mode = "cloudsql"` |
| `modules/gke` | Regional GKE Standard cluster, node pools driven by one map variable |
| `modules/k8s` | Namespaces, StorageClass, PostgreSQL, Coder, Certificate Manager, Cloud Armor, network policies |
| `modules/monitoring` | Email notification channel and the Cloud Monitoring alert policies watching `coderd` |
| `charts/coder-prereqs` | Gateway API objects: Gateway, HTTPRoute, GCPBackendPolicy, HealthCheckPolicy, PodMonitoring |
| `coder-templates/kubernetes` | Workspace-as-pod template, pushed with `task coder:template:push` after `task coder:admin-secrets` and `task coder:init` create the owner account |
| `coder-templates/gce` | Workspace-as-GCE-VM template, pushed with `task coder:template:push:gce`. For work a pod cannot do |
| `coder-templates/gce-gpu-96gb` | The same VM template with one NVIDIA RTX PRO 6000 Blackwell attached, pushed with `task coder:template:push:gce-gpu-96gb`. Needs GPU quota, which is zero by default |
| `environments/dev.tfvars.example` | The per-deployment values — project, region, domain and owner identity — as placeholders. **Copy it to `environments/dev.tfvars` before running anything** — that path is gitignored and is what the Taskfile reads. Lab sizing lives in `variables.tf` as defaults. Use another name and pass `TFVARS=environments/<name>.tfvars` |

## Usage

```bash
cp environments/dev.tfvars.example \
   environments/dev.tfvars # first: your project, region, domain and owner email
task setup                 # once per clone: dependency checks and the bootstrap Google APIs
task prereqs               # APIs, DNS zone, static IP, Artifact Registry, service accounts
task all                   # everything else, then two health waits
task status                # confirm DNS, certificate, Gateway, database, pods and endpoint
task bootstrap             # owner account, CLI session, workspace image, all three templates
task ui                    # copy the owner password and open the dashboard
```

**Start with the copy.** `environments/dev.tfvars` is gitignored — it names the project, region, DNS
zone and owner identity of one particular deployment, so only the `.example` is committed. The
Taskfile reads those values straight out of that path with `awk`, so without the file every one of
them resolves to an empty string and the tasks fail without naming the cause. `project`, `region`
and `dns_domain` have no defaults at all, so terraform refuses to plan without them; set
`coder_admin_email` too, since it is yours. Everything else is a default in `variables.tf` and works
unchanged. Keep a deployment under another name with `TFVARS=environments/<name>.tfvars`.

That is the whole deployment. `task` on its own lists every task, and
[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) explains what each phase builds and why.

**`task setup` is not optional on a fresh project, and `task prereqs` will not do it for you.** The
phase tasks depend on `tf-init`, so Terraform itself is initialised either way — which is exactly why
`task setup` no longer runs it. What setup does that nothing else does is `task deps` and
`scripts/enable-apis.sh`, and the second is the chicken and egg:
`modules/prereqs` enables the project's APIs through Terraform, which cannot happen until Service
Usage, Cloud Resource Manager and Compute are already on. The script turns on exactly those three
with `gcloud` and waits for them to propagate. It is idempotent, and `task all` runs `setup` as its own first step, so the
two entry points agree.

Three things to expect on a first run:

- **The registrar step is the only part that is not Terraform's.** `task all` polls five minutes
  for the delegation; register inside that window and it carries on, otherwise it stops there and
  you run it again.
- **`armor-wait`, its last gating step, can still go red over a good apply** while the certificate is still
  issuing — 15–30 minutes here, up to a few hours per Google. Re-run `task armor-check` before
  reading it as a failure: 000 means the certificate is still coming, 403 means the allowlist is
  genuinely wrong.
- **`task bootstrap` is separate** (it is `coder:bootstrap`, aliased) because `task all` leaves a
  deployment with no users, and it needs DNS, TLS and a healthy load balancer that the apply does
  not wait for.

`task destroy` tears down innermost-first; `task destroy:lite` stops short of `prereqs`, keeping
the zone delegated so a rebuild needs no registrar step. Both open by uninstalling the Gateway
objects and waiting for GKE to release the Cloud Armor policy attached to the backend service it
owns — without that wait the policy delete is rejected as still in use and the teardown needs a
second run. Both destroy `module.cloudsql` explicitly before their last step, so the instance goes
before the peering it draws its address from — ordering rather than necessity, since the module
already sets the deletion policies that let the peering go with it.

`task test:ci` is the full verification gate and what CI calls.

> **`task clean` deliberately leaves Terraform state alone.** There is no remote backend, so `terraform.tfstate` is the only record of what exists in GCP — deleting it while resources are live orphans them rather than removing them. State deletion lives behind `task clean:state`, which prompts and refuses while the state still manages resources. `task destroy` is what you actually want.

### Coder templates

Three, chosen when a workspace is created:

| Template | Workspace is | For |
|---|---|---|
| `kubernetes` | a pod on the `workspaces` node pool | most work — fast start on the warm node, home volume persists |
| `gce` | a GCE VM on its own subnet | what a pod cannot do: nested virtualisation, Docker, kernel work |
| `gce-gpu-96gb` | the same VM with one NVIDIA RTX PRO 6000 Blackwell | GPU work — training, inference, CUDA |

`task bootstrap` pushes all three. Push one on its own with `task coder:template:push`,
`task coder:template:push:gce` or `task coder:template:push:gce-gpu-96gb`.

```bash
task coder:create -- <name> --template <kubernetes|gce|gce-gpu-96gb>
task coder:workspaces      # list them and their state
task coder:delete -- <name>
```

The pod template needs its image mirrored first — `var.image` is required and has no default — which
is why `task bootstrap` runs `workspace-image:mirror` before the push. See
[§8](docs/ARCHITECTURE.md#8-identity-and-templates) for what each template provisions.

#### Before the first GPU workspace

`gce-gpu-96gb` is `g4-standard-48` — 48 vCPU, 180 GB of memory and one full RTX PRO 6000 Blackwell
with 96 GB of VRAM — and three things about it are worth knowing before creating one, because
`task bootstrap` pushes the template whether or not the project can build from it:

- **Quota is the first failure, and it is not a code fault.** A project starts at a limit of
  **zero** for this GPU family, so the build is rejected at instance creation — observed, not
  predicted:

  ```
  Quota 'GPUS_PER_GPU_FAMILY' exceeded.  Limit: 0.0 in region europe-west1
    metric     = compute.googleapis.com/gpus_per_gpu_family
    dimensions = map[gpu_family:NVIDIA_RTX_PRO_6000 region:europe-west1]
  ```

  The metric is **`GPUS_PER_GPU_FAMILY`**, with the family as a *dimension* — it will not be found
  by searching the console for `NVIDIA_RTX_PRO_6000` as a metric name. The global
  `GPUS_ALL_REGIONS` applies as well. Both are increase requests rather than settings.

  Two tasks cover it:

  ```bash
  task gpu-quota                  # current limit, whether you may ask, any pending request
  task gpu-quota-request          # file the increase -- one GPU, which is what one VM needs
  task gpu-quota-request -- 2     # or a different count
  ```

  Run `task gpu-quota` first. `increase eligible : True` means the request is worth filing; an
  `ineligibilityReason` of `NOT_ENOUGH_USAGE_HISTORY` or `NO_VALID_BILLING_ACCOUNT` means it is
  not, and no amount of retrying changes that. After filing, the same task shows the request's
  preferred against granted value — **a request is not a grant**, and going from zero on a recently
  released GPU family is reviewed rather than auto-approved.

  `gpu-quota-request` prompts, because a quota preference **cannot be deleted** once created —
  Google does not support it — so there is no undo. It files exactly what the console's
  **Edit quota** files; neither route is privileged. If it stalls, quote the request's `traceId` in
  a support case.

  **Deliberately not Terraform.** `google_cloud_quotas_quota_preference` does exist in the pinned
  provider, but a green apply means the request was *filed*, not granted — `granted_value` stays 0
  while `reconciling` is true — and its delete is a no-op, since Google does not support deleting a
  quota preference at all. A resource that reports success for something that has not happened and
  cannot be destroyed does not belong in the graph.
- **It shares `europe-west1-b` with everything else**, so nothing about the network, the
  identity or the failure domain differs from a plain `gce` workspace. `g4-standard-48` is offered
  in both `-b` and `-c` — checked against the API, since the GPU locations page lists only `-c` and
  is out of date — but not in `-d`, so the zone is still a real constraint, just not a separate
  one.
- **It costs substantially more than the `e2-standard-2` VM workspaces [§13](docs/ARCHITECTURE.md#13-cost)
  is written around**, and the usual mitigations do not apply: accelerator-attached machine types
  earn no sustained-use discount, `task nodepool:stop` does not reach a VM workspace at all, and a
  *stopped* one still bills for its Hyperdisk, which defaults to 200 GB here. Price the shape in
  the [pricing calculator](https://cloud.google.com/products/calculator) for your region before
  leaving one running overnight, and stop it from the dashboard when you are done.

The first start is also slower than a `gce` one. The Deep Learning VM image installs its NVIDIA
driver on first boot and then **reboots**, so the startup script runs twice and the instance is
unusable for 3–5 minutes in between; the agent unit is started before any of the GPU work, so the
workspace goes healthy while `nvidia-smi` is still coming up, and the model pull that follows runs
as its own unit in `journalctl -u coder-gpu-demo` rather than in front of the agent.

### The database

`database_mode` in `environments/dev.tfvars` is `in-cluster` or `cloudsql`. The variable defaults to
`in-cluster` — PostgreSQL as a Helm release in the `coder` namespace, on a PVC pinned to one zone —
but this lab's tfvars selects `cloudsql`, so the system of record is a private-IP Cloud SQL instance
in `modules/cloudsql`, reached from `coderd` through a Cloud SQL Auth Proxy sidecar:

```hcl
database_mode = "cloudsql"    # comment out to fall back to the in-cluster release
```

The lab sizing beside it is `ZONAL` with no point-in-time recovery; `REGIONAL` and PITR are the
production shape and are two edits away. `coderd` is unchanged by the switch — both modes hand it the
same `coder-db-url` secret and differ only in the host inside it — but **nothing migrates between the
two**, in either direction, so switching a live deployment starts an empty database. `task cloudsql`
applies the instance on its own, `task cloudsql-status` reports the instance and the sidecar's log
together, and `task status` includes the same line. See
[§7](docs/ARCHITECTURE.md#7-data-layer) for why the proxy is a sidecar and why the instance never
gets a public IP.

### Node pool scaling

```bash
task nodepool:stop                    # every pool to zero, Coder offline
task nodepool:start                   # restore the declared sizes
task nodepool:resize -- 2 workspaces  # one pool, any count
```

Persistent volumes and the database survive a stop; running workspaces do not, so check
`task coder:workspaces` first. **GCE VM workspaces are not on a node pool** and keep billing
regardless — `nodepool:stop` takes the cluster to zero and leaves every VM workspace running, which
is a mild waste for a `gce` one and an expensive one for `gce-gpu-96gb`, whose `g4-standard-48`
carries a full RTX PRO 6000. Stopping the pools is not stopping the deployment: check
`task coder:workspaces` and stop any VM workspace from the dashboard as well. Costs are in
[§13](docs/ARCHITECTURE.md#13-cost).

### Edition drives the coderd replica count

`coder_edition` is `community` or `premium`, validated to reject anything else, and the replica count follows from it — **one for community, three for premium**, the latter being Coder's validated-architecture floor. It defaults to `community` in `variables.tf`; set it in your tfvars to change it.

Extra replicas only buy availability if they can coordinate, and that coordination is licensed — see [§5](docs/ARCHITECTURE.md#scheduling). Licensing the deployment is a one-word change:

```hcl
coder_edition = "premium"
```

`coder_replicas` overrides the pairing and is null by default. Note that at one replica `coderd` is a single point of failure alongside the in-cluster database: draining its node interrupts the dashboard and API until it reschedules.

## Requirements

`task all` needs Terraform >= 1.9, `gcloud` with application-default credentials, `dig` and [Task](https://taskfile.dev) itself — and nothing else. `task deps` checks exactly that set and fails on any of them.

Everything else is contributor tooling, reported as absent rather than fatal and each naming the task it blocks. `kubectl` and `helm` are deliberately **not** required: the `kubernetes` and `helm` providers authenticate with a `google_client_config` token rather than a kubeconfig, so no phase of the apply shells out to either binary. `kubectl` is needed by the operational tasks, `helm` by `task test:all`, `git` and `pre-commit` by the commit hooks, and `shellcheck` by `task lint` and by the commit hook of the same name. `gitleaks` is the exception to the naming: `task lint` needs it on the PATH but `check-tools.sh` does not report on it, because the commit hook is a remote pre-commit repo that installs its own copy.

[Graphviz](https://graphviz.org) is optional and needed only to regenerate the architecture diagram; the rendered PNG is committed, so nothing in the apply depends on it.

The [Coder CLI](https://coder.com/docs/install) is an optional extra, needed only by the `coder:` tasks — the owner bootstrap, template pushes and workspace creation. `task deps` reports it as absent rather than failing, because nothing in the infrastructure apply uses it.

Docker is optional on the same terms. `task workspace-image:mirror` is the one task that uses it — a registry-to-registry copy, so Docker provides `buildx imagetools` and its credential helper rather than building or storing anything locally — but `task coder:bootstrap` checks for a running daemon as a precondition, before the mirror step it wraps. That check passes when the image is already mirrored, since the mirror is skipped then and Docker is not needed. `task deps` warns separately when the client is installed but the daemon is not running.

### Provider versions

| Provider | Constraint |
|---|---|
| `hashicorp/google` | `~> 8.0` |
| `hashicorp/google-beta` | `~> 8.0` |
| `hashicorp/kubernetes` | `~> 3.0` |
| `hashicorp/helm` | `~> 3.0` |
| `hashicorp/http` | `~> 3.4` |
| `hashicorp/random` | `~> 3.6` |
| `coder/coder` | `~> 2.0` |

All are current major versions. `coder/coder` is used by the workspace templates only, never by the root graph. The breaking changes these constraints imply, and how the code accommodates them, are in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md#provider-versions).

**The constraint is all there is.** `.terraform.lock.hcl` is gitignored everywhere, so `terraform init` resolves afresh within these ranges on each machine and two machines can land on different patch versions. `terraform version` reports what a given checkout actually resolved, and is the thing to compare when a plan differs for no visible reason.
