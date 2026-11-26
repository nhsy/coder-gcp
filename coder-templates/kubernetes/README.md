# Kubernetes workspace

A pod on the cluster's `workspaces` node pool, with a persistent home volume. This is the default
choice and suits most work: the pool keeps one warm node, so a start is seconds rather than the
couple of minutes a VM takes, and `/home/coder` survives a stop.

Reach for `gce` instead when you need something a pod cannot give you — nested virtualisation,
Docker, kernel work — or `gce-gpu-96gb` when you need a GPU.

## Parameters

| Parameter | What it does | Default | Changeable later |
|---|---|---|---|
| `cpu` | Cores, 2 or 4 | `2` | yes |
| `memory` | GB of RAM, 4 or 8 | `4` | yes |
| `home_disk_size` | GB for `/home/coder`, 10-100 | `20` | **no** |

`home_disk_size` is fixed at create time on purpose. The volume's name is immutable and the storage
class deletes its backing disk when the claim goes, so a control that changed it would be a control
that silently wiped your home directory. Pick the size you want up front.

`cpu` and `memory` *are* changeable, but a change restarts the workspace — see below.

## IDEs

PyCharm, over the agent's tunnel. It must be PyCharm **Professional**; Community cannot act as a
remote backend. Nothing is opened to the network to make this work.

## Good to know

- **`/home/coder` persists, the rest of the container does not.** Anything installed outside your
  home directory is gone on the next start. Put it in git, or in a dotfiles repo.
- **Changing `cpu` or `memory` restarts the workspace.** The deployment replaces the pod rather than
  rolling it, because a rolling update cannot mount the home volume while the outgoing pod still
  holds it. Save your work first.
- **The home volume is pinned to one zone.** It binds to whichever zone the pod first landed in, and
  the workspace pool is deliberately single-zone so a restart always finds it again.
- **The agent talks to coderd inside the cluster.** It connects to coderd's in-cluster Service
  rather than the public URL, so it never goes through a load balancer. Your browser, the CLI and
  the PyCharm link still use the public URL.
- **The pod runs in a gVisor sandbox.** A userspace kernel sits between your code and the node's,
  so `uname -r` reports `4.19.0-gvisor`. Privileged containers, `perf`, eBPF and FUSE are out, and
  creating or stat-ing many small files is roughly three times slower than on a plain container.
  Large `node_modules` installs and builds of that kind are better on `gce`.
- **There is no web terminal button.** Under gVisor the browser terminal freezes after drawing
  the prompt, so it is hidden. A saved terminal link still opens and freezes the same way. Use
  `coder ssh`, VS Code or PyCharm instead, which all work.
- **The pod carries no Kubernetes credential.** The service account token is not mounted, and a
  network policy blackholes the node metadata server. Nothing in a workspace needs either.
- **The image is a pinned tag** mirrored into the deployment's own Artifact Registry, not pulled
  from Docker Hub at start time. It changes when the deployment's operator bumps and re-mirrors it.
- **An unknown `TERM` falls back to `xterm-256color`.** Ghostty and kitty advertise a terminfo entry
  the image does not carry, and `coder ssh` hands it straight to the remote shell, which breaks
  `tput`, `clear`, `less` and vim. The shell rc replaces only a `TERM` the box cannot resolve, so a
  valid one is left as it is. The workspace also gets a `~/.profile` if it has none: the home volume
  mounts over the image's `/home/coder` and hides the copy that would normally be there, and a login
  shell — which is what `ssh` and the web terminal start — reads that file rather than `~/.bashrc`.

Templates are described in the repository [`README.md`](../../README.md); what this one provisions
and why is [§8](../../docs/ARCHITECTURE.md#8-identity-and-templates).
