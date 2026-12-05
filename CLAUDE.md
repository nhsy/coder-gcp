# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Terraform for a [Coder](https://coder.com) control plane on GKE Standard, with developer workspaces as pods on a separate autoscaling node pool. `docs/ARCHITECTURE.md` is the as-built reference and explains *why* for most of what follows — read the relevant section before changing infrastructure behaviour.

This is a **demo lab** build: it follows the reference architecture's topology but not its sizing. Every value is a variable, so production figures stay reachable from the same code.

## Commands

Everything goes through [Task](https://taskfile.dev); `task` alone lists the lot.

| Command | Purpose |
|---|---|
| `task setup` | One-time setup: dependency checks and the bootstrap Google APIs. Idempotent, and the first step of `task all`. `terraform init` comes from `tf:init`, which every phase task already pulls in through `validate` — deliberately separate. |
| `task all` | The whole deployment. Stops at the registrar step on a fresh domain; run it again after delegating. |
| `task status` | Health of a running deployment in one screen. A report, not a gate — always exits 0. |
| `task bootstrap` | Alias of `coder:bootstrap`: owner account, session, the licence in premium, workspace image, all three templates. Outside `task all`. |
| `task lint` | `terraform fmt -check`, `tflint --recursive`, `gitleaks dir`, `shellcheck scripts/*.sh tests/*.sh coder-templates/*/*.sh` |
| `task test` | `terraform validate` + `terraform plan` |
| `task test:all` | `task test` plus Helm lint/template of `charts/coder-prereqs` |
| `task test:ci` | `lint` + `test:all` — the full gate, and what a CI job should call (the repo carries no CI config) |
| `task clean` | Provider caches, lock artefacts, `.tmp`. Deliberately leaves state alone, and the three committed template locks with it. |
| `task destroy` | Tear everything down, innermost first. Confirms once, then unattended. |
| `task destroy:lite` | The same, stopped short of `prereqs` — the delegated zone survives. |

There is no Terraform unit test suite — verification is `validate` + `tf:plan` + Helm rendering. Shell scripts whose behaviour is worth pinning get a regression test in `tests/*.test.sh`, run by `task test:all` against a stubbed CLI on `PATH`, so it touches no cluster or project. To check a single module in isolation, target it: `task tf:plan -- -target=module.gke`.

**Every terraform task passes through anything after `--`**, so ad-hoc flags need no Taskfile change:

```bash
task prereqs -- -auto-approve
task tf:apply -- -auto-approve -refresh=false
task gke     -- -replace='module.gke.google_container_node_pool.default["control"]'
task all     -- -auto-approve      # CLI_ARGS is global, so this reaches every phase
```

**`--yes` is the exception to that rule and goes *before* the task name.** It skips a Task-level
`prompt:` — `destroy`, `destroy:lite`, `clean:state`, `coder:delete` — and is a Task flag, not a
terraform one, so `task destroy -- --yes` hands `--yes` to terraform and fails. Write
`task --yes destroy`. Without it a prompted task cancels outright when stdin is not a terminal
rather than running unattended, which is what keeps them out of scripts by accident.

Operational helpers worth knowing before reaching for raw `kubectl`/`gcloud`: `task status`, `task ui`, `task credentials`, `task gcp:auth`, `task coder:logs`, `task coder:events`, `task gateway:status`, `task cert:status`, `task cloudsql:status`, `task pod:wait`, `task coder:admin:password`, `task internal:check`, `task internal:wait`, `task gateway:check`, `task gateway:wait`, `task curl:check`, `task nodepool:stop|start|resize`.

`task status` is the first thing to run against a deployment that is misbehaving. It composes the individual checks into one screen — delegation, certificate, Gateway objects, the database, the pods in both namespaces via `scripts/pod-health.sh`, and the public endpoint — and every section runs even when an earlier one fails, because the first failure is usually explained by a later line. It is a report, not a gate: it exits 0 regardless, so nothing can depend on it. `pod-health.sh` is the one part that judges rather than lists, and it treats Running-but-not-all-containers-ready as unhealthy — the case the `STATUS` column reads as fine.

The `coder:` namespace mostly wraps the Coder CLI rather than `kubectl`: `task coder:bootstrap`, `task coder:admin:secrets`, `task coder:admin:password`, `task coder:init`, `task coder:login`, `task coder:session`, `task coder:license`, `task coder:template:push|list|versions|push:all`, `task coder:create|delete`, `task coder:workspaces`. These are clients of the control plane's **public API**, so they need DNS, TLS and a session token and only work once `task gateway:check` passes. Three exceptions need kubeconfig: `coder:logs` and `coder:events` are `kubectl` outright, and `coder:license` uses `kubectl` and `jq` in premium to restart provisioners that connected before the licence. `coder` is an optional dependency in `scripts/check-tools.sh`: absent is reported, not fatal, because nothing in the infrastructure apply needs it.

**`check-tools.sh` treats "required" as "the Terraform phases of `task all` cannot run without it", and nothing weaker.**
That makes the required set three tools — `terraform`, `gcloud`, `dig`. Everything else is reported
as absent and names the task it blocks — including `kubectl`, which `task all`'s closing waits need,
so a machine without it gets a complete apply and then a failed `pod:wait`. `curl` (`gateway:wait`,
`curl:check`) and `tflint` (`task lint`, the commit hook) are not checked at all. Four entries repay a second look:

- **`dig` is required**, because `delegation-check.sh` resolves NS records with it and `task infra` runs that check before its apply — so a missing `dig` stops `task all` midway rather than at the preflight.
- **`kubectl` and `helm` are not.** The `kubernetes` and `helm` providers authenticate with a `google_client_config` token rather than a kubeconfig, so no apply phase ever shells out to either binary; `kubectl` is needed only from `pod:wait` onward. `get-credentials.sh` fetches credentials *for* `kubectl` using `gcloud`, which is not the same as needing `kubectl` installed.
- **`git` and `pre-commit` gate commits, not applies**, so they are optional and reported as absent rather than fatal. `task setup` does not register the hooks: setup is on the path of `task all`, and a deploy that installs commit hooks as a side effect of standing up infrastructure has contributor tooling on the deployment path.
- **`docker` is checked twice, and the second check is the one that matters.** `command -v docker` proves only that the client binary exists, and the client is a separate program from the daemon every mirror command talks to — so a stopped Docker Desktop passes the presence test and then fails at the first `docker buildx` call. `check-tools.sh` therefore also runs `docker info` and warns, non-fatally; `coder:bootstrap`'s precondition is where a stopped daemon actually has to stop something.

### Bootstrapping the owner account

`task all` leaves a deployment with **no users**, and `coder templates push` needs a session, so the stack is not usable until:

```
task coder:admin:secrets → task coder:init → task coder:session → task coder:license → task image:mirror → task coder:template:push → task coder:template:push:gce → task coder:template:push:gce-gpu-96gb
```

**`task coder:bootstrap` — aliased to `task bootstrap` — is that chain in one task**, and it is re-runnable rather than
once-only, which is the reason it can exist as a task at all. Seven of the eight steps were
already idempotent; the mirror was not, because the registry sets `immutable_tags = true` and a
second mirror of a live tag fails at the push. `image:mirror` therefore carries a
`status:` guard that skips a tag already present in the registry. That loses nothing —
re-mirroring onto a live tag is exactly what the immutable registry forbids — and bumping
`WORKSPACE_IMAGE_TAG` changes the reference the guard tests, so a genuine bump still runs.

**The Docker check is a `precondition:` on `coder:bootstrap`, not just the one inside
`mirror-image.sh`.** The script tests `docker info` too, but at step five — by which point
`coder:init` has created the owner account and, in premium, `coder:license` has applied the
licence, so the chain half-completes and a stopped daemon reads
as a bootstrap fault. Re-running is safe, so this is legibility rather than correctness. The
condition is `describe || docker info`, deliberately: `image:mirror` skips on that same
`describe`, so an already-mirrored tag never touches Docker, and demanding a running daemon there
would block a bootstrap that has no use for one. Docker is required only when the mirror will
actually run.

**The chain passes `--yes` to all three template pushes.** `coder:template:push`,
`coder:template:push:gce` and `coder:template:push:gce-gpu-96gb` leave the flag to `CLI_ARGS` so an
interactive push still confirms, but
`coder templates push` asks `Upload "<dir>"? (yes/no)` when it is absent — and on a non-terminal
stdin that does not hang, it dies with a bare `error: EOF` after the preceding steps have already
run. A chain whose whole point is being re-runnable cannot end on a prompt.

**`coder:session` is in the chain because `coder:init` only leaves a session behind on the run
that creates the account.** It probes `GET /api/v2/users/first` and returns early on an
already-claimed deployment — correct for its own job, and it means the pushes were reached with
whatever session the CLI happened to be holding. After a destroy and rebuild that is a token for a
database that no longer exists, so the first push died with *"You are signed out or your session
has expired"* **after** the account steps had run, which reads as a bootstrap fault rather than an
expired login. `scripts/coder-session.sh` probes with `coder templates list` — the call the push
itself makes, so it fails for the same reasons — and only then mints one from the `coder-admin-password`
secret, by environment and `--use-token-as-session`, never `--token`, which would put the
credential in `ps`. A valid session costs one API call. **A session only counts if `coder whoami` names this deployment's URL**: the CLI holds one session for one deployment, and a working session for another would pass the probe and send the licence and every template push there. A mismatch is replaced, which signs the CLI out of the other deployment locally.

**It pushes `gce` and `gce-gpu-96gb` as well as `kubernetes`**, because the VM path is provisioned by
Terraform whether or not the template exists — the custom role, the no-roles service account and the
Private Google Access subnet are all applied by `task all`. Stopping at the pod template leaves that
infrastructure built and unreachable from the UI, which reads as a broken deployment rather than an
unpushed template.

**`gce-gpu-96gb` is the one push whose builds can fail for reasons outside the deployment.** The
other two need only what `task all` created; this one needs Spot G4 capacity in the zone, which can
run out, and draws on `PREEMPTIBLE_NVIDIA_RTX_PRO_6000_GPUS` — a quota with a non-zero default, so a
fresh project can build from it (see the GPU path below). Pushing it unconditionally is the
deliberate choice: the alternative is a template whose absence has to be explained, where a build
rejected for capacity explains itself, and the README's GPU note carries the consequence.

`coder login` doubles as the first-user bootstrap when given the `CODER_FIRST_USER_*` environment, which is what `scripts/coder-init.sh` does. Two things make it safe to re-run: it probes `GET /api/v2/users/first` first (404 = unclaimed, 200 = already owned, anything else = a reachability fault worth reporting rather than a user worth creating), and `coder-admin-secrets.sh` refuses to add a second password version, since rotating the secret behind an existing account only puts the two out of step.

**The password is resolved into a variable before `coder login`, never inline in its environment prefix.** Bash does not apply `set -e` to a command substitution in an assignment prefix when the command has a command word, so the inline form swallowed a failed Secret Manager lookup: it printed the error, set an empty password, and ran `coder login` anyway — which, given no password, falls back to *prompting* for one. A bootstrap that cannot read its credential has to stop, not ask, and an interactive prompt is the worst possible failure for a task meant to run unattended. The lookup failure is now fatal, and `password`, `email` and `username` are each checked for emptiness before the call, because the CLI prompts for whichever is missing rather than failing.

The split of where the credentials live is deliberate. **The password is generated into Secret Manager and never typed** — `modules/prereqs` creates its shell but no version, because a `google_secret_manager_secret_version` would mean somebody chose the value and it exists in a file or in state. (**`coder-db-password` is the one *credential* shell Terraform fills**, from `database.tf` — the reasoning is the same rule applied to a different value, and is set out in the Cloud SQL seam section below. The Premium licence has no secret at all — see the premium section below.) The email and username are the opposite: configuration rather than credentials, authoritative in `environments/dev.tfvars`, with Terraform writing them into their secrets so the owner identity is recoverable without the repository. Edit the tfvars, re-run `task prereqs`, and the secrets follow — they cannot drift.

That leaves the two values read two ways, which is intended: the Taskfile pulls them from the tfvars file with `awk` like `PROJECT` and `DOMAIN`, so `task coder:init` works after a targeted apply, while `modules/prereqs` consumes the same variables through `prereqs.tf`. The password reaches the CLI **by environment, never as a flag**: `--first-user-password` on a command line is visible in `ps` to every user on the machine.

These tasks are deliberately outside `task all`: they depend on DNS, TLS and a healthy load balancer, none of which the infrastructure apply waits for.

## Applying: the phased sequence

```
task setup → prereqs → (delegate at registrar) → infra → k8s → tf:apply
```

Two seams in that sequence are what the phase boundaries are for: DNS delegation at the registrar after `prereqs`, the only step that needs a human, and `task credentials` once the cluster exists, which `infra` runs itself. Nothing separates `network`, `cloudsql`, `gke` and `monitoring`, so **`task infra` is the four of them in one targeted apply followed by `task credentials`**. `module.cloudsql` is empty in `in-cluster` mode (the variable's default; the example tfvars selects `cloudsql`), so carrying it there costs a line of plan output and keeps `infra` one task for both database modes rather than a branch. It runs `task delegation:check` as its first command and stops there if the zone is not delegated — targeting is cumulative, so without that gate `infra` would create the zone and carry straight on past the one step in the sequence that is not Terraform's to do, and the omission would not surface until `task k8s` left a certificate in `PROVISIONING`.

The gate is a command rather than a `preconditions:` entry deliberately: Task suppresses a precondition's own output in favour of its `msg:`, and this script's output is the useful part — it prints expected and resolved nameservers side by side, and distinguishes an undelegated zone from one that does not exist yet.

**`task all` runs that sequence** — `setup → prereqs → delegation:wait → infra → tf:apply → pod:wait → internal:wait → gateway:wait → curl:check`. It carries no `k8s` step: targeting `module.k8s` exists only to keep the `kubernetes` and `helm` providers out of the graph until the cluster they configure from exists, and by that point `infra` has built it and run `task credentials`, so the untargeted apply covers `module.k8s` with everything else. A targeted apply immediately followed by the same work untargeted is one apply too many. The `task k8s` phase remains for running the sequence by hand, where stopping between layers is the point. On a fresh domain it stops at the registrar step rather than completing: delegate the zone, run it again, and the earlier phases replay as no-ops. Two invocations, which is the shape the manual step forces on any single-command path.

`delegation:wait` is what makes that stop workable rather than merely correct. `prereqs` creates the zone, so this is the first moment the nameservers exist — and since the check prints the expected set on every poll, it hands the operator the values to register *and* a five-minute window to register them in — which is why no task exists to print them alone. `task prereqs` already ends on them in Terraform's own `Outputs:` block, and `delegation:check` prints expected against resolved, which is the more useful pair. An already-delegated domain passes on the first poll and costs nothing. **The polling form is the right one here precisely because propagation is not instant** — a single check seconds after the registrar accepts the change fails without meaning anything, which on this path would look like `task all` rejecting a delegation that was just made. `infra` still runs its own single-shot `delegation:check` immediately afterwards; it is a no-op on this path, and it is what gates `task infra` when run on its own.

**`pod:wait`, `internal:wait` and `gateway:wait` close the sequence, and none is Terraform reaching a desired state.** `pod:wait` blocks until every pod matching `app.kubernetes.io/name=coder` is Ready. It is there for the error message rather than for the wait: `helm_release.coder` leaves `wait` at its default of true, so a clean apply has already waited for exactly this and the check passes at once. What it catches is the paths that do not go through a fresh apply — a pod rescheduled after the apply returned, or a re-run of `task all` over an existing deployment. Without it, a coderd that is not serving reaches `internal:check` as a 502 through the internal Gateway and reads as a load balancer fault; `pod:wait` names the pod instead. It waits on `coderd` alone deliberately — PostgreSQL is a `helm_release` with `atomic = true`, so Terraform has already waited for it, and coderd cannot become Ready without it in any case.

**`internal:wait` and `gateway:wait` then gate, for the mirror-image reason.** Every apply above returns as soon as the API accepts the change, but the internal path only works once the private zone answers, the regional certificate has issued and the internal load balancer is serving — none of which the apply waits for, and all of which a workspace agent needs. **Both waits are needed because neither implies the other**: `internal:wait` proves the regional certificate and load balancer, `gateway:wait` the global certificate, the external load balancer and Cloud Armor from the operator's IP — the path `task bootstrap` and the dashboard use. The old single `armor:wait` proved the global path as a side effect of the hairpin; once agents left the hairpin, `curl:check` and `task bootstrap` would have met an unissued certificate with nothing ahead of them gating on it. **Either can still end `task all` red over a green apply**: Certificate Manager issuance runs to 15–30 minutes here and Google documents up to a few hours, and the fifteen-minute windows are deliberately not stretched to cover that — a wait long enough to always pass would be long enough to hide a genuine fault. Re-run `task internal:check` or `task gateway:check`; each names the layer that is not there yet. **Only "not yet" is retried**: `gateway:wait` stops at once on a 403 from Cloud Armor or a missing A record, because those are configuration faults a wait would only hide. **`task status` does not run `internal:check`** — the probe creates a pod on the workspace pool, which can block for minutes or scale a node up when the pool is parked, and `status` is a read-only report.

**`curl:check` closes the sequence and is the only step that reports rather than gates**: it prints one path's full response. `curl` without `-f` exits 0 on a 5xx, so it shows the status without failing the run. **It takes its path from `CLI_ARGS` but ignores anything not starting with `/`.** `CLI_ARGS` is global, so `task all -- -auto-approve` reaches this task too and would otherwise curl `https://<domain>-auto-approve` — which does not resolve, and `curl -sS` exits non-zero on that, failing `task all` at its last step over a flag meant for terraform.

The individual phase tasks all remain, and running them one at a time is equivalent:

```
task setup → prereqs → (delegate) → network → cloudsql → gke → credentials → k8s → monitoring → tf:apply
```

Reach for that when you want to stop between layers and look at something.

**Teardown is two tasks of identical shape, differing only in their last command.** Both drop the Coder CLI session, then run `task gateway:teardown`, then target `monitoring`, then `k8s`, then `gke` and `cloudsql` together in one step — so neither mirrors `infra` — and then `task destroy` sweeps untargeted while **`task destroy:lite` targets `module.network`**. The `cloudsql` target is redundant on paper, since both final commands reach the instance as a dependent of the VPC, and it is there for ordering rather than for correctness: the instance goes before the peering that carries its address, so a stall shows up ahead of the network step rather than inside it. It shares a step with `gke` because neither depends on the other — one destroy plan takes the cluster and the instance down in parallel, which saves a full Terraform run, and the cost is that a Cloud SQL stall is read from the same output as the cluster's. The peering itself is already handled inside the module — `deletion_policy = "REMOVE_PEERING"` on `google_service_networking_connection`, and `ABANDON` on `google_sql_user`, since a PostgreSQL role that owns objects cannot be dropped through the API — so this is not the Cloud Armor situation, where the wait is what makes the teardown complete at all. What does gate the step is `cloudsql_deletion_protection`. Targeting in a destroy plan reaches the target's *dependents*, never its dependencies, so `prereqs` survives `destroy:lite`. That is the entire difference, and it is worth a second task because the DNS zone survives with it: its nameservers do not change, so the rebuild is `task infra → k8s → tf:apply` with no registrar step — the one part of the sequence that is not Terraform's to do. `task destroy` forfeits that, along with the static IP, the Artifact Registry and its mirrored image, and the Secret Manager shells.

**Both teardowns drop the Coder CLI session before anything else.** `coder logout` deletes the
session server-side, so it has to run while the deployment is still up — after the teardown there is
no server left to delete it from, and the token would sit in the OS keyring pointing at a
deployment that no longer exists. That matters most for `destroy:lite`, which keeps the domain: the
rebuild answers on the same URL, the CLI presents the stale token, and the first template push of
the next `coder:bootstrap` fails. It is guarded on `command -v coder` and non-fatal, because the
Coder CLI is optional tooling and a machine that only deploys has no session to drop and must still
tear down. **It logs out only when `coder whoami` names this deployment** — otherwise it would end the
operator's session on whatever unrelated deployment the CLI points at. `coder:session` is the other half
of the same problem, for the rebuilds that do not go through a teardown at all.

**`gateway:teardown` is the first Terraform-side step of both, and it is what makes either complete in one run.** `charts/coder-prereqs` attaches the Cloud Armor policy to a backend service the **GKE Gateway controller** creates and owns — the `gkegw1-*` one — and `helm uninstall` returns as soon as the API server accepts deletion of the Gateway CR, not when the controller has finished tearing the load balancer down. Terraform's ordering is already right, but it reaches `google_compute_security_policy` while that backend service still references it and GCP answers `resourceInUseByAnotherResource`. That is a rejection rather than a stall, so the resource's 30-minute delete timeout never applies and Terraform does not retry — the teardown fails, and the second run only succeeds because the controller finished in between. The task therefore uninstalls the Coder and Gateway releases on their own — in premium the provisioner release goes with them, as a dependent of `helm_release.coder` — and then polls with `scripts/gateway-teardown.sh` until nothing references the policy **and no regional `gkegw1-*` backend service is left** (`--region`). The second half is the internal Gateway: its regional target proxy holds the regional certificate and its load balancer occupies the proxy-only subnet, both of which later steps delete, and a proxy-only subnet in use by a regional load balancer cannot be deleted. The script is **gcloud-only** for the reason `kubectl` and `helm` are optional in `check-tools.sh`, exits at once when there is nothing holding the policy, and on timeout names the backend service and prints the `--security-policy=""` detach command rather than papering over a controller that is genuinely gone.

What `destroy:lite` does *not* keep is the Coder database, its users, every workspace or the certificate. **Which module takes the database with it depends on `database_mode`**: `module.k8s` in `in-cluster` mode, where PostgreSQL is a Helm release on a PVC, and `module.cloudsql` in `cloudsql` mode, where it is a managed instance outside the cluster entirely — reached again as a VPC dependent at the `module.network` step even if that target were dropped. The workspaces and the certificate go with `module.k8s` in both, so a rebuild still waits on Certificate Manager. `prereqs` holds the owner *identity* secrets, so `task coder:bootstrap` re-seeds the account afterwards — and since `coder-admin-secrets.sh` refuses to add a second password version, the existing password is reused rather than rotated.

**Both carry `-auto-approve` on every command and one `prompt:` in front.** One decision for one teardown, rather than five approvals for the same one — see the `--yes` note above for how to skip it. `deletion_protection` on the cluster blocks the `module.gke` step of either task until it is flipped in the tfvars.

`modules/k8s` carries its own `var.create` gate, which every resource honours via `count = var.create ? 1 : 0`. It is **not wired to anything**: `k8s.tf` leaves it at its default of true, and the phased tasks no longer pass `-var create_k8s=false`, because targeting already does the job. Keep the convention when adding resources — the gate is only useful as an escape hatch if it is complete.

Terraform prints a *"resource targeting is for exceptional circumstances"* warning on every phased apply. Expected, not a fault — and `task tf:apply` on the untargeted graph is how you check: a clean no-op there confirms the phases produced the same state the full graph would.

Targeted applies write only the outputs reachable from the targeted module, so most `terraform output` values are absent until `task tf:apply` has run. **The operational tasks therefore take the project, region and domain from `environments/dev.tfvars` via Taskfile vars rather than from `terraform output`**, so they work after a phased apply alone — and most of them before any apply at all, which `terraform output` cannot do since it needs state. Two exceptions read `terraform output` after their own phase: `task credentials` (`gke_cluster_name`, from `module.gke`) and `delegation:check`/`delegation:wait` (`dns_zone_name_servers`, from `module.prereqs`). Scripts under `scripts/` take them as arguments for the same reason. Those three are exactly the variables with no default, so terraform refuses to plan on a tfvars the Taskfile could not read: an omitted `region` used to leave `task credentials`, `nodepool:stop|resize` and both GCE template pushes passing an empty argument to `gcloud` while terraform planned perfectly well.

## Architecture

Six modules, applied in dependency order, each consuming the previous one's outputs — except `modules/monitoring`, which takes only the project, `unique_id`, the alert address, the edition flag and the budget settings (plus the `google.billing` provider alias), and could be applied at any point, and `modules/cloudsql`, which builds nothing unless `database_mode = "cloudsql"`:

| Module | Owns |
|---|---|
| `modules/prereqs` | Project APIs, public DNS zone, the load balancer's static global address and its apex/wildcard A records, Artifact Registry, service accounts, Secret Manager shells |
| `modules/network` | VPC, subnets with pod/service secondary ranges, regional proxy-only subnet, the internal Gateway's reserved address, Cloud NAT with static IPs. No firewall rules: GKE and the Gateway controller create their own |
| `modules/cloudsql` | Private Service Access range and peering, private-IP Cloud SQL instance, database and user. Every resource gated on `var.create`, which the root sets from `database_mode` |
| `modules/gke` | Regional GKE Standard cluster; node pools driven by one map variable |
| `modules/k8s` | Namespaces, StorageClass, PostgreSQL, Coder, Certificate Manager (global, and regional for the internal Gateway), Cloud Armor, the split-horizon private DNS zone, network policies, and in premium the external provisioners |
| `modules/monitoring` | Email notification channel, the Cloud Monitoring alert policies watching `coderd`, and a monthly budget on the project |

Plus `charts/coder-prereqs` (Gateway API objects: the external and internal Gateways, each with its own HTTPRoute, GCPBackendPolicy and HealthCheckPolicy, the `coder-internal` Service, and PodMonitoring), `coder-templates/kubernetes`, `coder-templates/gce` and `coder-templates/gce-gpu-96gb` (the three workspace templates), and `environments/dev.tfvars` (the per-deployment values only — project, region, domain, the owner identity, the database mode, the edition and, in premium, the licence; the lab sizing is defaults in `variables.tf`).

### Node pools are one map variable

`var.node_pools` drives everything. `prereqs.tf:11` derives `node_pool_names = keys(local.node_pools)` — the merged map, so premium's provisioner pool gets an identity too —, `modules/prereqs` does `for_each` over that to create one service account and its IAM bindings per pool, and `modules/gke` looks the identity up by the same key. **Adding a pool is a variable change** — no module code.

**The lab pools are the variable's `default` in `variables.tf`, not a tfvars entry**, which is why `environments/dev.tfvars` does not mention them. That follows the rest of the file: only `project`, `region` and `dns_domain` have no default, and the pools are the same two machines for everyone running this lab. The cost is that the map has no partial override — changing one pool means restating both in a tfvars, copied from the default — and that is the trade accepted for a tfvars that is otherwise a handful of genuinely per-deployment values.

Per-pool identities exist because `service_account` is immutable on `google_container_node_pool`: adopting them later would force replacement of every pool. Roles are identical across pools today; the split buys audit attribution and the ability to diverge without a rebuild.

`node_count` is **per zone** on a regional cluster, so `node_count = 1` is three nodes — and so are `min_count`/`max_count`, which is the easier one to get wrong: `min_count = 1` on a three-zone pool is three idle machines, not one.

Pin a pool with `single_zone = true` rather than naming a zone. `local.node_pools` in `main.tf` fills `node_locations` from `data.google_compute_zones.available.names[0]`, so the pin follows `var.region`; an explicit `node_locations` overrides it. The `workspaces` pool is pinned and runs `min_count = 1`, keeping one warm node so the first workspace start of the day skips a ~2 minute cold start. **`min_count` alone does not deliver that node**, which is why `modules/gke` also sets `initial_node_count = each.value.min_count`: `min_node_count` is a floor the autoscaler will not scale *below*, not a size it provisions *up* to, so an autoscaled pool is created empty and grows only on a pending pod. Without it the pool sat at zero on a fresh cluster until the first workspace, which then paid exactly the boot the setting exists to avoid — and only from that point did the floor hold. `initial_node_count` is ForceNew and read only at creation, so it is in the pool's `ignore_changes` alongside `node_config[0].labels`; adding it does not replace existing pools. That also removes a real failure mode: `coder-workspace-ssd` binds `WaitForFirstConsumer`, so a home volume is stuck in whichever zone its pod first landed in, and across a multi-zone pool a restarted workspace can have its node scaled up in the wrong one.

### Placement is by nodeSelector, not by taints

`coderd` and workspace pods are placed by the `coder.com/pool` label (`modules/k8s/templates/coder_values.tftpl`, `coder-templates/kubernetes/main.tf`). Pool taints are belt-and-braces on top of that.

**The `control` pool must stay untainted.** GKE's managed addons — `kube-dns`, `metrics-server`, `konnectivity-agent`, `l7-default-backend`, `event-exporter`, `gmp-operator` — tolerate only `CriticalAddonsOnly` and `components.gke.io/gke-managed-components`. Since `remove_default_node_pool = true` deletes the one untainted pool they would otherwise land on, tainting every declared pool leaves every addon `Pending` cluster-wide while DaemonSets keep running normally. The failure looks like a scheduling puzzle and is really a taint problem. See the comment on the `control` pool in `variables.tf`.

### Edition drives the replica count, and the database tier with it

`var.coder_edition` is `community` or `premium`, validated to reject anything else, and `local.coder_replicas` in `main.tf` derives the count from it by indexing **`var.coder_replicas_by_edition`**, a `map(number)` holding one for community and three for premium. Extra `coderd` replicas only buy availability if they can coordinate — shared agent connections, a single leader for background work — and that coordination is licensed, so without a licence they are cost and a scheduling constraint without the availability they imply. `var.coder_replicas` overrides the lookup and is null by default.

`local.cloudsql_tier` follows the same edition one layer down, but as a lookup rather than a conditional: **`var.cloudsql_tier_by_edition` is a `map(string)`** holding `db-g1-small` for community and `db-custom-1-3840` for premium, and `main.tf` indexes it by `var.coder_edition`. **Adding an edition is two map entries plus a case in `var.coder_edition`'s validation** — no expression in `main.tf` changes, the same reason `node_pools` is one map variable. Both maps validate that every edition `coder_edition` accepts has a key, because a missing one would otherwise fail at plan with a bare index error rather than naming the gap. `var.cloudsql_tier` remains the null-by-default override for a single machine type the pairing would not have chosen. The two are paired because the replica count *is* database load — every concurrent build is a terraform process that hammers the database, and premium puts three `coderd` replicas — each with its own connections and background work — alongside the three external provisioners that run its builds, against the one replica and three in-process daemons community serves. A shared-core tier is burstable rather than guaranteed, which is the right trade at one replica and the wrong one at three; the section on [CPU bursts](#cpu-bursts-memory-does-not) is the same argument measured, with PostgreSQL throttled in 14% of scheduling periods at the smaller size.

The pairing carries two consequences worth knowing before setting `cloudsql_tier` by hand. **Shared-core instances are excluded from the Cloud SQL SLA**, and **they cannot take a `REGIONAL` standby** — so `modules/cloudsql` rejects `cloudsql_availability_type = "REGIONAL"` with a shared-core tier at plan, naming both fixes. Moving the edition to premium resolves both, since the tier it selects has a dedicated core. The pairing is otherwise only a default: `cloudsql_tier` can put a premium deployment on `db-g1-small`, which is valid and roughly halves the database cost, at the price of a burstable CPU and no SLA.

### Premium: external provisioners and the licence

Beyond the replica count and the database tier above, `local.premium` (`coder_edition == "premium"`) changes four things about where builds run, and community renders none of them — its plan is identical to before the change, apart from two `moved` notices.

- **Builds leave `coderd`.** `local.provisioner_daemons_in_process` sets `CODER_PROVISIONER_DAEMONS` to `0`, and `modules/k8s/provisioner.tf` installs the `coder-provisioner` chart (same repository and version as `coder`) with `provisioner_replicas` pods, authenticated by a `random_password` PSK in the `coder-provisioner-psk` secret both sides read. `CODER_URL` is the in-cluster Service, so provisioner traffic never crosses a load balancer. **An unlicensed provisioner does not retry**: dialling a `coderd` with no licence returns 403, and `provisionerd` stops trying for good while the pod stays Running — the chart has no probes, so it also stays Ready. Every provisioner started before the licence is therefore inert, and `task coder:license` restarts the Deployment whenever fewer daemons are connected than it has replicas, then waits for them; that is also why the task needs `kubectl` and `jq`. **It counts only daemons whose pod is Running**: a daemon is named after its pod, and one whose pod was evicted — the autoscaler consolidating provisioner nodes does this — stays in coderd's list until marked offline, which once read as "4 of 3" and could equally hide a pod that never connected. `wait = false` is a consequence rather than a safeguard: with no probes Helm's wait proves nothing about registration, which only the task can check.
- **They run on their own pool.** `local.node_pools` merges `var.provisioner_node_pool` in, so the pool gets a node service account like every other. The nodeSelector and the `workload=provisioner` taint are the separation; there is deliberately no anti-affinity against `coderd`, and none between provisioners either — the autoscaler consolidates under-used nodes, so a zone spread would only be undone, with a build evicted each time. `min_count = 0` does not mean the pool idles at zero — the Deployment runs continuously. For the same reason **`nodepool:stop` parks the Deployment before emptying the pools** (`scripts/provisioner-scale.sh`, which records the replica count in a `coder-gcp/parked-replicas` annotation), and `nodepool:start` restores it after `task gke`; otherwise the Pending provisioner pods would have the autoscaler add a node straight back. **The script takes the edition and, in premium, fails when kubectl cannot reach the cluster rather than skipping.** `nodepool:start` runs `task gke` first, which authenticates through ADC, so an expired gcloud login once let Terraform succeed while the script read the kubectl failure as "no Deployment" — the task went green with the provisioners parked at zero and every build queued, with no alert in premium to say so. `coder:license` refuses a Deployment at zero replicas for the same reason, rather than reporting "0 of 0 connected".
- **The chart owns its ServiceAccount, unlike `coderd`'s.** The provisioner chart renders its workspace RBAC — `workspaceNamespaces` included — only when it creates the account, so Terraform names it (`coder-provisioner`) and annotates it for Workload Identity rather than creating it. Without `workspaceNamespaces` the `kubernetes` template fails Forbidden; without `capabilities.drop: [ALL]` the restricted Pod Security Standard on the `coder` namespace rejects the pods, exactly as it did `coderd`'s.
- **The GCP rights move with the builds.** `provisioner-<id>` holds `coderWorkspaceCompute_<id>` and actAs on `workspace-vm-<id>`; in premium `coderd` holds neither. The two `coderd` bindings carry `count` and `moved` blocks, which is why community shows the moves and nothing else.

**The licence is read from tfvars, never reaches state, and has no secret.** `coder_license` is `ephemeral` and declared only for its validation — premium requires a licence — which sits on `coder_license` itself: a cross-variable validation placed on `coder_edition` that reads an ephemeral value does not fail at plan, as tested. Nothing in Terraform consumes it, so it carries a `tflint-ignore: terraform_unused_declarations` (a validation's reference to its own variable does not count as a use). Neither Helm chart reads a licence; `coderd` loads one only through its API. A Secret Manager copy was built and removed: it existed only to hand the value from Terraform to the task, and the task can read the tfvars itself. `task coder:license` (`scripts/coder-license.sh`) reads `coder_license` from the tfvars with `awk`, applies it with `coder licenses add -f -` over stdin, is a no-op in community, does not re-add a licence with identical claims (comparing claims less the `license_expires_human` field the CLI adds), always checks that the provisioners are connected and restarts them if not, and **refuses to run unless `coder whoami` names this deployment's URL** — a test run against a CLI signed in to an unrelated deployment once applied the licence there. It sits in `coder:bootstrap` after `coder:session` and before the pushes, because a premium push's server-side plan needs a licensed provisioner. `.gitleaks.toml` exempts the `jwt` rule for `environments/dev.tfvars` alone, since the licence has to live there.

**Premium also turns on licensed `coderd` features**, rendered only in premium in `coder_values.tftpl`: AI Gateway, telemetry (off in community), 90-day audit, connection and Boundary log retention, and a `CRON_TZ=Europe/London 0 22 * * *` default quiet-hours schedule. **The `coderd_no_provisioners` alert is omitted in premium**, because it counts in-process daemons and would fire permanently; a query for external daemons waits on a live premium deployment.

### Three workspace templates

`coder-templates/kubernetes` runs workspaces as pods; `coder-templates/gce` runs them as GCE
VMs for work a pod cannot do; `coder-templates/gce-gpu-96gb` is that VM template with an accelerator
attached. Users pick at create time. Push them with `task coder:template:push`,
`task coder:template:push:gce` and `task coder:template:push:gce-gpu-96gb` (or `:all`); create with
`task coder:create -- <name> --template <t>`.

The VM path needs three things the pod path does not, the first two in `modules/prereqs`:

- **`coderWorkspaceCompute_<id>`**, a custom role with instance and disk verbs plus the read/use verbs a create needs (subnetwork,
  zone, machine type, image, operation). Never use
  `roles/compute.instanceAdmin.v1` here — it is project-wide and covers the GKE node VMs.
- **`workspace-vm-<id>`**, a service account holding **no roles at all**. It exists purely so the
  metadata server will mint an instance identity token, which is what lets the agent use
  `auth = "google-instance-identity"` rather than a token sitting in readable instance metadata.
  Whichever identity runs the provisioner — `coderd` in community, `provisioner-<id>` in premium —
  holds `roles/iam.serviceAccountUser` on it, because attaching a service account to an
  instance is privileged in its own right.
- **`workspace-snet-<id>`** with Private Google Access on — the one of the three that `modules/network` creates rather than `modules/prereqs`, since it is a subnet of that module's VPC; only its name is derived at the root from `prereqs`' `unique_id`. VMs have no external IP, so without it every
  `*.googleapis.com` call would route out through Cloud NAT and back over the internet, consuming NAT
  ports shared with the GKE nodes. Agent registration does not need it: the Coder URL resolves through the
  private zone to the internal Gateway, so it never leaves the VPC either.

`task coder:template:push:gce` reads `terraform output` for the subnet and service account names, which
carry the random suffix. That is a deliberate exception to the tfvars-via-`awk` rule above, shared by
`coder:template:push`, `coder:template:push:gce-gpu-96gb`, `image:mirror` and `coder:bootstrap`, which
read the registry the same way — each necessarily runs after the full stack is up — and it is a task-level var so the lookup does not
run on every `task` invocation.

**The agent's `init_script` is passed base64-encoded**, in its own `coder-init-b64` metadata key.
Inlining it into `bash -c` needs an escaping scheme that survives Terraform *and* the shell; getting it
wrong collapses the script to one line and presents as `BINARY_DIR: unbound variable` on the serial
console, not as a quoting error. `startup.sh` reads the key back from the metadata server at boot and
runs the agent under a `coder-agent.service` unit with `Restart=always` — `exec`-ing it from the
startup script instead would make the agent *be* `google-startup-scripts.service`, with nothing to
restart it short of a reboot.

**`startup.sh` installs Docker at first boot, and the group restart is the load-bearing part.** The
packages are `docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin` from
Docker's own apt repository rather than Ubuntu's `docker.io`, which ships neither buildx nor compose
as first-class plugins and trails upstream. The section sits **after** the agent unit is started, for
the reason the GPU section does — a repository fetch plus five packages over Cloud NAT ahead of the
agent delays the workspace becoming reachable on an instance that bills throughout — and it is
guarded on `command -v docker` with every step explicitly non-fatal, since the script re-runs on
every boot and an abort under `set -euo pipefail` after the agent is up reads as a broken boot rather
than a slow mirror. **`usermod -aG docker coder` is then followed by
`systemctl restart coder-agent.service`.** Supplementary groups are read once at process start and
every `coder ssh` session is a child of the agent unit, which started before the `docker` group
existed — so without the restart the user is in the group everywhere except the one place they use
it, and `docker ps` fails on socket permissions until the workspace is stopped and started. The
restart is conditional on the membership not already holding, so a reboot does not drop live sessions
to fix nothing. `docker.service` is enabled by the package, so it survives a stop/start and the
install does not repeat.

**`startup.sh` is `file()`d, not `templatefile()`d.** Keeping it free of Terraform interpolation is
what lets `shellcheck` and the pre-commit hook lint it as ordinary bash; a `.tftpl` would work only
until the script grew a shell variable of its own, at which point every `$` would need writing as `$$`
and the file would stop being valid bash — lint-exempt exactly when it got complex enough to need
linting. `task lint` covers it via `coder-templates/*/*.sh`.

**The boot disk image is a family reference, and `name` and `image` are both in `ignore_changes`.**
`data.google_compute_image.ubuntu.self_link` resolves to a *versioned* link that moves whenever
Canonical publishes into the family. `boot_disk` is ForceNew and `auto_delete` is on, so consuming the
self link means the next plan silently replaces the instance and destroys the user's disk; the
provider's image diff suppressor absorbs a moving family, but only in the `project/family` form. `name`
is the same hazard by a different route — it derives from the owner and workspace names, so a rename
would rebuild the VM. The name is also truncated to 63 characters with any trailing hyphen stripped:
Coder allows 32 characters for each half, so the join can overrun RFC1035 and fail at apply.

**`disk_size` is `mutable = false` on purpose.** `initialize_params.size` is ForceNew, so a mutable
parameter would offer a control that wipes the disk. Growable disks need the upstream shape instead — a
standalone `google_compute_disk` attached with `auto_delete = false`.

**Each template directory carries a `README.md`, and `coder templates push` is why.** The push tars
the whole `--directory`, and Coder renders a `README.md` it finds there as the template's
description in the workspace-creation UI — so this is the only documentation the person choosing a
template actually sees. Keep them to roughly a screen and let them link to the root `README.md`
rather than restating it; a template picker is not the place for the architecture.

**The two VM templates state hourly cost twice, in the README and as `coder_metadata` items.** Both
are derived: `local.instance_hourly_cost` is a map keyed on the `machine_type` parameter, holding
**numbers rather than preformatted strings**, and `local.running_hourly_cost` adds
`local.disk_hourly_cost` — arithmetic on `disk_size` over a 730-hour month — on top of it. **The
running figure has to include the disk**; quoting the instance alone understates the workspace, and
the disk is the term that does not stop when the instance does. `est. cost stopped` is that disk on
its own. Keeping the map numeric is what makes the addition possible, and keying it on the parameter
is what makes a second machine shape one more entry rather than a figure that quietly stops matching
the instance beside it.

**Both cost items carry both units, per hour and per month, and that is not decoration.** They were
briefly per-hour for running and per-month for stopped, which invites exactly the wrong comparison —
the stopped figure reads as the larger of the two at a glance when it is a small fraction of it. The
hourly figure is what an ephemeral workspace is billed by and the monthly is what makes the two
states comparable, so neither alone does both jobs. The hourly precision is adaptive for the same
class of reason: a stopped workspace costs well under a cent an hour, and `%.2f` renders that as
`$0.00`, which is not merely imprecise but says the opposite of what the item exists to say.

**Metadata values are otherwise kept short deliberately** — they render in a narrow column, so the region and
list-price caveats live in the template README rather than in the item. `provisioning` was
*"Spot -- can be reclaimed at any time; the disk survives and the workspace restarts"* and is now
just *"Spot -- reclaimable at any time"*, with the consequence spelled out in the README. The figures are `europe-west1` list prices from the **Cloud Billing Catalog API** —
`https://cloudbilling.googleapis.com/v1/services/6F81-5844-456A/skus`, which authenticates with an
ordinary `gcloud auth print-access-token` and is the authoritative source to re-check them against;
`gcloud billing` has no `skus` subcommand. They are dated in the comment beside them, and the point
of stating both a running and a *stopped* figure is that stopping a workspace stops the instance and
not the disk, which is the part people are surprised by.

**On G4 the GPU is a third billing component, and assuming otherwise is a trap this repo fell into.**
The missing `guest_accelerator` block says the GPU is implicit in the *machine type*, and it is easy
to carry that into billing and conclude core plus RAM is the whole instance. It is not: `RTX 6000
96GB attached to Spot Preemptible VMs` is its own SKU, and Google's documentation names vCPU, memory
and the GPU as three distinct components for billing and committed-use purposes. The hourly figure
is `48 x core + 180 x RAM + 1 x GPU`; omitting the third term understated a running workspace by
about 40%. `g4-standard-48` carries one full card, so a fractional shape such as `g4-standard-6` —
an eighth of a card — needs its own rate rather than a scaled one.

**The component sum equals the published machine-type rate exactly, and that is the check to
repeat.** Summing the three Spot component SKUs gives precisely what the
[accelerator-optimized pricing page](https://cloud.google.com/products/compute/pricing/accelerator-optimized)
quotes for `g4-standard-48` on Spot. Two independent derivations agreeing to the last digit is what
tells you no term is missing or double-counted — reconcile them whenever this is revised, because a
dropped GPU line is invisible in the total until you have something to compare it against. It was
invisible here until someone read the figure and said it looked wrong.

**No cost figure belongs in this file, `README.md` or `docs/ARCHITECTURE.md`.** Workspace costs live
in the template READMEs and nowhere else, because a number repeated in four places goes stale in
three of them — which is what happened. Record the reasoning here and the arithmetic there.

#### The GPU path

`coder-templates/gce-gpu-96gb` is `coder-templates/gce` with the accelerator deltas, less the Docker
install — same identity model, same base64 `coder-init-b64` metadata key, same `ignore_changes` on
`name` and `image`, same PyCharm-only IDE module. **Its `startup.sh` carries no Docker section at
all**, so the group-restart reasoning above applies to the `gce` script alone: the boot image is a
PyTorch Deep Learning VM with CUDA already in place and the demo path is Ollama under systemd, both
of which reach the GPU directly rather than through a container runtime. nothing on a GPU workspace
sets Docker up for the `coder` user — the Deep Learning VM image may ship an engine, but
`coder` is not in the `docker` group. Check the script rather than assuming parity with `gce`, because the two are
otherwise close enough to invite it.

**It needs no networking and no IAM change**, which is the reason the machine type is what it is:
`g4-standard-6` is the fractional shape and is offered in `us-central1-b` alone, and reaching a second region would have meant a second subnet, Cloud Router,
NAT, static IPs and Cloud Armor entries. `g4-standard-48` — 48 vCPU, 180 GB, one full RTX PRO 6000
Blackwell with 96 GB of VRAM — is in `europe-west1-b` like every other workspace, so `workspace-snet-<id>`, the NAT addresses
and the allowlist are all reused untouched. `coderWorkspaceCompute_<id>` already carries the disk
and instance verbs Hyperdisk needs, and `compute.acceleratorTypes.*` would only be required for a
`guest_accelerator` block G4 does not use.

Five things G4 forces that `gce` does not do. Each is an apply-time or boot-time failure if dropped,
and none of them is stylistic:

| Delta | Why it is not optional |
|---|---|
| `var.zone` defaults to `europe-west1-b` | The same zone as everything else. `g4-standard-48` is offered in `-b` and `-c` but not `-d` — checked against the API, since the GPU locations page lists only `-c` and is stale — so sharing `WORKSPACE_ZONE` avoids a second failure domain |
| `boot_disk` type is `hyperdisk-balanced` | G4 rejects **every** Persistent Disk type outright, so this is a hard requirement rather than a performance choice. Minimum 40 GiB; the template defaults to 200 for a CUDA image plus models |
| `scheduling { on_host_maintenance = "TERMINATE" }` | GPU instances cannot live migrate, and the provider default of `MIGRATE` is rejected |
| No `guest_accelerator` block | The GPU is implicit in the machine type. `--accelerator` is for vWS licensing only, and adding the block is the wrong fix for a missing GPU |
| `install-nvidia-driver = "TRUE"` in the instance metadata | Belt-and-braces, not load-bearing on the current image. The `-nvidia-580` Deep Learning VM family ships the driver loaded — observed: `nvidia-modeset` logs version 580.173.02 from the kernel at boot and the banner lands ~12s in, with no reboot. The key is what triggers a first-boot install on an image that does *not* ship one, and costs nothing when the driver is already there |

The reboot a driver install needs is the property everything else in `startup.sh` is written around,
even though the current image does not take it: on an image without the driver it takes 3–5 minutes,
and `google-startup-scripts.service` runs the whole script again afterwards, so **every step has to stay
idempotent** — the `gce` script already is, and the GPU section must not break it. **The agent unit
is written and started first, ahead of the entire GPU section**, because the driver wait runs to two
minutes and the model pull far longer; the agent needs no GPU to register, and a reachable workspace
with a GPU still initialising is debuggable where an unreachable one is not. Everything in the GPU
section then carries an explicit non-fatal guard, since the file keeps `set -euo pipefail` and an
abort would skip the banner, the demo unit and the tutorial symlinks together.

**Poll `nvidia-smi`'s exit status, never `command -v nvidia-smi`.** The binary can appear before the
kernel module has loaded, so the presence test passes while the command still fails. The wait is
bounded at two minutes rather than the seven an install and reboot would have needed, because the
image ships the driver and answers on the first poll — and everything after it, nvtop through the
demo unit, is queued behind it, so a driverless boot is better failed quickly than waited out.

**There is deliberately no installer fallback.** One existed — fetch `cuda_installer.pyz` and install
the driver when the wait timed out — and it was removed because the pinned image family made it
unreachable: it was never once executed. Untested recovery code reads as safety while nobody knows
whether it works, and its first real run would be on an already broken instance. The banner is the
answer instead: a workspace that registers with no GPU looks healthy in the dashboard, so the
`nvidia-smi` output on the serial console is what tells a working GPU from a missing one, with
`serial-port-logging-enable` and `compute.instances.getSerialPortOutput` already in place to read
it.

**The Ollama model pull is its own systemd unit, not a backgrounded command.** `startup.sh` runs as
`google-startup-scripts.service`, and systemd's default `KillMode=control-group` reaps surviving
children of the cgroup when that unit exits — so `&` would have the download killed partway,
non-deterministically. `coder-gpu-demo.service` also has to order itself `After=`/`Wants=`
`ollama.service`, which the Ollama installer creates and enables itself: `ollama pull` is an API call
to that server, and a first-boot race presents as a connection error that reads as a network fault.
The pull is guarded by a marker file written only on success, so a stop/start does not drag tens of
gigabytes back through the NAT shared with the GKE nodes, while an interrupted download still
retries.

**The instance is Spot, and that is a quota decision rather than a cost one.** Standard G4 capacity
draws on `GPUS_PER_GPU_FAMILY` (`compute.googleapis.com/gpus_per_gpu_family`, with
`gpu_family:NVIDIA_RTX_PRO_6000` as a *dimension* rather than a metric name of its own, which is why
searching the console for the family finds nothing). That quota starts at **zero** and an increase is
reviewed rather than granted, so the template could be pushed and never built. Spot draws on
`PREEMPTIBLE_NVIDIA_RTX_PRO_6000_GPUS` instead, which carries a non-zero default limit — the same
card, a different quota, and one the project already has.

`scheduling` therefore sets `provisioning_model = "SPOT"` **with `preemptible = true`, and both are
required** — the second is not the redundant legacy twin of the first that it looks like. Dropping it
was tried, and the build fails in about a second, before any capacity or quota check:
`Invalid value for field 'resource.scheduling.provisioningModel': 'SPOT'. preemptible=false and
provisioning_model=SPOT is contradicting.` `preemptible` is a plain bool in the provider schema, so
an omitted field is not an absent one: it serialises as `preemptible: false`, and GCE rejects that
against `SPOT` rather than ignoring it. This is also the shape Google's own provider documentation
gives for a Spot instance. **`automatic_restart` must be `false`**: Compute Engine rejects a Spot
instance that asks to be restarted automatically, so the value that is correct for a standard
instance is an apply-time error here. `instance_termination_action = "STOP"` is what makes a reclaim survivable — the instance stops
rather than being deleted, so the boot disk persists and the workspace restarts, which is the shape
`desired_status` already models. The trade is that a workspace can vanish mid-session, which is why
the README frames these as ephemeral demo machines.

#### The pod path

**Workspace objects are named from the workspace UUID, never from the owner and workspace names.**
`local.instance` is `coder-${data.coder_workspace.me.id}`. Both names are mutable, and every use of
this value is either immutable or destructive to change: the PVC name is ForceNew and
`coder-workspace-ssd` sets `reclaim_policy = "Delete"`, so a rename deletes the home volume and its
backing disk — silently, on a green build — while the Deployment's selector Kubernetes refuses to
update at all. The UUID also keeps the `app.kubernetes.io/instance` **label value** inside its
63-character ceiling: codersdk's `NameValid` caps each name at 32, so the old join could reach 71 and
be rejected by the API server at apply time. The `com.coder.*` labels carry the names for `kubectl`,
and `spec.hostname` carries the workspace name so the shell prompt is not a UUID.

**The Deployment sets `strategy { type = "Recreate" }`.** `cpu` and `memory` are mutable, so changing
either updates the pod template of a running workspace. The default RollingUpdate starts the
replacement before terminating the original, and it cannot mount a ReadWriteOnce volume the outgoing
pod still holds on another node — it fails as a Multi-Attach error and never converges, while
`wait_for_rollout = false` reports success over the top. The same flag still masks a genuine
Recreate failure: a resource bump the pinned single-zone pool cannot schedule deletes the running pod
first and returns green with the workspace down.

**Attribution labels go on metadata and the pod template, never on the selector.** A selector is
immutable, so anything derived from a renameable value has to stay out of it. The email is an
annotation because `@` is not legal in a label value.

**`automount_service_account_token = false`.** Workspaces run untrusted developer code and nothing in
one needs the Kubernetes API. Left at its default, every container carries a mountable API credential
— the same class of hole the NetworkPolicy blackholing `169.254.169.254` closes for the node metadata
server.

**The workspace image is a required variable holding a pinned tag, pulled `IfNotPresent`,** mirrored
into this deployment's Artifact Registry by `task image:mirror` and passed to the template
by `task coder:template:push`. `var.image` has no default and rejects `:latest`. The reasoning —
Docker Hub's shared anonymous pull allowance behind one NAT address, and why `IfNotPresent` demands a
pinned tag — is [Image provenance](docs/ARCHITECTURE.md#image-provenance).

**Mirror with `docker buildx imagetools`, never a `docker pull --platform` round-trip.** This is the
one part worth restating: on an arm64 workstation the obvious form is *silently* wrong. A tag already
in the local image store short-circuits the pull with "Image is up to date", `--platform` is ignored,
and an arm64 image is pushed with exit status 0 — surfacing much later as `CrashLoopBackOff` with
`exec format error` on a node. `mirror-image.sh` resolves an explicit `linux/amd64` digest and
asserts the pushed manifest matches it, because a single-platform manifest keeps its architecture in
the config blob where `inspect` will not show it.

**`task coder:create` needs `--use-parameter-defaults`, not `--yes`.** `--yes` bypasses only the final
confirmation; a `coder_parameter` left unset still prompts, and one with `option` blocks prompts with
an arrow-key select that hangs a script rather than failing it. The flag is unconditional in the task
because it fills only what is unset, so an explicit `--parameter` still wins. This is not a client
version issue — it behaves identically on a CLI matching the server build.

**Do not set `dir` on `coder_agent`.** The provider deprecated it, and it defaults to `$HOME`, which is
already `/home/coder`. Setting it only produces warnings on every template push.

**Workspace pods run under gVisor, and the runtime class follows the pool's setting rather than a
value written into the template.** The
`workspaces` pool sets `sandbox = "gvisor"`, which `modules/gke` renders as `sandbox_config`, and
GKE adds its own `sandbox.gke.io/runtime=gvisor` taint and label to the pool's nodes. The template's `runtime_class` variable — `"gvisor"` or `"runc"`,
required with no default, like `image` — is filled by `task coder:template:push` from the
`workspace_runtime_class` output, and `task internal:check` reads the live pool with `gcloud` and
passes `--runtime-class` — not `terraform output`, so it still works after a phased apply. Both find
the pool by its key, `workspaces`, which `node_pools` validation keeps from being renamed. That
lookup is **unpiped on purpose**: Task's shell has no `pipefail`, so `describe | tr` swallowed a
failed lookup into an empty value and left the probe Pending behind the sandbox taint; the `cmd`
lowercases with `| lower` instead. **Both mismatches fail quietly**: a
gvisor pod with no gVisor node and a runc pod facing the sandbox taint both sit Pending under a green
build (`wait_for_rollout = false`), and the `gvisor` RuntimeClass exists cluster-wide whether or not
any pool uses it, so the API server never rejects either. Four more things are worth knowing:

- **`sandbox_config` is immutable**, so toggling `sandbox` replaces the pool. Stop pod workspaces
  first, then `coder update` every one after the template push: a workspace stays on the version it
  was built with, and that version carries the old runtime. **Push through the task**: the required
  `runtime_class` only fails the first push that omits it, because coderd carries a variable's
  value forward from the previous version, so a hand-run push without it keeps the old runtime.
- **`control` and the provisioner pool are validated to stay unsandboxed.** GKE needs one non-sandbox
  pool with a node for its addons, and the provisioner chart sets no `runtimeClassName`. The
  `control` key itself is required, like `workspaces`: coderd's nodeSelector names it, and a
  renamed pool would otherwise slip past the check. `task internal:check -- --vm` skips the pool
  lookup, since it probes over `coder ssh` and creates no pod.
- **gVisor accepts seccomp and no-new-privileges and ignores them**, which is why the internal probe's
  restricted security context runs unchanged. `kubectl top` shows no per-container memory on these
  nodes, and small-file I/O on the home volume is about 3× slower — measured, and the reason the
  template README sends heavy builds to `gce`. See
  [§5](docs/ARCHITECTURE.md#workspace-isolation-gke-sandbox).
- **The web terminal is hidden under gVisor, because it freezes after the prompt.** The agent writes
  each browser message's `data` to the PTY master, so a resize-only message is a zero-byte write.
  Linux returns 0 and gVisor blocks for good, wedging the input loop. `display_apps { web_terminal
  = var.runtime_class != "gvisor" }` hides it, so it returns by itself on a runc pool. SSH and the
  IDEs are unaffected. The symptom looks like a network fault and is not one: the websocket stays
  up and output keeps flowing. A goroutine dump from the agent's pprof on `127.0.0.1:6060` shows
  `readConnLoop` parked in `write(…, 0)`. Hidden is not disabled: the terminal URL still opens a
  PTY, which freezes the same way and strands a shell until the workspace restarts.

### What local validation catches on a template, and what it does not

A change that dropped `preemptible = true` from the GPU template's `scheduling` block passed
`terraform validate`, passed `tflint`, and **pushed successfully**; it failed only when a workspace
build reached `instances.insert`, with *"Invalid value for field
`resource.scheduling.provisioningModel`: `SPOT`. preemptible=false and provisioning_model=SPOT is
contradicting"*. Everything short of a real build was tested against a reproduction of it, and none
of them caught it — `terraform validate`, bundled `tflint`, `tflint` with
`tflint-ruleset-google` v0.34.0 (proven active: it rejects a bogus `machine_type`), and `terraform
plan`'s exit code. The provider declares `preemptible` and `provisioning_model` independently with no
`ConflictsWith`, `RequiredWith` or `CustomizeDiff`, so the invariant exists only in the GCE API; and
`preemptible` is a non-nullable bool, so omitting it serialises as `false` rather than staying unset.
There is no `coder templates push --dry-run` and no `coder templates plan` in CLI v2.38, and the
push runs a server-side *plan*, which never calls `instances.insert` — which is why a broken version
pushes green.

What does work locally is worth knowing, because it is more than it looks. `terraform validate` runs
per template directory, after `terraform -chdir=coder-templates/<name> init -backend=false` (`.terraform/`
is gitignored, so a fresh checkout has none in any of the three), which needs network
but neither GCP credentials nor a Coder session. `terraform plan` also runs locally with `-var`
values: the `coder` provider needs no running server — `data.coder_workspace.me` resolves to
synthetic defaults with generated UUIDs and a `coder_parameter` falls back to its `default` — but
real GCP credentials **are** needed, because `data "google_compute_image"` genuinely hits the API.

So the order for a template change is `task lint`, then `validate`, then **read the rendered plan's
relevant block by eye** rather than checking the plan's exit code, and then a throwaway workspace
build for anything touching instance creation. The build is the only complete check, and for this
class of fault it fails in about a second — before any quota or capacity check — so it is cheap
enough to be the default.

### CPU bursts, memory does not

`var.coder_resources`, `var.postgres_resources` and `var.cloudsql_proxy_resources` all carry
`cpu_request`, `cpu_limit` and a single `memory`. The asymmetry is the point. Exceeding a CPU limit
throttles; exceeding a memory limit is a kill, and a pod above its memory *request* can be
OOM-killed while still inside its own limit. So memory is one value — request equals limit by
construction, and the unsafe shape cannot be expressed — while CPU reserves a floor and borrows idle
capacity above it.

Both workloads are bursty in the same way and were throttled because of it: `coderd` in **48.6%** of
scheduling periods, PostgreSQL in **14%**. In community `CODER_PROVISIONER_DAEMONS` forks a `terraform` process per
concurrent build into `coderd`'s own cgroup, and each build then hammers the database, so a single
CPU figure is either a reservation idling between builds or a ceiling throttling during them. Raising
only the limits left the requests — and therefore the scheduler's packing — untouched. Premium moves
those builds into provisioner pods, where `provisioner_resources` sets request equal to limit for CPU
too: each pod runs exactly one `terraform` process, so there is no idle reservation to recover.

The Auth Proxy sidecar takes the same shape for a different reason. It is a TCP relay rather than a
workload, so its figures are small — but it is a *native* sidecar, sharing coderd's pod and therefore
its eviction ranking, and it is coderd's only route to its data. A memory limit above its request
would make the one container whose death takes the control plane with it the first thing the kubelet
reclaims from.

**`kubectl top` will not show you this.** It reports an instantaneous sample, and both workloads
looked comfortably idle while being throttled. The evidence is `cpu.stat` in the pod's cgroup:
`nr_throttled`/`nr_periods`. Check there before concluding a slow control plane is not resource-bound.

### The Cloud SQL seam

`coderd` reads its connection URL from the `coder-db-url` secret and does not care where the database lives, so the switch — `var.database_mode`, `in-cluster` or `cloudsql` — never reaches `coder.tf`. **Both modes build that secret, under the same key, consumed by the same `secretKeyRef`**; only the host inside the URL differs, the in-cluster Service DNS name against `127.0.0.1:5432` on the Auth Proxy sidecar.

**The password is one resource for both modes, `random_password.db` in the root `database.tf`**, consumed by the Bitnami release's values in one mode and `google_sql_user.coder` in the other. Per-mode passwords meant two resources that could never both exist, and `modules/k8s` reconciling them with a conditional and a `one()` around an index into a possibly-empty list. Nothing is shared between two live databases — only one is ever built — so the single resource costs a string in state on the unused path and removes the branch. `database.tf` also writes it to the `coder-db-password` shell, which is the deliberate credential exception to the "shells but no versions" rule above: that rule exists so no value *anyone chose* lands in state, and this value is machine-generated and in state by construction, so the version only makes it recoverable without `terraform.tfstate`. `secret_data` is ForceNew, hence the `create_before_destroy`. The version is a dependent of `random_password.db`, and targeting reaches dependencies rather than dependents, so it appears at `task tf:apply` and not at `task prereqs` or `task infra`. Keeping the two modes that close is the whole design, and it is why the runbook's Secret Manager CSI path was not taken: a `SecretProviderClass` and a `/bin/sh` wrapper over the chart's `command` would make `cloudsql` a materially different deployment for a password that is already namespace-scoped. Moving it there is a known later hardening step, not a gap.

Cloud SQL itself is `modules/cloudsql` — the PSA range and peering, the instance, the database and the user — rather than `modules/k8s/postgres.tf`, because none of it is a Kubernetes resource and putting it behind the `kubernetes` and `helm` providers would make the database unapplyable until the cluster exists. Its PSA peering lives there too rather than in `modules/network`, so one `var.create` gates every Cloud SQL resource and the VPC stays byte-identical between the modes. **The instance is private-IP only and that is hardcoded**, not a variable: `ipv4_enabled = false` puts it out of reach of the internet regardless of any firewall or authorised-network mistake, and a public endpoint is not a sizing choice this deployment offers.

The proxy is a **native sidecar** (`initContainers` with `restartPolicy: Always`), which is what decides the identity: a sidecar shares the pod, so it shares the KSA and therefore the coderd GSA, which is why `roles/cloudsql.client` sits on `coderd-<id>` and the old `coder-db-<id>` account was deleted rather than left inert. Nothing migrates between the modes in either direction — the seam is a build-time choice, not a migration path. See [§7](docs/ARCHITECTURE.md#7-data-layer).

### Ingress and TLS

Gateway API (not Ingress), with Certificate Manager for TLS, and **two Gateways in front of one coderd: split-horizon DNS**. Outside the VPC the Coder names resolve to the global external Gateway, fronted by Cloud Armor; inside it a private Cloud DNS zone of the same name (`modules/k8s/internal-dns.tf`) resolves the apex and wildcard to a regional internal Gateway (`gke-l7-rilb`), so `coderd`'s self-checks, workspace VMs and anything inside a pod workspace keep the public URL and TLS hostname without leaving the VPC. The operator's public IP is discovered at plan time via `data.http.management_ip` and allowlisted on both the GKE control plane and the Cloud Armor policy. **The NAT addresses are on the control plane's list only**: nothing in the VPC reaches the public load balancer any more, so a NAT-sourced request to it is denied (verified: 403 from a pod forced to the public address). Re-adding them to Cloud Armor is only right if a new in-VPC caller is deliberately sent to the public address.

The internal Gateway's shape is forced in four places, each a plan-time or runtime failure if copied from the external one:

- **Its own Service, `coder-internal`, with its own `GCPBackendPolicy` and `HealthCheckPolicy`** — policies attach to a Service, the external policy carries a *global* Cloud Armor policy a regional backend rejects, and GKE's guidance is one Service per Gateway class. A second `parentRef` on the existing HTTPRoute is the obvious shape and the wrong one.
- **A regional certificate with a `PER_PROJECT_RECORD` DNS authorization** — the only type regional Google-managed certificates accept. Its `_acme-challenge_<hash>` CNAME sits beside the global `FIXED_RECORD` one in the public zone.
- **`networking.gke.io/cert-manager-certs` in each listener's `tls.options`**, not the `networking.gke.io/certmap` annotation, which is global-only.
- **A `REGIONAL_MANAGED_PROXY` subnet.** The proxy subnet was `GLOBAL_MANAGED_PROXY` and unused — the global external ALB is GFE-based and needs none. Every internal request reaches coderd from this range, so it is in `CODER_PROXY_TRUSTED_ORIGINS` and the `coderd-ingress` NetworkPolicy. The Gateway controller creates the `gkegw1-l7-<network>-<region>` firewall rule for it; a hand-written rule targeting `gke-node` would match nothing, since the node pools carry no such tag.

**Pod workspace agents skip both Gateways**: `coder-templates/kubernetes` rewrites the access URL in `coder_agent.main.init_script` to `http://coder.<namespace>.svc.cluster.local` — `var.coder_namespace`, which `task coder:template:push` fills from the Taskfile's `NAMESPACE` — with a precondition that fails the build if the rewrite stops matching. **Not `provider "coder" { url }`**, which is what Coder documents: it also changes `data.coder_workspace.me.access_url`, and the JetBrains module puts that in the `jetbrains://` link a laptop opens. Not `CODER_AGENT_URL` either — the bootstrap script exports it from `ACCESS_URL` unconditionally. DERP still comes from the access URL via the DERP map, so `workspace-egress` admits the internal Gateway's address on 443 despite its RFC1918 exception; without that rule a pod workspace's relay traffic hangs. The hop is plain HTTP, bounded by `coderd-ingress`, which selects only the coderd pods (PostgreSQL is untouched) and admits 8080 from the workspaces and `coder` namespaces, the proxy-only subnet and `35.191.0.0/16` / `130.211.0.0/22`, plus 2112 from `gmp-system`.

`task internal:check` proves the internal path from a pod in the workspaces namespace — through the same egress policy a workspace has — and passes only when curl's `%{remote_ip}` is the internal address *and* the status is 200, so "still resolving publicly" and "Gateway not serving yet" are reported as different faults. `-- --vm <workspace>` runs it inside a `gce` workspace over `coder ssh`. `task internal:wait` is the same probe polled for fifteen minutes. It retries only the probe: an unreachable cluster fails immediately, because no amount of waiting creates one.

`task gateway:check` is the outside-in counterpart, proving public DNS, TLS and the management-IP allowlist from your machine. **It reports two resolvers side by side, and the second is not another `dig`** — `dig` bypasses the operating system's stub resolver and its cache, so a name can `dig` cleanly and still fail in `curl`. Reporting only the public one makes the output contradict itself, listing a name as resolving and then failing to resolve it, which reads as a Gateway fault. A public answer with no local one is named as a stale local cache, with the flush command, rather than left as `curl`'s generic "could not resolve the host". See [§3](docs/ARCHITECTURE.md#in-vpc-traffic-stays-in-the-vpc-split-horizon-dns) for the mechanism.

The static global address and the A records that resolve to it live in `modules/prereqs`, not with the Gateway — the records belong with the zone, and routing them through `modules/k8s` would be a module cycle. `modules/k8s` consumes the reserved name as `var.lb_ip_address_name`. A consequence worth knowing: DNS resolves from `task prereqs` onward, well before the load balancer behind it exists.

### Alerting reads GMP, not the cluster

`modules/monitoring` holds one email notification channel (addressed to `var.coder_admin_email`) and five `google_monitoring_alert_policy` resources (four in premium, which omits `coderd_no_provisioners`) whose conditions are PromQL: coderd down, disconnected from PostgreSQL, no provisioner daemons, API 5xx over 5%, workspace builds failing. Cloud Monitoring evaluates the queries server-side against series GMP has already ingested, so the module touches only the `google` provider and never configures `kubernetes` or `helm`.

A GMP `Rules` CRD in `charts/coder-prereqs` was the alternative and was rejected: its alerts need an Alertmanager and a config Secret in `gmp-public`, where a Cloud Monitoring policy reaches a native channel with neither.

Three things about the queries that look like style and are not:

- **`disable_metric_validation = true` on every condition.** Cloud Monitoring refuses to create a PromQL policy whose metric has no descriptor, and `coderd_*` descriptors exist only after coderd has been scraped. Without the flag the module cannot be applied before Coder is running.
- **`up{job="coder"} == 0` needs its `or absent_over_time(...)` half.** A deleted pod stops producing the series rather than reporting zero, so the bare comparison goes quiet exactly when the control plane is most gone.
- **The 5xx ratio needs `or vector(0)` on its numerator.** With no 5xx the numerator is an empty vector and the whole ratio returns no series — healthy by accident rather than by evaluation. Its 15-minute duration is likewise deliberate: ratio conditions produce false incidents below twice the evaluation interval.

Alerts are scoped to the control plane. Adding one is a new entry in `local.alert_policies` in `modules/monitoring/main.tf`, not a new resource. A new email channel arrives `UNVERIFIED` — Google mails a confirmation link and delivers nothing until it is clicked.

**The same channel carries a monthly project budget**, `google_billing_budget` in `modules/monitoring/budget.tf`: `budget_amount` in `budget_currency` (defaults in `variables.tf`), alerting at 50%, 90% and 100% of actual spend and at 100% forecast, with the billing account's default recipients turned off. Three things about it are not obvious:

- **It needs no role on the billing account.** A budget filtered to exactly one project can be created by that project's Owner or Editor; only account-wide or multi-project budgets need Billing Account Administrator or Costs Manager.
- **It goes through the `google.billing` provider alias**, which sets `user_project_override` and `billing_project`. The Budget API — and the Cloud Billing API that `data "google_project"` reads the billing account through — rejects user credentials with no quota project. The alias keeps that header off every other resource's calls. `cloudbilling` and `billingbudgets` are in `var.services`, so `prereqs` has to run before the first `monitoring` plan, or the billing account reads back empty.
- **`budget_currency` is explicit** so a mismatch with the account's currency fails the apply rather than creating a budget of the same number in another currency. And a budget only alerts: it never stops spending, and billing data lags by hours.

## Gotchas

- **A login shell reads `~/.profile` and never `~/.bashrc`, and in the pod template there is no `~/.profile`.** `ssh` and the Coder web terminal both start a login shell. On the VM templates `useradd --create-home` copies `/etc/skel`, whose `.profile` sources `.bashrc`, so anything written there is reached. In `coder-templates/kubernetes` the home PVC is **mounted over** the image's `/home/coder`, which hides that skel copy — so a fresh workspace has no `.profile` at all and a login shell reads nothing. The `TERM` fallback was installed correctly into `.bashrc` and simply never ran: `htop` died with *"cannot initialize terminal type"* under Ghostty on a pod while the identical fix worked on a VM. `startup_script` therefore writes a `~/.profile` when absent, and anything else added to `.bashrc` on the pod path depends on it. **The same trap makes verification lie:** `bash -lc` is login but *not* interactive, and Ubuntu's stock `.bashrc` returns early for non-interactive shells, so testing that way reports the VM templates as broken when they are not. Use `bash -lic`, which is what an ssh session actually gives you.

- **Task runs inline `cmd:` blocks through its own shell interpreter, not bash, and `$SECONDS` is empty there.** A deadline computed inline as `$((SECONDS + 900))` never arrives: `gateway:wait` was written that way and would have looped forever on a persistent failure. Any wait or timeout belongs in a `scripts/*.sh` file, which runs under real bash — `gateway-check.sh --wait` and `internal-check.sh --wait` both do this, and `tests/gateway-check.test.sh` pins it.

- **Do not combine `--limit` with `--filter` on a `gcloud ... list`.** Observed behaviour is that `--limit=N` truncates the fetch to N items and the filter is applied to those, so the result is empty whenever the wanted item is not already within the first N. This cost real time in `coder-init.sh`: `coder-admin-email-*` precedes `coder-admin-password-*`, so `--filter=<password> --limit=1` returned nothing while the secret sat in plain sight, and it fails *silently* — an empty result is indistinguishable from a genuine miss. Reproduce it with `--limit=1` (empty), `--limit=2` (found), no `--limit` (found). Note this **contradicts** the documented flag order, which is `--flatten, --sort-by, --filter, --limit` and implies "the first N matches"; do not rely on the documented order here. Match first and take the head afterwards, as the secret-discovery helpers in `coder-init.sh` and `coder-admin-secrets.sh` do.

- **A Cloud SQL instance takes two `deletion_protection` flags, and the tier is coupled to the edition.** `deletion_protection` on `google_sql_database_instance` is Terraform-side — the provider refuses to plan the destroy — while `settings.deletion_protection_enabled` is API-side and rejects it server-side; a lab teardown needs both false, and `modules/cloudsql` drives them from the one `cloudsql_deletion_protection` variable so they cannot be set apart. Same class of trap as `deletion_protection` on the GKE cluster, doubled. The edition is the neighbouring one: with `settings.edition` unset, the google provider defaults POSTGRES_16 and later to `ENTERPRISE_PLUS`, which only accepts `db-perf-optimized-N-*` tiers, so the lab's shared-core `db-g1-small` fails at create with `Invalid Tier (...) for (ENTERPRISE_PLUS) Edition` — hence `var.cloudsql_edition`, defaulting to `ENTERPRISE`. Shared-core is substantially cheaper than `db-custom-1-3840` and gives up two things in return: no Cloud SQL SLA, and no `REGIONAL` standby — so raising `cloudsql_availability_type` means raising `cloudsql_tier` to a dedicated core first.

- **A saved plan needs `-var-file` again at apply time.** `coder_license` is `ephemeral`, and
  Terraform does not store ephemeral values in a plan file, so `terraform apply <planfile>` on its
  own fails with *"The ephemeral input variable "coder_license" was set during the plan phase, and so
  must also be set during the apply phase"* — before changing anything. Pass
  `-var-file=environments/dev.tfvars` to the apply as well. No task saves a plan today; this bites
  anyone who reaches for `-out` by hand.

- **`coder show <workspace>` does not render `coder_metadata` items.** It lists the resources and
  nothing beneath them, so verifying template metadata from the CLI concludes the items are missing
  when they are present. They are in the dashboard, and at
  `/api/v2/workspacebuilds/<build-id>/resources` over the API. This has cost time more than once.
- **DNS delegation is a manual, blocking step**, and the most likely place for a build to stall — the certificate sits in `PROVISIONING` with no useful error until it resolves. `task delegation:wait` after `task prereqs`; see the phased sequence above.
- **Bitnami images must be pinned to `bitnamilegacy/`** ([§7](docs/ARCHITECTURE.md#7-data-layer)). A values typo that drops an `image:` override surfaces as `ImagePullBackOff` on a tag that looks correct, because the chart's own default tag no longer exists.
- **`task clean` deliberately leaves Terraform state alone.** With no remote backend, `terraform.tfstate` is the only record of what exists in GCP. State deletion lives behind `task clean:state`; `task destroy` is what you actually want.
- **Chart keys that look right but are silently ignored**: `serviceAccount.create: false` (use `disableCreate: true`, or the chart renders a colliding `ServiceAccount`) and `coder.podDisruptionBudget` (there is deliberately no PDB; adding one needs a separate `kubernetes_pod_disruption_budget_v1`).
- Every Kubernetes resource uses the `_v1` suffix — unversioned names are deprecated in kubernetes provider 3.0.
- Two data sources in `modules/prereqs` read through APIs the same module enables, so they carry explicit `depends_on` — without it the first plan against a fresh project fails with `SERVICE_DISABLED`.
- **`task setup` is not skippable on a fresh project, and the phase tasks will not stand in for it.** They depend on `tf:init`, so Terraform is initialised either way, but only `setup` runs `scripts/enable-apis.sh` — and `google_project_service` cannot enable the three APIs it is itself built on (`serviceusage`, `cloudresourcemanager`, `compute`). Starting at `task prereqs` on a new project therefore fails with `SERVICE_DISABLED` on a configuration that is entirely correct. `task all` runs `setup` first, so only the by-hand sequence exposes this.

## Conventions

- Scripts over 20 lines live in `scripts/`, are invoked from the Taskfile, use `#!/bin/bash` with `set -euo pipefail`, and must pass `shellcheck`.
- Pre-commit hooks (`terraform_fmt`, `terraform_validate`, `terraform_tflint`, `gitleaks`, `shellcheck`) gate every commit. Never bypass with `--no-verify`.
- **The `shellcheck` hook is a `repo: local`, `language: system` entry calling the locally installed binary**, not `koalaman/shellcheck-precommit`. That hook is `language: docker_image`, so it cannot lint a script without a running Docker daemon — a hard Docker dependency on every commit, in a repository where Docker is otherwise needed by one task. The local form also means `task lint` and the hook call the same binary and cannot diverge. The cost is that `shellcheck` must be installed to commit, which is why `check-tools.sh` reports it as an optional tool.
- **`tf:init` and `validate` are `run: once`, and every phase task carries `deps: ["validate"]`.** Keep both halves when adding a phase. Task's default is `run: always`, and it collapses a repeated dependency only within a single task's own resolution — a `- task:` entry in `cmds` is a fresh invocation that brings its deps with it — so without `once` a composite like `task all` re-initialises and re-validates once per phase. `once` is scoped to a single `task` invocation rather than cached between runs, so standalone `task validate` and `task tf:plan` are unaffected.
- **Aliases use Task's native `aliases:` field**, as `coder:bootstrap` does for `bootstrap` — one task, and `task --list` shows the alias against it. Never a wrapper task that only calls another — `build`, `up` and `down` are the one exception, kept as conventional entry points shared with other repositories; do not add more. `setup` was one, wrapping an `init` task, and the pair is now the single task `setup` with no alias at all. Two names for one thing is worth it only when both are already in people's fingers, which `bootstrap` is and `init` was not.
- **A task with one caller and no standalone use is a `cmd:`, not a task.** `setup` used to call a `task: apis` that nothing else called; it now runs `scripts/enable-apis.sh` directly. The test is whether an operator would ever reach for it alone — `apis:list` survives that test and stays, because it answers a question during a failure; `apis` did not, because re-running it means re-running `setup`, which is idempotent and takes seconds. Adding a task for every step turns `task --list` into an implementation diagram.
- **`task ui` and `task coder:admin:password` are the only macOS-only tasks**, using `open` and `pbcopy`. Both sit in the README's main sequence, so anything replacing or imitating them needs `xdg-open` and `xclip`/`wl-copy` fallbacks to work on Linux. Nothing else in the repo assumes a host OS.
- **The three `coder-templates/*/.terraform.lock.hcl` are committed, and the root and per-module locks are not** — `.gitignore` carries that split and the reasoning. A template lock is not a local artefact: `coder templates push` tars it into the template version and coderd reads it to cache providers per version, so an untracked one hands a deployment input to whatever the pushing machine had on disk, and a lock recording only `darwin_arm64` fails provider verification outright on the in-cluster `linux_amd64` provisioner. **After any provider or module version change in a template, regenerate its lock for both platforms and re-push**, because what ships is the tar rather than the repository: `terraform -chdir=coder-templates/<name> providers lock -platform=linux_amd64 -platform=darwin_arm64`. `task clean` deliberately leaves them alone.
- **Check provider versions, resource names and arguments against the provider's registry documentation rather than writing them from memory.** The Cloud SQL work earned this four times over, and none of the four were guessable from a plausible-looking configuration: `settings.edition` defaults to `ENTERPRISE_PLUS` on PostgreSQL 16 and later, which rejects every `db-custom-*` tier at create; `disk_autoresize` alongside a literal `disk_size` makes every subsequent apply plan the disk back down unless the field is in `ignore_changes`; and `deletion_policy` on both `google_service_networking_connection` and `google_sql_user` decides whether a teardown completes or wedges. The last pair is the argument for the rule on its own — a wrong default there fails the destroy, not the apply, which is the worst place to discover it.
- **When planning, check Google Cloud behaviour against Google's current documentation** rather than recalled documentation: service semantics, quotas and minimums, IAM role contents, propagation timing. Recalled figures are the ones that read as authoritative in a plan and are wrong by a version — the PSA `/24` minimum, which roles a built-in Cloud SQL user actually gets, how long a Cloud Armor policy takes to reach every edge. A plan built on a misremembered constraint fails at apply, after the review that should have caught it.
- Large command output goes to `.tmp/` and is inspected with `grep`/`tail` rather than read wholesale.
