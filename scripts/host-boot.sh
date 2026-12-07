#!/usr/bin/env bash
# cn-vulcan/scripts/host-boot.sh — mounts and boot guards for Docker on vulcan
# (idempotent, sudo). Run AFTER scripts/host-storage.sh and BEFORE `amun docker`.
#
#   ./scripts/host-boot.sh            # show what would change
#   sudo ./scripts/host-boot.sh --apply
#
# Why: / is 31 GB. Docker 29 keeps images in containerd's store
# (/var/lib/containerd), NOT under /var/lib/docker, so both directories must
# live on the SSD or images fill the root filesystem.
#
#   /dev/mapper/ssd-docker -> /srv/docker
#       /srv/docker/docker      --bind--> /var/lib/docker
#       /srv/docker/containerd  --bind--> /var/lib/containerd
#   /dev/mapper/ssd-ci     -> /srv/ci      (cn-gitlab's CI daemon uses /srv/ci/docker)
#
# Guards, so a missing SSD can never make Docker fill /:
#   * fstab entries are `nofail`: the host still boots and answers SSH.
#   * the empty mountpoints are immutable (chattr +i): nothing can be written
#     into them while the volume is not mounted.
#   * containerd.service and docker.service get RequiresMountsFor= and an
#     ExecStartPre `mountpoint -q`: without the volume they do not start.
#   * docker.service waits for a default route and a nameserver before it
#     starts. This host uses ifupdown `allow-hotplug` + DHCP, where dockerd can
#     otherwise come up before the lease and containers keep an empty resolver
#     (homelab CLAUDE.md gotcha 13). On timeout the unit fails and systemd
#     retries, so Docker starts as soon as the network is there.
set -euo pipefail
export PATH="/usr/sbin:/sbin:$PATH"

SSD_VG="${SSD_VG:-ssd}"
APPLY=0
case "${1:-}" in
  ""|--plan) ;;
  --apply) APPLY=1 ;;
  -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

log() { printf '\033[1;36m[boot]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

DOCKER_DEV="/dev/mapper/${SSD_VG}-docker"
CI_DEV="/dev/mapper/${SSD_VG}-ci"
MARK="# cn-vulcan host-boot.sh"
FSTAB_LINES=(
  "${DOCKER_DEV} /srv/docker ext4 defaults,nofail,x-systemd.device-timeout=30s 0 2"
  "${CI_DEV} /srv/ci ext4 defaults,nofail,x-systemd.device-timeout=30s 0 2"
  "/srv/docker/docker /var/lib/docker none bind,nofail,x-systemd.requires-mounts-for=/srv/docker 0 0"
  "/srv/docker/containerd /var/lib/containerd none bind,nofail,x-systemd.requires-mounts-for=/srv/docker 0 0"
)

[[ -b "$DOCKER_DEV" && -b "$CI_DEV" ]] || die "$DOCKER_DEV / $CI_DEV missing — run scripts/host-storage.sh --apply first"

# Docker data that already sits on / would be hidden by the mounts.
for d in /var/lib/docker /var/lib/containerd; do
  if [[ -d "$d" ]] && ! mountpoint -q "$d" && [[ -n "$(ls -A "$d" 2>/dev/null)" ]]; then
    die "$d already has content on the root filesystem. Stop docker and containerd, move it aside, then re-run."
  fi
done

log "plan:"
for l in "${FSTAB_LINES[@]}"; do
  if grep -qF "$l" /etc/fstab; then echo "  fstab: present   $l"; else echo "  fstab: ADD       $l"; fi
done
echo "  mountpoints /srv/docker /srv/ci /var/lib/docker /var/lib/containerd: created empty, chattr +i"
echo "  directories on the volumes: /srv/docker/{docker,containerd}, /srv/ci/docker"
echo "  /usr/local/sbin/cn-vulcan-wait-network"
echo "  /etc/systemd/system/containerd.service.d/10-cn-vulcan-storage.conf"
echo "  /etc/systemd/system/docker.service.d/10-cn-vulcan-storage.conf"
echo "  /etc/systemd/system/docker.service.d/20-cn-vulcan-wait-network.conf"
if (( ! APPLY )); then echo; log "plan only — nothing changed. Apply with: sudo $0 --apply"; exit 0; fi

[[ "$(id -u)" -eq 0 ]] || die "--apply needs root (sudo)"

# ── mountpoints: empty and immutable while unmounted ────────────────────────
for d in /srv/docker /srv/ci /var/lib/docker /var/lib/containerd; do
  if mountpoint -q "$d"; then continue; fi
  mkdir -p "$d"
  chattr +i "$d" 2>/dev/null || log "WARNING: could not set the immutable flag on $d"
done

# ── fstab ───────────────────────────────────────────────────────────────────
if ! grep -qF "$MARK" /etc/fstab; then
  cp -a /etc/fstab "/etc/fstab.pre-cn-vulcan"
  printf '\n%s (do not edit by hand; re-run the script)\n' "$MARK" >> /etc/fstab
fi
for l in "${FSTAB_LINES[@]}"; do
  grep -qF "$l" /etc/fstab || { echo "$l" >> /etc/fstab; log "fstab: added $l"; }
done
systemctl daemon-reload

# ── mount the volumes, then the binds ───────────────────────────────────────
for d in /srv/docker /srv/ci; do mountpoint -q "$d" || mount "$d"; done
install -d -m 0710 -o root -g root /srv/docker/docker /srv/ci/docker
install -d -m 0711 -o root -g root /srv/docker/containerd
for d in /var/lib/docker /var/lib/containerd; do mountpoint -q "$d" || mount "$d"; done

# ── network wait ────────────────────────────────────────────────────────────
cat > /usr/local/sbin/cn-vulcan-wait-network <<'WAIT'
#!/bin/sh
# Installed by cn-vulcan/scripts/host-boot.sh. Blocks docker.service until the
# host has a default route and a nameserver (DHCP lease arrived). Fails after
# 120 s so systemd's Restart= tries again instead of starting Docker blind.
i=0
while [ "$i" -lt 120 ]; do
  if ip -4 route show default 2>/dev/null | grep -q . && grep -q '^nameserver' /etc/resolv.conf 2>/dev/null; then
    exit 0
  fi
  i=$((i + 1)); sleep 1
done
echo "cn-vulcan-wait-network: no default route / nameserver after 120 s" >&2
exit 1
WAIT
chmod 0755 /usr/local/sbin/cn-vulcan-wait-network

# ── systemd drop-ins ────────────────────────────────────────────────────────
install -d -m 0755 /etc/systemd/system/containerd.service.d /etc/systemd/system/docker.service.d
cat > /etc/systemd/system/containerd.service.d/10-cn-vulcan-storage.conf <<'UNIT'
# cn-vulcan/scripts/host-boot.sh — never start on an unmounted image store.
[Unit]
RequiresMountsFor=/var/lib/containerd
[Service]
ExecStartPre=/usr/bin/mountpoint -q /var/lib/containerd
UNIT
cat > /etc/systemd/system/docker.service.d/10-cn-vulcan-storage.conf <<'UNIT'
# cn-vulcan/scripts/host-boot.sh — never start on an unmounted data root.
[Unit]
RequiresMountsFor=/var/lib/docker /var/lib/containerd
[Service]
ExecStartPre=/usr/bin/mountpoint -q /var/lib/docker
UNIT
cat > /etc/systemd/system/docker.service.d/20-cn-vulcan-wait-network.conf <<'UNIT'
# cn-vulcan/scripts/host-boot.sh — homelab CLAUDE.md gotcha 13.
[Service]
ExecStartPre=/usr/local/sbin/cn-vulcan-wait-network
UNIT
systemctl daemon-reload

echo
log "result:"
# findmnt takes ONE mountpoint per call (two arguments mean source + target).
for d in /srv/docker /srv/ci /var/lib/docker /var/lib/containerd; do
  findmnt -no TARGET,SOURCE,FSTYPE,SIZE,AVAIL "$d" || die "$d is not mounted"
done
echo
log "next: reboot once and check the four mounts come back, then: amun docker"
