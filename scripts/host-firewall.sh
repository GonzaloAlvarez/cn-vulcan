#!/usr/bin/env bash
# cn-vulcan/scripts/host-firewall.sh — UFW rules for vulcan (idempotent, sudo).
#
# Only host-network services listen on LAN addresses (traefik-lan and the two
# kaiser exporters), so UFW is the host-level gate; every Docker-published port
# on this host is loopback-only (published ports bypass UFW).
#   80,443  from the LAN prefixes: LAN ingress + step-ca HTTP-01 (pki validates
#           on :80 through pfSense).
#   2222    from the LAN prefixes: GitLab git-over-SSH (traefik-lan TCP
#           entrypoint). Tailnet clients in exit-LAN mode arrive from
#           infra-exit's LAN address, which is inside 10.0.0.0/8 too.
#   443     from the Docker bridges: CI job containers and the CI daemon reach
#           gitlab/registry.lab.gn.al on this host's LAN address (hairpin).
#   9100,9633 from kaiser only: node-exporter-lan and smartctl-exporter for
#           cn-observability.
set -euo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
UFW=/usr/sbin/ufw
[[ -x "$UFW" ]] || { echo "$UFW not found (amun core installs it)" >&2; exit 1; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KAISER_IP="${KAISER_IP:-$(grep -E '^KAISER_IP=' "$HERE/.env" 2>/dev/null | cut -d= -f2- || true)}"
KAISER_IP="${KAISER_IP:-10.1.1.140}"

"$UFW" allow proto tcp from 10.0.0.0/8 to any port 80,443 comment 'cn-vulcan traefik-lan: LAN ingress + step-ca HTTP-01'
"$UFW" allow proto tcp from 10.0.0.0/8 to any port 2222 comment 'cn-vulcan traefik-lan: GitLab git-over-SSH'
"$UFW" allow proto tcp from 172.16.0.0/12 to any port 443 comment 'cn-vulcan: CI containers reach gitlab/registry through traefik-lan'
"$UFW" allow proto tcp from "$KAISER_IP" to any port 9100,9633 comment 'cn-vulcan kaiser-only: node + smartctl exporters for cn-observability'
echo
"$UFW" status numbered | grep -E 'cn-vulcan' || true
