# Coder on GKE

Terraform for a [Coder](https://coder.com) control plane on GKE Standard, with developer workspaces running as pods on a separate autoscaling node pool.

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for the as-built architecture — what this Terraform creates, and why.

This is a **demo lab** build. It follows the architecture's topology but not its sizing: `e2-standard-4` control and workspace nodes, two node pools (three in premium, which adds one for external provisioners), and a lab-sized private-IP Cloud SQL instance — `database_mode` swaps that for an in-cluster PostgreSQL release. Every value is a variable, so the production figures in the architecture remain reachable from the same code.

![Architecture: developer traffic enters through Cloud DNS and a global external ALB fronted by Cloud Armor, reaches coderd via Gateway API on the control node pool, and workspaces run as pods on an autoscaling pool or as off-cluster GCE VMs including a GPU VM shape, all egressing through Cloud NAT; in-VPC callers resolve the Coder URL through a private zone to a regional internal Gateway, and pod agents dial coderd's in-cluster Service](docs/architecture.png)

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
| `modules/k8s` | Namespaces, StorageClass, PostgreSQL, Coder, Certificate Manager (global and regional), Cloud Armor, the split-horizon private DNS zone, network policies |
| `modules/monitoring` | Email notification channel, the Cloud Monitoring alert policies watching `coderd`, and a monthly budget on the project |
| `charts/coder-prereqs` | Gateway API objects: Gateway, HTTPRoute, GCPBackendPolicy, HealthCheckPolicy, PodMonitoring |
| `coder-templates/kubernetes` | Workspace-as-pod template, pushed with `task coder:template:push` after `task coder:admin:secrets` and `task coder:init` create the owner account |
| `coder-templates/gce` | Workspace-as-GCE-VM template, pushed with `task coder:template:push:gce`. For work a pod cannot do |
| `coder-templates/gce-gpu-96gb` | The same VM template with one NVIDIA RTX PRO 6000 Blackwell attached, pushed with `task coder:template:push:gce-gpu-96gb`. Runs on Spot capacity, whose GPU quota has a non-zero default |
| `environments/dev.tfvars.example` | The per-deployment values — project, region, domain, owner identity, database mode and edition — as placeholders. **Copy it to `environments/dev.tfvars` before running anything** — that path is gitignored and is what the Taskfile reads. Lab sizing lives in `variables.tf` as defaults. Use another name and pass `TFVARS=environments/<name>.tfvars`; every task reads from that file |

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
phase tasks depend on `tf:init`, so Terraform itself is initialised either way — which is exactly why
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
- **`internal:wait` and `gateway:wait`, its last gating steps, can still go red over a good apply** while
  a certificate is still issuing — 15–30 minutes here, up to a few hours per Google. Re-run
  `task internal:check` or `task gateway:check` before reading it as a failure; each says which layer
  is not there yet.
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

Each has a README of its own — [`kubernetes`](coder-templates/kubernetes/README.md),
[`gce`](coder-templates/gce/README.md), [`gce-gpu-96gb`](coder-templates/gce-gpu-96gb/README.md) —
covering its parameters, its caveats and, for the two VM templates, what it costs per hour. Those
are what Coder renders in the workspace-creation UI, so they are written for the person picking a
template rather than for whoever deployed the stack.

`task bootstrap` pushes all three. Push one on its own with `task coder:template:push`,
`task coder:template:push:gce` or `task coder:template:push:gce-gpu-96gb`.

```bash
task coder:create -- <name> --template <kubernetes|gce|gce-gpu-96gb>
task coder:workspaces      # list them and their state
task coder:delete -- <name>
```

The pod template needs its image mirrored first — `var.image` is required and has no default — which
is why `task bootstrap` runs `image:mirror` before the push. See
[§8](docs/ARCHITECTURE.md#8-identity-and-templates) for what each template provisions.

Docker is real on the `gce` template rather than aspirational: `startup.sh` installs the engine from
Docker's own apt repository at first boot, after the agent is up, and adds `coder` to the `docker`
group — so `docker run` works without `sudo` on a fresh workspace. It is installed rather than baked
into the image, so the first boot is slower than the ones after it; the mechanics are in
[§8](docs/ARCHITECTURE.md#8-identity-and-templates).

#### GPU workspaces are ephemeral

`gce-gpu-96gb` is a `g4-standard-48` — 48 vCPU, 180 GB of memory and one NVIDIA RTX PRO 6000
Blackwell with 96 GB of VRAM — and it is a **demo machine, not somewhere to keep work**.

- **It runs on Spot.** Compute Engine can reclaim it at any time, with little or no warning. Use it
  to show a GPU working; keep nothing on it you would mind losing. Code lives in git, as with the
  plain `gce` template.
- **A reclaim stops the instance rather than deleting it**, so the disk survives and the workspace
  restarts from the dashboard. You lose what was in memory, not what was on disk.
- **It is the most expensive thing here by a wide margin**, Spot discount included, and
  `task nodepool:stop` does not reach it. A *stopped* one still bills for its 200 GB disk. Delete
  the workspace when the demo is done. The current per-hour figures live in
  [the template's own README](coder-templates/gce-gpu-96gb/README.md#cost), which is also where the
  dashboard's cost metadata comes from.
- **It comes with the GPU stack ready**: NVIDIA driver, CUDA and PyTorch from the Deep Learning VM
  image, `nvtop` for watching the card, and Gemma 4 31B pulled into Ollama on first boot. The model
  pull is 19 GB and runs in the background, so the workspace is usable well before it finishes.

Spot is also what makes the template work at all on a fresh project: standard GPU capacity needs a
quota increase, Spot does not. See [§8](docs/ARCHITECTURE.md#8-identity-and-templates) for how
the instance is built and why.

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
applies the instance on its own, `task cloudsql:status` reports the instance and the sidecar's log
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
`task coder:workspaces` first. In premium the stop parks the external provisioners first and the start
restores them — otherwise their pods would pull the autoscaled provisioner pool straight back up. **GCE VM workspaces are not on a node pool** and keep billing
regardless — `nodepool:stop` takes the cluster to zero and leaves every VM workspace running, which
is a mild waste for a `gce` one and an expensive one for `gce-gpu-96gb`, whose `g4-standard-48`
carries a full RTX PRO 6000. Stopping the pools is not stopping the deployment: check
`task coder:workspaces` and stop any VM workspace from the dashboard as well. Costs are in
[§13](docs/ARCHITECTURE.md#13-cost).

### Edition drives the coderd replica count

`coder_edition` is `community` or `premium`, validated to reject anything else, and the replica count follows from it — **one for community, three for premium**, the latter being Coder's validated-architecture floor. It defaults to `community` in `variables.tf`; set it in your tfvars to change it.

Extra replicas only buy availability if they can coordinate, and that coordination is licensed — see [§5](docs/ARCHITECTURE.md#scheduling). Licensing the deployment is two lines in `environments/dev.tfvars`, which is git-ignored:

```hcl
coder_edition = "premium"
coder_license = "<licence JWT>"
```

Premium also moves every build out of `coderd` onto external provisioner pods on their own tainted `provisioner` node pool, and turns on the licensed features: AI Gateway, telemetry, 90-day audit, connection and Boundary log retention, and a 22:00 Europe/London default quiet-hours schedule. Terraform refuses to plan premium without a licence but never stores it, and `task bootstrap` applies it to Coder from the tfvars.

`coder_replicas` overrides the pairing and is null by default. Note that at one replica `coderd` is a single point of failure (alongside the database, in `in-cluster` mode): draining its node interrupts the dashboard and API until it reschedules.

## Requirements

`task all` needs Terraform >= 1.10, `gcloud` with application-default credentials, `dig`, [Task](https://taskfile.dev) itself and `kubectl`. `task deps` fails on the first four. `kubectl` is reported rather than required, because the apply itself never uses it — but `task all` ends on two waits, `pod:wait` and `internal:wait`, that do, so without it the run fails straight after a successful apply. `kubectl` also needs gcloud's `gke-gcloud-auth-plugin` component (`gcloud components install gke-gcloud-auth-plugin`) to authenticate to GKE; without it every `kubectl` call fails the same way. Premium bootstrap also needs `jq`.

Everything else is contributor tooling, reported as absent rather than fatal and each naming the task it blocks. `kubectl` and `helm` are deliberately **not** required: the `kubernetes` and `helm` providers authenticate with a `google_client_config` token rather than a kubeconfig, so no phase of the apply shells out to either binary. `kubectl` is needed by the final waits of `task all`, by the operational tasks and by `coder:license` in premium, `jq` by `coder:license` in premium, `helm` by `task test:all`, `git` and `pre-commit` by the commit hooks, and `shellcheck` by `task lint` and by the commit hook of the same name. `gitleaks` is the exception to the naming: `task lint` needs it on the PATH but `check-tools.sh` does not report on it, because the commit hook is a remote pre-commit repo that installs its own copy.

[Graphviz](https://graphviz.org) is optional and needed only to regenerate the architecture diagram; the rendered PNG is committed, so nothing in the apply depends on it.

The [Coder CLI](https://coder.com/docs/install) is an optional extra, needed only by the `coder:` tasks — the owner bootstrap, template pushes and workspace creation. `task deps` reports it as absent rather than failing, because nothing in the infrastructure apply uses it.

Docker is optional on the same terms. `task image:mirror` is the one task that uses it — a registry-to-registry copy, so Docker provides `buildx imagetools` and its credential helper rather than building or storing anything locally — but `task coder:bootstrap` checks for a running daemon as a precondition, before the mirror step it wraps. That check passes when the image is already mirrored, since the mirror is skipped then and Docker is not needed. `task deps` warns separately when the client is installed but the daemon is not running.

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

**For the root graph the constraint is all there is.** `.terraform.lock.hcl` is gitignored there, so `terraform init` resolves afresh within these ranges on each machine and two machines can land on different patch versions. `terraform version` reports what a given checkout actually resolved, and is the thing to compare when a plan differs for no visible reason.

**The workspace templates are pinned, and their locks are committed.** A template lock ships inside the template version that `coder templates push` uploads, so leaving it untracked would let the pushing machine's filesystem decide what a deployment runs — and a lock recording only that machine's platform fails provider verification on the `linux_amd64` provisioner in-cluster. All three carry `linux_amd64` and `darwin_arm64`; regenerate with `terraform -chdir=coder-templates/<name> providers lock -platform=linux_amd64 -platform=darwin_arm64` and re-push. See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md#provider-versions).
