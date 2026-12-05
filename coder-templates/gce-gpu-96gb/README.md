# GPU VM workspace

A `g4-standard-48` — 48 vCPU, 180 GB of memory and one NVIDIA RTX PRO 6000 Blackwell with 96 GB of
VRAM — with the GPU stack already installed. For training, inference and CUDA work.

> **This is a demo machine, not somewhere to keep work.** It runs on Spot, so Compute Engine can
> reclaim it at any time with little or no warning, and it is by a wide margin the most expensive
> thing this deployment can create. Keep nothing on it you would mind losing.

## Parameters

| Parameter | What it does | Default | Changeable later |
|---|---|---|---|
| `machine_type` | `g4-standard-48` (48 vCPU, 180 GB, 96 GB VRAM) | `g4-standard-48` | yes |
| `disk_size` | GB of Hyperdisk, 100-1000 | `200` | **no** |

`disk_size` is fixed at create time on purpose — boot disk size is set when the instance is built,
so a control that changed it would rebuild the VM and take the disk with it. The default is 200 GB
because a CUDA image plus model weights needs it: Gemma 4 31B alone is ~20 GB quantised and ~62 GB
unquantised.

## IDEs

PyCharm, over the agent's tunnel. It must be PyCharm **Professional**; Community cannot act as a
remote backend.

## Cost

europe-west1 list prices, checked 2026-09-09. Estimates only — they exclude network egress and
snapshots. There is no sustained-use discount to be had here in either column: accelerator machine
types do not earn one. Price a real commitment in the
[pricing calculator](https://cloud.google.com/products/calculator).

A running workspace bills for the instance **and** its disk. At the defaults — `g4-standard-48` on
Spot, 200 GB of Hyperdisk:

The instance price covers vCPU, memory **and** the GPU. The card is not thrown in with the machine
type — it is the largest single term in it:

| | Per hour | Per month, if left running |
|---|---|---|
| 48 vCPU, on **Spot** | ~$0.97 | ~$711 |
| 180 GB memory, on **Spot** | ~$0.44 | ~$320 |
| 1 × RTX PRO 6000 96GB, on **Spot** | ~$0.58 | ~$426 |
| **Instance** — the published `g4-standard-48` Spot rate | **~$2.00** | **~$1,457** |
| Boot disk, `hyperdisk-balanced` at $0.088/GB-month | ~$0.02 | ~$17.60 |
| **Running total** | **~$2.02** | **~$1,474** |
| *Stopped* — the disk alone, the instance stops | ~$0.02 | **~$17.60** |

Those three components sum to $1.9957/hr, which is exactly the published `g4-standard-48` Spot rate
on the [accelerator-optimized pricing page](https://cloud.google.com/products/compute/pricing/accelerator-optimized)
— the breakdown and the headline figure agree to the last digit. On demand rather than Spot the same
shape is ~$4.95/hr, so Spot is roughly 60% off, and that discount is the whole reason this template
runs on it. A larger `disk_size` raises both the running and the stopped figure; the workspace page
shows the arithmetic done for whatever you picked.

> **A stopped workspace is not a free workspace.** Stopping stops the instance, not the disk, so a
> stopped GPU workspace still bills ~$17.60/month for its Hyperdisk — and the cluster-wide
> `task nodepool:stop` does not reach a VM workspace at all. **Delete the workspace when the demo is
> done.** Stopping is for a lunch break; deleting is how you stop paying.

The `est. cost running` and `est. cost stopped` items on the workspace page carry the same figures,
each in both units so the two states can be compared directly — `~$2.02/hr · ~$1,474/mo` running
against `~$0.02/hr · ~$18/mo` stopped — the workspace page rounds the monthly figure to whole
dollars, so the disk reads as ~$18 there against the ~$17.60 in the table above.

## Spot, and what it means for you

Spot is what makes this template work at all rather than a cost preference. Standard GPU capacity
draws on a quota that starts at zero and needs a request that is reviewed rather than granted; Spot
draws on a different quota that a project already has. The same card, and one you can actually get.

- **A reclaim stops the instance rather than deleting it.** The disk survives and the workspace
  restarts from the dashboard. You lose what was in memory, not what was on disk.
- **A stop you did not ask for is not a fault.** If the workspace goes down on its own, that is
  almost certainly a reclaim. Start it again.
- **Capacity is not guaranteed.** A start can fail because there is no Spot capacity in the zone
  right now. Try again shortly.

## The GPU stack

Ready on first boot, from the Deep Learning VM image: the NVIDIA driver, CUDA and PyTorch, plus
`nvtop` for watching the card, Gemma 4 31B pulled into Ollama, and the image's own tutorial
notebooks symlinked into your home directory.

Two of the workspace's live metrics are about this, and both are expected to look unfinished for the
first few minutes of a *new* workspace:

| Metric | While starting | Once ready |
|---|---|---|
| **GPU Usage** | `driver not ready` | utilisation and VRAM used |
| **Demo model** | `downloading (journalctl -u coder-gpu-demo)` | `gemma4:31b ready` |

The model pull is ~20 GB and runs in the background, so the workspace is usable well before it
finishes. If it is interrupted it retries on the next boot (stop and start the workspace), and it does not run again once it has succeeded, so stopping
and starting the workspace will not drag it down a second time. `journalctl -u coder-gpu-demo` is
the log if you want to watch it.

`nvidia-smi` is the check on the card itself, and `nvtop` is the live view.

## Good to know

The networking and identity model of the [`gce`](../gce/README.md) template applies here too: no
external IP, egress through Cloud NAT and Private Google Access, an agent that authenticates by
instance identity, and a service account holding no roles.

- **Docker is not set up for you.** Unlike `gce`, this template's startup script installs no Docker
  and does not add `coder` to the `docker` group; the GPU stack reaches the card directly.

- **An unknown `TERM` falls back to `xterm-256color`.** Ghostty and kitty advertise a terminfo entry
  the image does not carry, and `coder ssh` hands it straight to the remote shell, which breaks
  `tput`, `clear`, `less` and vim. The shell rc replaces only a `TERM` the box cannot resolve, so a
  valid one is left as it is.

Templates are described in the repository [`README.md`](../../README.md); what this one provisions
and why is [§8](../../docs/ARCHITECTURE.md#8-identity-and-templates).
