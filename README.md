# Coder on GKE

Terraform for a [Coder](https://coder.com) control plane on GKE Standard, with developer workspaces running as pods on a separate autoscaling node pool.

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for the as-built architecture — what this Terraform creates, and why.

This is a **demo lab** build. It follows the architecture's topology but not its sizing: `e2-standard-4` control and workspace nodes, two node pools, in-cluster PostgreSQL rather than Cloud SQL. Every value is a variable, so the production figures in the architecture remain reachable from the same code.

![Architecture: developer traffic enters through Cloud DNS and a global external ALB fronted by Cloud Armor, reaches coderd via Gateway API on the control node pool, and workspaces run as pods on an autoscaling pool or as off-cluster GCE VMs, all egressing through Cloud NAT](docs/architecture.png)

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
| `modules/gke` | Regional GKE Standard cluster, node pools driven by one map variable |
| `modules/k8s` | Namespaces, StorageClass, PostgreSQL, Coder, Certificate Manager, Cloud Armor, network policies |
| `modules/monitoring` | Email notification channel and the Cloud Monitoring alert policies watching `coderd` |
| `charts/coder-prereqs` | Gateway API objects: Gateway, HTTPRoute, GCPBackendPolicy, HealthCheckPolicy, PodMonitoring |
| `coder-templates/kubernetes` | Workspace-as-pod template, pushed with `task coder:template:push` after `task coder:admin-secrets` and `task coder:init` create the owner account |
| `coder-templates/gce` | Workspace-as-GCE-VM template, pushed with `task coder:template:push:gce`. For work a pod cannot do |
| `environments/dev.tfvars` | Lab sizing and project configuration |

## Usage

```bash
task                # list all tasks
task init           # preflight, bootstrap APIs, hooks, terraform init
task prereqs        # phase 1
task nameservers    # delegate these at the registrar before continuing
task infra          # phases 2, 3 and 6, then cluster credentials
task k8s            # phases 4-5
task apply          # full graph, untargeted
```

Only two seams in that sequence need a human: delegating the zone at the registrar after
`task prereqs`, and fetching cluster credentials after the GKE cluster exists. `task infra` is
everything between them — `network`, `gke` and `monitoring` in one targeted apply, followed by
`task credentials` — and it refuses to start until `task delegation-check` passes. The individual
phase tasks remain, and running them one at a time is equivalent:

```bash
task network        # phase 2
task gke            # phase 3
task credentials
task monitoring     # phase 6
```

`task all` runs the whole sequence, with a wait at each end of it. After `task prereqs` it polls
for the delegation for five minutes, printing the nameservers to register on every attempt, so a
domain you can register inside that window carries straight on; otherwise it stops there, because
`task infra` will not start until the zone is delegated. Register the nameservers it printed and
run it again — the earlier phases replay as no-ops. It has no `task k8s` step of its own: by that
point the cluster exists, so the untargeted `task apply` covers `module.k8s` along with the rest.

Its last two steps are waits rather than applies. `task pod-wait` blocks until the coderd pods are
Ready — mostly a formality, since the Helm release already waited, but it means a control plane
that is down is named as such instead of surfacing as a strange HTTP status in the next step.

`task armor-wait` then holds for five minutes until the NAT hairpin returns 200 — the path every
workspace agent uses, which needs Cloud Armor propagated to the edge, the load balancer serving
and the certificate issued. The applies above finish when the API accepts them and wait for none
of that. **On a first build this step will often go red over a perfectly good apply**, because
Certificate Manager issuance runs to 15–30 minutes here, and Google documents up to a few
hours. Re-run `task armor-check` before reading it
as a failure: a 000 means the certificate is still coming, a 403 means the allowlist is genuinely
wrong.

`task destroy` tears down innermost-first; `task destroy:lite` is the same teardown stopped short
of `prereqs`, so the zone stays delegated and the rebuild is `task infra → k8s → apply` with no
registrar step. Both confirm once, then run unattended.
`task status` summarises the health of a running deployment in one screen — delegation,
certificate, Gateway, the pods in both namespaces and the public endpoint — with every section
reported even when an earlier one fails. `task gcp-auth` refreshes both sets of Google
credentials when they expire.

That leaves the infrastructure up but the deployment unusable: Coder starts with no users at all,
and `coder templates push` needs a session. `task coder:bootstrap` finishes the job, running four
tasks that are each re-runnable on their own:

```bash
task coder:admin-secrets     # generate the owner password into Secret Manager
task coder:init              # create the owner account with it
task workspace-image:mirror  # copy the workspace image into Artifact Registry
task coder:template:push     # register the workspace template
```

The mirror step is not optional for pod workspaces: `var.image` is required and the push passes the
Artifact Registry tag, so skipping it leaves a template that pushes cleanly and then fails to pull.
`task coder:template:push:all` pushes both templates. Create and remove workspaces with
`task coder:create -- <name> --template <kubernetes|gce>` and `task coder:delete -- <name>`.
Rich parameters have to be passed explicitly when there is no TTY, e.g.
`--parameter machine_type=e2-standard-2 --parameter disk_size=50` — `--yes` skips the confirmation
prompt but not the parameter prompts.

Both are re-runnable. `coder:init` probes `GET /api/v2/users/first` to tell an unclaimed deployment from a claimed one, and `coder:admin-secrets` refuses to add a second password version behind an account already using the first. `task coder:admin-password` copies the password to the clipboard rather than printing it.

Every Terraform task passes through anything after `--`, so no Taskfile change is needed for ad-hoc flags:

```bash
task prereqs -- -auto-approve
task apply   -- -auto-approve -refresh=false
task gke     -- -replace='module.gke.google_container_node_pool.default["control"]'
task all     -- -auto-approve      # reaches every phase
```

The exception is `--yes`, which skips the confirmation on `destroy`, `destroy:lite`, `clean:state`
and `coder:delete`. It is a Task flag rather than a Terraform one, so it goes *before* the task
name — `task --yes destroy` — and without it those tasks cancel outright when stdin is not a
terminal, rather than running unattended.

`task init` is idempotent. It checks the required CLIs and credentials, enables the three bootstrap APIs Terraform cannot enable for itself, installs the pre-commit hooks, and runs `terraform init`. Every other API is owned by `modules/prereqs`.

`task test:ci` is the full verification gate and is what CI should call.

`task nodepool:stop` scales all node pools to zero out of hours and `task nodepool:start` restores them. See [§13](docs/ARCHITECTURE.md#13-cost).

> **`task clean` deliberately leaves Terraform state alone.** There is no remote backend, so `terraform.tfstate` is the only record of what exists in GCP — deleting it while resources are live orphans them rather than removing them. State deletion lives behind `task clean:state`, which prompts and refuses while the state still manages resources. `task destroy` is what you actually want.

### DNS delegation is a manual, blocking step

`modules/prereqs` creates the public zone, but a new zone is authoritative for nothing until its nameservers are registered at the domain's registrar. Certificate Manager cannot validate its DNS authorization until that delegation resolves, and the certificate sits in `PROVISIONING` indefinitely with no useful error.

```bash
task nameservers        # the NS records to register
task delegation-check   # compares expected against what actually resolves
task delegation-wait    # the same check, polled for five minutes
```

Do this after `task prereqs` and before `task infra`, which runs the same check as its first step
and stops rather than building a cluster whose certificate cannot be issued. `task status` reports
it too, as its first section.

`task delegation-wait` is the one to run straight after registering the nameservers, in a second
window while `task infra` waits — and it is the form `task all` uses on this step for the same
reason. Propagation is not instant, so a single check a few seconds after
the registrar accepts the change is expected to fail without meaning anything. Only the delegation
is retried — a missing managed zone is a state no amount of waiting changes, so it still fails
immediately.

### Edition drives the coderd replica count

`coder_edition` in `environments/dev.tfvars` is `community` or `premium`, validated to reject anything else, and the replica count follows from it — **one for community, three for premium**, the latter being Coder's validated-architecture floor.

Extra replicas only buy availability if they can coordinate, and that coordination is licensed — see [§5](docs/ARCHITECTURE.md#scheduling). Licensing the deployment is a one-word change:

```hcl
coder_edition = "premium"
```

`coder_replicas` overrides the pairing and is null by default. Note that at one replica `coderd` is a single point of failure alongside the in-cluster database: draining its node interrupts the dashboard and API until it reschedules.

### Phased applies use `-target`

Each phase is a `terraform apply -target=module.<name>`, because the `kubernetes` and `helm` providers configure from GKE outputs and cannot evaluate before the cluster exists — see [§11](docs/ARCHITECTURE.md#11-phased-apply) for the mechanism.

Two consequences to expect. Terraform prints a *"resource targeting is for exceptional circumstances"* warning on every phase; that is expected here, not a fault, and `task apply` on the untargeted graph is the check — a clean no-op confirms the phases produced the same state. And a targeted apply writes only the outputs reachable from its module, so most `terraform output` values are absent until `task apply` has run.

## Requirements

`task all` needs Terraform >= 1.9, `gcloud` with application-default credentials, `dig` and [Task](https://taskfile.dev) itself — and nothing else. `task deps` checks exactly that set and fails on any of them.

Everything else is contributor tooling, reported as absent rather than fatal and each naming the task it blocks. `kubectl` and `helm` are deliberately **not** required: the `kubernetes` and `helm` providers authenticate with a `google_client_config` token rather than a kubeconfig, so no phase of the apply shells out to either binary. `kubectl` is needed by the operational tasks, `helm` by `task test:all`, `git` and `pre-commit` by the commit hooks, and `shellcheck` by `task lint` and by the commit hook of the same name. `gitleaks` is the exception to the naming: `task lint` needs it on the PATH but `check-tools.sh` does not report on it, because the commit hook is a remote pre-commit repo that installs its own copy. `task init` skips hook installation when `pre-commit` is absent rather than failing, so a deploy never stops over tooling it does not use.

[Graphviz](https://graphviz.org) is optional and needed only to regenerate the architecture diagram; the rendered PNG is committed, so nothing in the apply depends on it.

The [Coder CLI](https://coder.com/docs/install) is an optional extra, needed only by the `coder:` tasks — the owner bootstrap, template pushes and workspace creation. `task deps` reports it as absent rather than failing, because nothing in the infrastructure apply uses it.

Docker is optional on the same terms. `task workspace-image:mirror` is the one task that uses it — a registry-to-registry copy, so Docker provides `buildx imagetools` and its credential helper rather than building or storing anything locally — but `task coder:bootstrap` checks for a running daemon as a precondition, before the mirror step it wraps. That check passes when the image is already mirrored, since the mirror is skipped then and Docker is not needed. `task deps` warns separately when the client is installed but the daemon is not running.

### Provider versions

| Provider | Constraint | Locked |
|---|---|---|
| `hashicorp/google` | `~> 8.0` | 8.1.0 |
| `hashicorp/google-beta` | `~> 8.0` | 8.1.0 |
| `hashicorp/kubernetes` | `~> 3.0` | 3.2.1 |
| `hashicorp/helm` | `~> 3.0` | 3.3.0 |
| `hashicorp/http` | `~> 3.4` | 3.6.1 |
| `hashicorp/random` | `~> 3.6` | 3.9.0 |
| `coder/coder` | `~> 2.0` | workspace template only |

All are current major versions. The breaking changes these constraints imply, and how the code accommodates them, are in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md#provider-versions).
