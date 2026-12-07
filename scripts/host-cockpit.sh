#!/usr/bin/env bash
# cn-vulcan/scripts/host-cockpit.sh — let Cockpit log in with the host's own
# accounts and passwords (idempotent, sudo).
#
# The Cockpit container is only a web service: it logs in to this host over
# SSH on 127.0.0.1 with the user name and password typed at its login page.
# amun's sshd is key-only (00-amun.conf: PasswordAuthentication no), so that
# login would always fail. This adds ONE exception:
#
#   Match Address 127.0.0.1,::1
#       PasswordAuthentication yes
#
# Passwords are accepted only for connections that originate on this host.
# From the LAN and the tailnet sshd still offers public keys only. A Match
# block in a drop-in ends with that file, so it cannot leak into other
# settings. The new configuration is validated with `sshd -t` before sshd is
# reloaded, and the file is removed again if validation fails.
#
#   sudo ./scripts/host-cockpit.sh            # install
#   sudo ./scripts/host-cockpit.sh --remove   # back to key-only everywhere
set -euo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
export PATH="/usr/sbin:/sbin:$PATH"
F=/etc/ssh/sshd_config.d/10-cn-vulcan-cockpit.conf
effective() {  # effective() ADDR -> yes|no
  sshd -T -C "user=${SUDO_USER:-root},host=localhost,addr=$1" 2>/dev/null | awk '$1=="passwordauthentication"{print $2}'
}
case "${1:-}" in
  --remove)
    rm -f "$F"; sshd -t && systemctl reload ssh
    echo "removed $F; passwords from loopback: $(effective 127.0.0.1)"; exit 0 ;;
  "") ;;
  -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

cat > "$F" <<'CONF'
# cn-vulcan/scripts/host-cockpit.sh — Cockpit (a container on this host) logs
# in over SSH from loopback with the account's password. Everything else stays
# key-only (00-amun.conf).
Match Address 127.0.0.1,::1
    PasswordAuthentication yes
CONF
chmod 0644 "$F"
if ! sshd -t; then rm -f "$F"; echo "sshd -t rejected the drop-in; removed it, nothing changed" >&2; exit 1; fi
systemctl reload ssh

lo="$(effective 127.0.0.1)"; lan="$(effective 10.0.0.50)"; tail="$(effective 100.64.0.9)"
echo "password logins: from this host = $lo; from the LAN = $lan; from the tailnet = $tail"
[[ "$lo" == yes && "$lan" == no && "$tail" == no ]] || { echo "unexpected sshd policy — check $F and /etc/ssh/sshd_config.d/" >&2; exit 1; }
