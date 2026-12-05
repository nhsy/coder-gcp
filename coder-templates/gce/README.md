# GCE VM workspace

A Compute Engine VM on its own subnet, running Ubuntu 24.04. Take this over the `kubernetes`
template when you need what a pod cannot give you: Docker, kernel work, or anything that wants a whole machine rather than a share of one.

**Docker is installed and ready to use as the `coder` user** — engine, CLI, Buildx and Compose, from
Docker's own apt repository rather than the distro package. No `sudo`, and no daemon to start
yourself.

The trade is a slower start — a VM boots, where a pod schedules onto a warm node — and a cost that
runs whether or not the cluster does. See below.

## Parameters

| Parameter | What it does | Default | Changeable later |
|---|---|---|---|
| `machine_type` | `e2-standard-2` (2 vCPU, 8 GB) or `e2-standard-4` (4 vCPU, 16 GB) | `e2-standard-2` | yes |
| `disk_size` | GB of boot disk, 30-200 | `50` | **no** |

`disk_size` is fixed at create time on purpose. Boot disk size is set when the instance is built, so
a control that changed it would rebuild the VM and take the disk with it. Pick the size you want up
front.

## IDEs

PyCharm, over the agent's tunnel. It must be PyCharm **Professional**; Community cannot act as a
remote backend. No port is opened to make this work.

## Cost

europe-west1 list prices, checked 2026-09-09. Estimates only — they exclude network egress and
snapshots. E2 earns no sustained-use discount, so a month at list price is what a month costs;
only committed-use discounts apply. Price a real commitment in the
[pricing calculator](https://cloud.google.com/products/calculator).

A running workspace bills for the instance **and** its disk. At the default 50 GB boot disk, which
costs ~$5/month (`pd-balanced` at $0.10/GB-month) and is the *stopped* cost on its own:

| | Instance | + disk | Running total |
|---|---|---|---|
| `e2-standard-2` | ~$0.074/hr | ~$0.007/hr | **~$0.081/hr**, ~$59/month |
| `e2-standard-4` | ~$0.147/hr | ~$0.007/hr | **~$0.154/hr**, ~$113/month |

A larger `disk_size` raises both the running and the stopped figure. The workspace page does the
arithmetic for whatever you picked and shows both states in both units, so they can be compared
directly — at the defaults, `est. cost running` reads `~$0.08/hr · ~$59/mo` against
`est. cost stopped` at `~$0.007/hr · ~$5/mo`.

> **Stopping the workspace stops the instance, not the disk.** A stopped workspace still bills for
> its boot disk, and the cluster-wide `task nodepool:stop` does not reach a VM workspace at all.
> Delete the workspace when you are done with it.

## Good to know

- **Docker is installed at first boot, not baked into the image.** On a brand-new workspace the
  agent connects before the install finishes, so `docker` can be missing for a minute or two after
  the workspace goes green. It arrives on its own; nothing needs re-running. Once installed it is a
  normal `docker.service`, enabled, so it comes back by itself after a stop/start — the packages
  are on the boot disk and the install does not repeat.
- **You are in the `docker` group, so `sudo` is not needed.** Group membership is read when a
  process starts, so the agent is restarted once, at first boot, after the group is created. A
  session opened during that window is closed; reconnect and it is there.
- **Code lives in git; the boot disk is convenience.** It survives a stop, but this is a workspace,
  not durable storage.
- **There is no external IP.** Egress to Google APIs stays internal over Private Google Access;
  everything else leaves through Cloud NAT. You reach the workspace through the Coder agent, not
  over SSH from the internet.
- **The agent authenticates by instance identity**, so no credential is written into instance
  metadata where anyone able to read the instance could take it. The attached service account
  deliberately holds no roles at all — it exists only so the metadata server will sign a token.
- **Renaming the workspace does not rebuild the VM.** The template ignores name and image drift, so
  neither a rename nor a new Ubuntu release in the family replaces your machine; the instance keeps
  its original name.
- **An unknown `TERM` falls back to `xterm-256color`.** Ghostty and kitty advertise a terminfo entry
  the image does not carry, and `coder ssh` hands it straight to the remote shell, which breaks
  `tput`, `clear`, `less` and vim. The shell rc replaces only a `TERM` the box cannot resolve, so a
  valid one is left as it is.

Templates are described in the repository [`README.md`](../../README.md); what this one provisions
and why is [§8](../../docs/ARCHITECTURE.md#8-identity-and-templates).
