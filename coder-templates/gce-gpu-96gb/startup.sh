#!/usr/bin/env bash
#
# GCE startup script for Coder GPU VM workspaces. Runs as root on every boot.
#
# Deliberately free of Terraform interpolation so that shellcheck and the
# pre-commit hook lint it like any other script in this repo. The one dynamic
# value -- the agent's init script -- is read from instance metadata at runtime
# rather than templated in. A .tftpl would work only until this file grows a
# shell variable of its own, at which point every "$" would have to be written
# "$$" and the file would stop being valid bash.
#
# This script runs at least twice on a fresh GPU workspace: install-nvidia-driver
# in the instance metadata makes Compute Engine install the driver on first boot
# and then reboot, and google-startup-scripts.service runs the script again
# afterwards. Every step below therefore has to be idempotent -- the coder user,
# the unit files, the model pull -- and none may assume it is running for the
# first time.
#
set -euo pipefail

readonly CODER_USER="coder"
readonly INIT_SCRIPT="/usr/local/share/coder-init.sh"
readonly UNIT="/etc/systemd/system/coder-agent.service"
readonly METADATA="http://metadata.google.internal/computeMetadata/v1/instance/attributes"

# GPU section, below the agent. Two minutes rather than the seven an install and
# reboot would need: the image ships the driver loaded, so nvidia-smi answers on
# the first poll in practice, and this bound exists for the narrow race below
# rather than for an install. If it has not answered by then the driver is not
# coming, and everything after this wait -- nvtop, the tutorials, Ollama, the
# demo unit -- is waiting behind it, so failing at two minutes is worth more
# than waiting longer to say the same thing.
readonly DRIVER_WAIT_SECONDS=120
readonly DRIVER_POLL_SECONDS=10
readonly DEMO_SCRIPT="/usr/local/share/coder-gpu-demo.sh"
readonly DEMO_UNIT="/etc/systemd/system/coder-gpu-demo.service"

# The agent runs unprivileged and the image ships no coder user, so create one.
# Guarded because a stopped instance re-runs this whole script on restart.
if ! id "${CODER_USER}" >/dev/null 2>&1; then
  useradd --create-home --shell=/bin/bash --groups=sudo "${CODER_USER}"
  echo "${CODER_USER} ALL=(ALL) NOPASSWD:ALL" >"/etc/sudoers.d/${CODER_USER}"
  chmod 0440 "/etc/sudoers.d/${CODER_USER}"
fi

# No token is fetched here. The init script authenticates with an instance
# identity token minted by this same metadata server, which is the whole reason
# the workspace VMs carry a service account at all.
curl -fsS -H 'Metadata-Flavor: Google' "${METADATA}/coder-init-b64" \
  | base64 -d >"${INIT_SCRIPT}"
chmod 0755 "${INIT_SCRIPT}"

# Supervised rather than exec'd. Handing the startup script's own PID to the
# agent would make the agent *be* google-startup-scripts.service: if it exited,
# nothing would restart it and the workspace would stay unreachable until the
# instance was rebooted.
cat >"${UNIT}" <<'UNITFILE'
[Unit]
Description=Coder Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=coder
Group=coder
WorkingDirectory=/home/coder
Environment=HOME=/home/coder
ExecStart=/bin/bash /usr/local/share/coder-init.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNITFILE

systemctl daemon-reload
systemctl enable coder-agent.service
# restart, not start: a rebuilt workspace arrives with a fresh init script and
# the unit may already be running the previous one.
systemctl restart coder-agent.service

###
# GPU. Everything from here down is deliberately after the agent unit is
# running: the driver wait below is bounded at two minutes and the model pull
# runs to several, and anything ahead of the agent delays the workspace becoming
# reachable by that much on an instance that bills throughout. The agent does
# not need the GPU to register, and a reachable workspace with a GPU still
# initialising is debuggable -- an unreachable one is not.
#
# Every command here is explicitly non-fatal, because the file keeps
# "set -euo pipefail" and an aborted script skips everything after the failure:
# one unguarded nvidia-smi on a driverless boot would cost the banner, the demo
# unit and the tutorial symlinks at once.
###

# Poll on the exit status, not on the binary existing. During the first-boot
# install nvidia-smi appears on PATH before the kernel module is loaded, so
# "command -v nvidia-smi" passes while nvidia-smi itself still fails.
wait_for_gpu() {
  local deadline=$((SECONDS + DRIVER_WAIT_SECONDS))
  while ((SECONDS < deadline)); do
    if nvidia-smi >/dev/null 2>&1; then
      return 0
    fi
    sleep "${DRIVER_POLL_SECONDS}"
  done
  return 1
}

# No installer fallback. There used to be one -- fetch cuda_installer.pyz and
# install the driver when the wait timed out -- and it was removed because it
# could not run: the image family this template pins ships the driver, so the
# wait above returns on its first poll and the fallback was never once executed.
# Untested recovery code is worse than none, because it reads as safety while
# nobody knows whether it works, and its first real run would be on an already
# broken instance. If the image is ever changed to one without a driver, the
# banner below says so plainly, which is the more useful answer.
gpu_ready="false"
if wait_for_gpu; then
  gpu_ready="true"
fi

# Banner markers so this is greppable in a long boot log. The serial console is
# the first thing to read when a GPU workspace misbehaves, and it is readable
# with gcloud compute instances get-serial-port-output --
# compute.instances.getSerialPortOutput is already in the custom role.
if [[ "${gpu_ready}" == "true" ]]; then
  echo "### CODER GPU: BEGIN nvidia-smi"
  nvidia-smi || true
  # The feature detail the default table omits. This is the line that confirms
  # 96 GB and the Blackwell compute capability rather than a fractional shape.
  nvidia-smi --query-gpu=name,driver_version,memory.total,compute_cap,pcie.link.gen.current --format=csv || true
  echo "### CODER GPU: END nvidia-smi"
else
  # Explicit, because a workspace with no GPU registers and looks healthy in
  # the dashboard exactly like one with a working GPU. A silent absence must
  # never read as a clean boot.
  echo "### CODER GPU: FAILED -- nvidia-smi still does not answer after the fallback installer"
fi

# The image ships runnable GPU material already, which is why no CUDA samples,
# gpu-burn or PyTorch benchmark are installed here. None of it is visible to
# the coder user created above, because it lives under /usr/share and under the
# image's own user's home. Symlink rather than copy: the boot disk is
# convenience, not durable storage, and a copy would drift from the image.
link_tutorials() {
  local src="$1" dest="/home/${CODER_USER}/$2"
  if [[ -d "${src}" && ! -e "${dest}" ]]; then
    ln -s "${src}" "${dest}" || return 0
    chown -h "${CODER_USER}:${CODER_USER}" "${dest}" || true
  fi
}

link_tutorials /usr/share/tutorials tutorials
link_tutorials /home/jupyter/tutorials tutorials-fastai

# nvtop, and only nvtop: an htop-style view of the card, which is the one thing
# nvidia-smi does not give on its own. `nvidia-smi dmon` scrolls and `-l 1`
# redraws, but neither shows utilisation history or sorts processes by VRAM,
# which is exactly what someone demonstrating a model on this card wants to
# point at.
#
# From apt rather than pip, so it needs no python environment and no network
# beyond the archive the image already trusts. Guarded on the binary so a
# restart does not re-run apt, and non-fatal throughout: a workspace with a
# working GPU and no monitor is still a working workspace.
if ! command -v nvtop >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get update -qq || true
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nvtop || true
  if command -v nvtop >/dev/null 2>&1; then
    echo "### CODER GPU: nvtop installed"
  else
    echo "### CODER GPU: nvtop install failed -- nvidia-smi dmon is the fallback"
  fi
fi

# The installer creates, enables and starts ollama.service itself -- the model
# server, running as its own ollama user on 127.0.0.1:11434. Nothing here
# writes that unit. Re-running the installer is a no-op, but the guard skips
# the download entirely on the boot after the driver reboot.
if ! command -v ollama >/dev/null 2>&1; then
  curl -fsSL https://ollama.com/install.sh | sh || true
fi

# The pull is its own unit rather than an inline command or a backgrounded one.
# Inline, a 20 GB download would hold google-startup-scripts.service open for
# its whole duration -- and would sit in front of anything ever added below it,
# which is how the agent restart ends up behind a model pull the first time
# this section grows. Backgrounded with "&" it would instead be reaped, because
# systemd's default KillMode=control-group
# kills surviving children of the cgroup when that unit exits, and it would do
# so partway and non-deterministically. A unit also puts the pull in
# "journalctl -u coder-gpu-demo", which is where someone will look for it.
#
# Constants are literal in here rather than expanded from above: the heredoc is
# quoted so that the demo script is verbatim, lint-clean bash of its own.
cat >"${DEMO_SCRIPT}" <<'DEMOSCRIPT'
#!/usr/bin/env bash
#
# First-boot Ollama demo for the GPU workspace template. Run by
# coder-gpu-demo.service, never directly by startup.sh.
#
# No "set -e": a failed pull must leave a usable workspace with a working GPU,
# so this script reports and exits 0 rather than failing its unit.
#
set -uo pipefail

readonly MODEL="gemma4:31b"
readonly MARKER="/var/lib/coder-gpu-demo/model-pulled"
readonly LOG="/var/log/coder-gpu-demo.log"

# Serial console *and* a log file: the console is what survives an instance
# that never becomes reachable, the file is what a user can read from inside.
exec > >(tee -a "${LOG}") 2>&1

echo "### CODER GPU DEMO: start $(date -Is)"

# Written only on a successful pull, so an interrupted download retries on the
# next boot rather than being skipped forever. The weights live on the
# Hyperdisk and survive a stop, so this is what keeps a stop/start cycle from
# re-pulling tens of GB through the Cloud NAT shared with the GKE nodes and
# every pod workspace.
if [[ -f "${MARKER}" ]]; then
  echo "### CODER GPU DEMO: ${MODEL} already pulled, nothing to do"
  exit 0
fi

# The agent must not wait on the GPU, but the demo must: a pull onto a
# driverless instance would land the model on the CPU.
for _ in $(seq 1 60); do
  if nvidia-smi >/dev/null 2>&1; then
    break
  fi
  sleep 10
done

echo "### CODER GPU DEMO: pulling ${MODEL}"
if ! ollama pull "${MODEL}"; then
  echo "### CODER GPU DEMO: pull failed, will retry on next boot"
  exit 0
fi

mkdir -p "$(dirname "${MARKER}")"
touch "${MARKER}"

# One short generation and then ollama ps, so the log records the model
# actually resident on the GPU rather than merely downloaded.
ollama run "${MODEL}" "Reply with one short sentence confirming you are running." || true
ollama ps || true

echo "### CODER GPU DEMO: done $(date -Is)"
exit 0
DEMOSCRIPT
chmod 0755 "${DEMO_SCRIPT}"

# ollama pull is an API call to ollama.service, so this unit has to order
# itself after it: without After=/Wants= a first-boot pull races the server's
# own startup and fails with a connection error that reads as a network fault.
# The demo unit runs as the coder user (see below), so the two paths it writes
# have to exist and be owned before it starts -- /var/log and /var/lib are
# root-owned, and the script's own mkdir would fail there as coder.
mkdir -p /var/lib/coder-gpu-demo
touch /var/log/coder-gpu-demo.log
chown "${CODER_USER}:${CODER_USER}" /var/lib/coder-gpu-demo /var/log/coder-gpu-demo.log || true

cat >"${DEMO_UNIT}" <<'DEMOUNIT'
[Unit]
Description=Coder GPU demo (first-boot Ollama model pull)
After=network-online.target
After=ollama.service
Wants=network-online.target
Wants=ollama.service

[Service]
Type=oneshot
RemainAfterExit=yes

# As the coder user, not root: this is the account the workspace's owner uses,
# so anything ollama leaves in a home directory -- history, config -- belongs to
# them and is readable without sudo. It needs no privilege of its own, since the
# pull is an API call to ollama.service and the two paths it writes are chowned
# above.
User=coder
Group=coder

# HOME is not optional here, and it must match that user. systemd does not set
# HOME for a service unless the unit says so, and the ollama CLI resolves its
# model directory through os.UserHomeDir() at startup and *panics* when that
# fails -- before doing anything, with a Go stack trace naming envconfig rather
# than the missing variable. coder-agent.service sets HOME for the same reason.
Environment=HOME=/home/coder

# The server listens here and the CLI defaults to it; naming it means a changed
# server address breaks with an obvious error rather than a connection refused.
Environment=OLLAMA_HOST=127.0.0.1:11434

ExecStart=/bin/bash /usr/local/share/coder-gpu-demo.sh

[Install]
WantedBy=multi-user.target
DEMOUNIT

systemctl daemon-reload || true
systemctl enable coder-gpu-demo.service || true
# --no-block, because systemctl start on a Type=oneshot unit waits for it to
# finish -- which here is a download of tens of GB.
systemctl start --no-block coder-gpu-demo.service || true
