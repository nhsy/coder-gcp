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
