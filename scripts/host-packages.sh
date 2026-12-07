#!/usr/bin/env bash
# cn-vulcan/scripts/host-packages.sh — host packages the stack depends on
# (idempotent, sudo).
#   smartmontools            smartctl for the pre-flight SMART tests and by hand
#                            (the smartctl-exporter container carries its own).
#   udisks2 + udisks2-lvm2   what Cockpit's Storage page talks to on the host
#                            (the Cockpit web service itself runs in a container
#                            and pushes its bridge over SSH; only this D-Bus
#                            service has to exist on the host).
set -euo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends smartmontools udisks2 udisks2-lvm2
systemctl enable --now udisks2.service >/dev/null 2>&1 || true
echo
dpkg -l smartmontools udisks2 udisks2-lvm2 | awk 'NR>5{print $1, $2, $3}'
