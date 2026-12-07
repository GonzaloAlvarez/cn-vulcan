#!/usr/bin/env bash
# cn-vulcan — idempotent bring-up of the host edge on vulcan.lan.
#
# The .env is Kauket-managed (vulcan.cn_vulcan_env); this script never
# generates application secrets and never touches UFW, fstab or packages (the
# scripts/host-*.sh files do, with sudo). It:
#   1. checks the host owns VULCAN_IP and that Docker's stores are on the SSD
#   2. fetches the step-ca root once
#   3. renders traefik-lan/dynamic.yml, cockpit/cockpit.conf and
#      promtail/promtail.yml from .env
#   4. wires the Cockpit login key (see README "Cockpit"): the key itself is
#      created once, interactively, because its passphrase is the login password
#   5. brings the stack up and recreates the containers whose rendered config
#      changed (single-file bind mounts; Traefik does not watch its file)
#
#   sudo ./scripts/host-storage.sh --apply && sudo ./scripts/host-boot.sh --apply
#   amun docker
#   kauket get vulcan.cn_vulcan_env       # installs .env (0600)
#   sudo ./scripts/host-packages.sh && sudo ./scripts/host-firewall.sh
#   ./setup.sh
#   amun docker                           # resiliency units for this stack
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

case "${1:-}" in
  "") ;;
  -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

log()  { printf '\n\033[1;36m[setup]\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33mWARNING:\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
env_get() { grep -E "^${1}=" .env 2>/dev/null | head -1 | cut -d= -f2- || true; }
sha() { [[ -f "$1" ]] && sha256sum "$1" | cut -d' ' -f1 || echo none; }

[[ -f .env ]] || die ".env not found. Run: kauket get vulcan.cn_vulcan_env"
for k in VULCAN_IP ADMIN_EMAIL SYSTEM_LAN_HOST GITLAB_HOST REGISTRY_HOST PAGES_HOST GITLAB_LAN_ALIAS \
         SMTP_HOST SMTP_FROM SMTP_USERNAME SMTP_PASSWORD ALERT_EMAIL; do
  [[ -n "$(env_get "$k")" ]] || die "$k is empty in .env"
done
VULCAN_IP="$(env_get VULCAN_IP)"
KAISER_IP="$(env_get KAISER_IP)"; KAISER_IP="${KAISER_IP:-10.1.1.140}"
TAILNET_ROUTER_IP="$(env_get TAILNET_ROUTER_IP)"; TAILNET_ROUTER_IP="${TAILNET_ROUTER_IP:-10.1.1.158}"

ip -4 -o addr show | grep -q " ${VULCAN_IP}/" \
  || die "this host does not own ${VULCAN_IP} (pfSense static mapping + lease renewal first)"
for d in /var/lib/docker /var/lib/containerd; do
  mountpoint -q "$d" || die "$d is not a mountpoint: Docker would write to the 31 GB root. Run scripts/host-boot.sh --apply first."
done

# ── step-ca root CA ─────────────────────────────────────────────────────────
mkdir -p certs
PKI="$(env_get PKI_HOST)"; PKI="${PKI:-pki.lan}"
if [[ ! -s certs/root_ca.crt ]]; then
  log "fetching step-ca root CA from http://${PKI}/cert/ca.crt"
  curl -sSf "http://${PKI}/cert/ca.crt" -o certs/root_ca.crt || die "could not fetch root CA"
fi

# ── render templates ────────────────────────────────────────────────────────
log "rendering traefik-lan/dynamic.yml, cockpit/cockpit.conf, promtail/promtail.yml"
before_traefik="$(sha traefik-lan/dynamic.yml)"
before_cockpit="$(sha cockpit/cockpit.conf)"
before_promtail="$(sha promtail/promtail.yml)"
SYSTEM_LAN_HOST="$(env_get SYSTEM_LAN_HOST)" GITLAB_HOST="$(env_get GITLAB_HOST)" \
REGISTRY_HOST="$(env_get REGISTRY_HOST)" PAGES_HOST="$(env_get PAGES_HOST)" \
GITLAB_LAN_ALIAS="$(env_get GITLAB_LAN_ALIAS)" TAILNET_ROUTER_IP="$TAILNET_ROUTER_IP" \
  envsubst '${SYSTEM_LAN_HOST} ${GITLAB_HOST} ${REGISTRY_HOST} ${PAGES_HOST} ${GITLAB_LAN_ALIAS} ${TAILNET_ROUTER_IP}' \
  < traefik-lan/dynamic.yml.tmpl > traefik-lan/dynamic.yml
SYSTEM_LAN_HOST="$(env_get SYSTEM_LAN_HOST)" \
  envsubst '${SYSTEM_LAN_HOST}' < cockpit/cockpit.conf.tmpl > cockpit/cockpit.conf
KAISER_IP="$KAISER_IP" envsubst '${KAISER_IP}' < promtail/promtail.yml.tmpl > promtail/promtail.yml

# ── Cockpit login key ───────────────────────────────────────────────────────
# The passphrase of cockpit/id_cockpit IS the Cockpit login password (the
# container decrypts the key with whatever is typed at the login page), so the
# key is created interactively and an unencrypted key is refused.
COCKPIT=1
if [[ ! -f cockpit/id_cockpit ]]; then
  if [[ -t 0 ]]; then
    log "creating the Cockpit login key — choose a passphrase; it becomes the Cockpit password for user $USER"
    ssh-keygen -q -t ed25519 -C "cockpit@vulcan" -f cockpit/id_cockpit
  else
    COCKPIT=0
    warn "cockpit/id_cockpit is missing and this is not a terminal — skipping Cockpit. Run ./setup.sh once from an interactive shell."
  fi
fi
if (( COCKPIT )); then
  if ssh-keygen -y -P "" -f cockpit/id_cockpit >/dev/null 2>&1; then
    die "cockpit/id_cockpit has NO passphrase: Cockpit would accept any password. Delete it and re-run ./setup.sh."
  fi
  [[ -f cockpit/id_cockpit.pub ]] || die "cockpit/id_cockpit.pub is missing (regenerate the pair)"
  chmod 0600 cockpit/id_cockpit
  pub_blob="$(awk '{print $2}' cockpit/id_cockpit.pub)"
  mkdir -p ~/.ssh && chmod 0700 ~/.ssh && touch ~/.ssh/authorized_keys && chmod 0600 ~/.ssh/authorized_keys
  if ! grep -qF "$pub_blob" ~/.ssh/authorized_keys; then
    log "authorizing the Cockpit key for $USER (loopback sources only)"
    printf 'from="127.0.0.1,::1" %s\n' "$(cat cockpit/id_cockpit.pub)" >> ~/.ssh/authorized_keys
  fi
  # Pin the host key instead of trusting on first use.
  hostkey="$(awk '{print $1" "$2}' /etc/ssh/ssh_host_ed25519_key.pub)"
  printf '127.0.0.1 %s\nlocalhost %s\n' "$hostkey" "$hostkey" > cockpit/known_hosts
fi

# ── bring the stack up ──────────────────────────────────────────────────────
log "docker compose config --quiet"
if (( COCKPIT )); then SERVICES=(); else
  # The bind sources for cockpit do not exist yet; Docker would create them as directories.
  mapfile -t SERVICES < <(docker compose config --services | grep -vx cockpit)
fi
docker compose config --quiet
log "docker compose up -d"
if (( COCKPIT )); then docker compose up -d --remove-orphans; else docker compose up -d "${SERVICES[@]}"; fi

recreate=()
[[ "$before_traefik" != none && "$before_traefik" != "$(sha traefik-lan/dynamic.yml)" ]] && recreate+=(traefik-lan)
(( COCKPIT )) && [[ "$before_cockpit" != none && "$before_cockpit" != "$(sha cockpit/cockpit.conf)" ]] && recreate+=(cockpit)
[[ "$before_promtail" != none && "$before_promtail" != "$(sha promtail/promtail.yml)" ]] && recreate+=(promtail-lan)
if (( ${#recreate[@]} )); then
  log "rendered config changed — recreating: ${recreate[*]}"
  docker compose up -d --force-recreate --no-deps "${recreate[@]}"
fi

# ── checks ──────────────────────────────────────────────────────────────────
log "checks"
code() { curl -s -o /dev/null -m 5 -w '%{http_code}' "$@" || true; }
c="$(code http://127.0.0.1:9100/metrics)";  [[ "$c" == 200 ]] && echo "  node-exporter-lan: ok"   || warn "node-exporter-lan answered '$c' on :9100"
c="$(code http://127.0.0.1:9633/metrics)";  [[ "$c" == 200 ]] && echo "  smartctl-exporter: ok"   || warn "smartctl-exporter answered '$c' on :9633"
if (( COCKPIT )); then
  c="$(code http://127.0.0.1:19090/)";      [[ "$c" =~ ^(200|401)$ ]] && echo "  cockpit: listening"  || warn "cockpit answered '$c' on 127.0.0.1:19090 (docker compose logs cockpit)"
fi
c="$(code -k --resolve "$(env_get SYSTEM_LAN_HOST):443:127.0.0.1" "https://$(env_get SYSTEM_LAN_HOST)/")"
[[ "$c" =~ ^(200|401)$ ]] && echo "  traefik-lan -> cockpit: $c" || warn "https://$(env_get SYSTEM_LAN_HOST) answered '$c' through traefik-lan"
ufw_out="$(sudo -n /usr/sbin/ufw status 2>/dev/null || true)"
for p in 443 2222 9100 9633; do
  grep -q "$p" <<<"$ufw_out" || warn "UFW has no rule for port $p — run: sudo ./scripts/host-firewall.sh"
done
dpkg -s udisks2-lvm2 >/dev/null 2>&1 || warn "udisks2-lvm2 is not installed (Cockpit's Storage page) — run: sudo ./scripts/host-packages.sh"

cat <<SUMMARY

cn-vulcan is up.
  Cockpit:  https://$(env_get SYSTEM_LAN_HOST)   (LAN only; user $USER, password = the Cockpit key passphrase)
  Metrics:  ${VULCAN_IP}:9100 (node) and :9633 (SMART) — kaiser (${KAISER_IP}) only; dashboard on https://grafana.kaiser.lan
  Edge:     80/443 (step-ca) and 2222 (git SSH) for the stacks on this host
Next: amun docker (first time) · add co-tenant routers in traefik-lan/dynamic.yml.tmpl.
SUMMARY
