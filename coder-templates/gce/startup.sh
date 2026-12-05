#!/usr/bin/env bash
#
# GCE startup script for Coder VM workspaces. Runs as root on every boot.
#
# Deliberately free of Terraform interpolation so that shellcheck and the
# pre-commit hook lint it like any other script in this repo. The one dynamic
# value -- the agent's init script -- is read from instance metadata at runtime
# rather than templated in. A .tftpl would work only until this file grows a
# shell variable of its own, at which point every "$" would have to be written
# "$$" and the file would stop being valid bash.
#
set -euo pipefail

readonly CODER_USER="coder"
readonly INIT_SCRIPT="/usr/local/share/coder-init.sh"
readonly UNIT="/etc/systemd/system/coder-agent.service"
readonly METADATA="http://metadata.google.internal/computeMetadata/v1/instance/attributes"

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
# Docker. Everything from here down is deliberately after the agent unit is
# running, for the reason the GPU template does the same with its driver: this
# is a repository fetch and five package installs over Cloud NAT, and anything
# placed ahead of the agent delays the workspace becoming reachable by exactly
# that much, on an instance that bills throughout. A reachable workspace whose
# Docker is still installing is debuggable -- an unreachable one is not.
#
# Every command here is explicitly non-fatal, because the file keeps
# "set -euo pipefail" and an abort after the agent is already up would present
# as a broken boot rather than as the slow mirror it usually is. A workspace
# with no Docker is degraded; a script that stopped halfway is a puzzle.
#
# docker-ce from Docker's own repository rather than Ubuntu's docker.io: this
# template exists for the work a pod cannot do, which means a current engine
# with buildx and compose as first-class plugins. The distro package ships
# neither and trails the release.
###

readonly DOCKER_KEYRING="/etc/apt/keyrings/docker.asc"
readonly DOCKER_LIST="/etc/apt/sources.list.d/docker.list"

# Each step returns rather than relying on "set -e", which is disabled inside a
# function called as an "if" condition -- without the explicit returns a failed
# apt-get update would carry straight on into the install and report success.
install_docker() {
  local arch codename

  install -m 0755 -d /etc/apt/keyrings || return 1
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o "${DOCKER_KEYRING}" || return 1
  chmod a+r "${DOCKER_KEYRING}" || return 1

  arch="$(dpkg --print-architecture)" || return 1
  # shellcheck source=/dev/null
  codename="$(. /etc/os-release && echo "${VERSION_CODENAME}")" || return 1
  echo "deb [arch=${arch} signed-by=${DOCKER_KEYRING}] https://download.docker.com/linux/ubuntu ${codename} stable" \
    >"${DOCKER_LIST}" || return 1

  DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || return 1
}

# Guarded on the binary so a stopped-and-started instance does not re-run apt on
# every boot. Banner markers for the same reason the GPU template uses them: the
# serial console is the first thing to read when a workspace comes up wrong.
if ! command -v docker >/dev/null 2>&1; then
  echo "### CODER DOCKER: installing"
  if install_docker; then
    echo "### CODER DOCKER: installed -- $(docker --version)"
  else
    echo "### CODER DOCKER: install failed -- the workspace is up, Docker is not"
  fi
fi

# The package enables and starts docker.service itself, so nothing here writes a
# unit; this only asserts it, unconditionally and cheaply, so that an engine
# left disabled by hand comes back on the next boot rather than silently not.
systemctl enable --now docker.service >/dev/null 2>&1 || true

# The docker group is created by the package, so this has to follow the install.
# The agent restart is the load-bearing half. Supplementary groups are read once,
# when a process starts, and every "coder ssh" session is a child of
# coder-agent.service -- which was started above, before this group existed. Skip
# the restart and the coder user is in the docker group everywhere except the one
# place they use it, and "docker ps" answers with a permission denied on the
# socket until the workspace is stopped and started. Conditional on the
# membership not already holding, so the reboot case -- where it does -- does not
# drop every session in a working workspace to fix nothing.
if getent group docker >/dev/null 2>&1 && ! grep -qw docker <<<"$(id -nG "${CODER_USER}")"; then
  usermod -aG docker "${CODER_USER}" || true
  systemctl restart coder-agent.service || true
  echo "### CODER DOCKER: ${CODER_USER} added to the docker group, agent restarted"
fi
