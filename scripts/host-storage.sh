#!/usr/bin/env bash
# cn-vulcan/scripts/host-storage.sh — one-time LVM layout for vulcan's data disks.
#
#   sudo ./scripts/host-storage.sh            # plan: show every disk and what would happen
#   sudo ./scripts/host-storage.sh --apply
# (without sudo the plan still prints, but disks show as "unknown": reading
# their signatures needs root)
#
# Result (the NVMe with / and VG `main` is never touched):
#   VG ssd  = the SATA SSD            LV docker (80G, ext4)  -> /srv/docker
#                                     LV ci     (200G, ext4) -> /srv/ci
#                                     rest unallocated (artifact tier, later)
#   VG hdd  = both magnetic drives    no LVs (repository tier, later)
#
# Each disk gets a GPT label and ONE partition of type "Linux LVM" spanning it;
# the partition is the PV. Mounting and fstab are scripts/host-boot.sh's job.
#
# Safety: disks are addressed by /dev/disk/by-id (model + serial), never sdX.
# The kernel names are NOT stable: on vulcan the SSD was sdc at install time and
# sda after the next reboot. Use the by-id paths for anything done by hand too
# (pvremove, wipefs, smartctl): /dev/disk/by-id/<id> and <id>-part1.
# A disk is acted on only when it is PRISTINE (no partitions and no signature
# other than an empty GPT label). A disk that already carries the expected
# layout is skipped, so a re-run is a no-op. Anything else aborts before the
# first write. Nothing here wipes a filesystem: clear a used disk by hand.
#
# When LVs are created on VG hdd later, pin each to ONE drive
#   lvcreate -n pypi -L 100G hdd /dev/disk/by-id/<drive>-part1
# or mirror it across both (`--type raid1 -m1`, up to the smaller drive). A
# plain linear LV that spans both drives is lost when either fails.
#
# SSD only (leave the magnetic drives alone for now): pass an empty list,
#   sudo HDD_DISKS= ./scripts/host-storage.sh --apply
# and run the script again without it later to add VG hdd.
#
# A wiped partition table does not mean an empty disk. Old filesystems and LVM
# volumes survive underneath and reappear the moment a partition is created at
# the same offset (all three of vulcan's disks were like that: an old Proxmox
# install, half of a 2 TB datastore, a Windows system disk). After partitioning,
# the script therefore probes the new partition and STOPS if it finds anything;
# ALLOW_OLD_DATA=1 wipes the signature and continues, once you have decided the
# old contents can go. An old LVM PV that is still part of a volume group must
# be released by hand first (sudo pvremove -ff -y <partition>).
#
# Rehearsal on scratch devices (loop files, a VM): override the variables below,
# e.g. SSD_DISK=/dev/loop10 HDD_DISKS="/dev/loop11 /dev/loop12" SSD_VG=t_ssd
#      HDD_VG=t_hdd DOCKER_LV_SIZE=200M CI_LV_SIZE=300M
set -euo pipefail
export PATH="/usr/sbin:/sbin:$PATH"

SSD_DISK="${SSD_DISK:-/dev/disk/by-id/ata-SAMSUNG_MZ7LN512HCHP-000H1_S1ZNNXAG802828}"
HDD_DISKS="${HDD_DISKS-/dev/disk/by-id/ata-ST1000DX001-1NS162-SSHD_Z4YDR094 /dev/disk/by-id/ata-WDC_WD5000AAKX-60U6AA0_WD-WCC2E3YD1AYD}"
SSD_VG="${SSD_VG:-ssd}"
HDD_VG="${HDD_VG:-hdd}"
DOCKER_LV_SIZE="${DOCKER_LV_SIZE:-80G}"
CI_LV_SIZE="${CI_LV_SIZE:-200G}"
LVM_PART_GUID="E6D6D379-F507-44C2-A23C-238F2A3DF928"

APPLY=0
case "${1:-}" in
  ""|--plan) ;;
  --apply) APPLY=1 ;;
  -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

log()  { printf '\033[1;36m[storage]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
settle() { udevadm settle 2>/dev/null || true; }

read -r -a HDDS <<< "$HDD_DISKS"
ALL_DISKS=("$SSD_DISK" "${HDDS[@]}")

# ── inspection ──────────────────────────────────────────────────────────────
first_part() {  # first partition node of a disk, empty if none
  lsblk -nrpo NAME,TYPE "$1" | awk '$2=="part"{print $1; exit}'
}
part_count() { lsblk -nrpo NAME,TYPE "$1" | awk '$2=="part"' | wc -l | tr -d ' '; }

# pristine | done | stale:<type> | unknown | dirty:<why>
disk_state() {
  local dev="$1" n sigs part ptype=""
  [[ -b "$dev" ]] || { echo "dirty:not a block device"; return; }
  # Signatures can only be read as root. Without it the disk would LOOK clean.
  [[ -r "$dev" ]] || { echo "unknown"; return; }
  n="$(part_count "$dev")"
  if [[ "$n" == "1" ]]; then
    part="$(first_part "$dev")"
    ptype="$(blkid -o value -s TYPE "$part" 2>/dev/null || true)"
    # Already an LVM PV: ours from an earlier run (its volumes may well be
    # mounted and in use by now) or a foreign one, which ensure_vg refuses.
    [[ "$ptype" == "LVM2_member" ]] && { echo "done"; return; }
  fi
  if lsblk -nro MOUNTPOINTS "$dev" | grep -q .; then echo "dirty:something on it is mounted"; return; fi
  if [[ "$n" == "0" ]]; then
    sigs="$(wipefs --no-act --noheadings --output TYPE "$dev" 2>/dev/null | sort -u | tr '\n' ' ')"
    for s in $sigs; do
      case "$s" in gpt|PMBR) ;; *) echo "dirty:signature '$s' on the whole disk"; return ;; esac
    done
    echo pristine; return
  fi
  [[ "$n" == "1" ]] || { echo "dirty:$n partitions"; return; }
  # One partition with something else in it: either a real filesystem, or the
  # leftover of an earlier run of this script that stopped on old data.
  echo "stale:${ptype:-empty}"
}

root_disk() {
  local src pk
  src="$(findmnt -no SOURCE / 2>/dev/null || true)"
  [[ -n "$src" ]] || return 0
  # -s walks up to the parents, -l prints a plain list (no tree characters)
  pk="$(lsblk -nslo NAME,TYPE "$src" 2>/dev/null | awk '$2=="disk"{print $1; exit}')"
  if [[ -n "$pk" ]]; then echo "/dev/$pk"; fi
}

vg_of() { pvs --noheadings -o vg_name "$1" 2>/dev/null | tr -d ' ' || true; }

# ── plan ────────────────────────────────────────────────────────────────────
ROOT_DISK="$(root_disk || true)"
declare -A STATE
log "disks (by-id path -> kernel name, size, model, serial, rotational):"
for d in "${ALL_DISKS[@]}"; do
  [[ -e "$d" ]] || die "$d does not exist (wrong host, or the drive is missing)"
  real="$(readlink -f "$d")"
  [[ "$real" != "$ROOT_DISK" ]] || die "$d is the disk holding / — refusing"
  STATE["$d"]="$(disk_state "$d")"
  printf '  %s\n    -> %s\n       state: %s\n' "$d" \
    "$(lsblk -dno NAME,SIZE,MODEL,SERIAL,ROTA "$real" | tr -s ' ')" "${STATE[$d]}"
done

UNKNOWN=0
for d in "${ALL_DISKS[@]}"; do
  case "${STATE[$d]}" in
    dirty:*) die "$d is not pristine (${STATE[$d]#dirty:}). Nothing was changed. Clear it by hand if it is really meant for this layout." ;;
    stale:*)
      [[ "${ALLOW_OLD_DATA:-0}" == 1 || "${STATE[$d]}" == stale:empty ]] \
        || die "$d has one partition holding old '${STATE[$d]#stale:}' contents. Nothing was changed.
       Look at what it is first; if it can go, re-run with ALLOW_OLD_DATA=1." ;;
    unknown) UNKNOWN=1 ;;
  esac
done
if (( UNKNOWN )); then
  echo
  log "state 'unknown': reading a disk's signatures needs root. For a real plan run: sudo $0"
  (( ! APPLY )) || die "--apply needs root (sudo)"
fi

echo
log "plan:"
for d in "${ALL_DISKS[@]}"; do
  case "${STATE[$d]}" in
    pristine) echo "  $d: GPT label + one Linux LVM partition, pvcreate" ;;
    stale:*)  echo "  $d: existing partition, WIPE its old '${STATE[$d]#stale:}' signature, pvcreate" ;;
    unknown)  echo "  $d: (not inspected) GPT label + one Linux LVM partition, pvcreate — only if it turns out pristine" ;;
    *)        echo "  $d: already partitioned as an LVM PV — skip" ;;
  esac
done
echo "  VG $SSD_VG  <- $SSD_DISK"
echo "  LV $SSD_VG/docker $DOCKER_LV_SIZE ext4 (label vulcan-docker)"
echo "  LV $SSD_VG/ci     $CI_LV_SIZE ext4 (label vulcan-ci)"
if (( ${#HDDS[@]} )); then
  echo "  VG $HDD_VG  <- ${HDDS[*]}"
  echo "  VG $HDD_VG keeps all its space unallocated"
else
  echo "  VG $HDD_VG: skipped (HDD_DISKS is empty)"
fi

if (( ! APPLY )); then
  echo
  log "plan only — nothing changed. Apply with: sudo $0 --apply"
  exit 0
fi

# ── apply ───────────────────────────────────────────────────────────────────
[[ "$(id -u)" -eq 0 ]] || die "--apply needs root (sudo)"

declare -A PART
for d in "${ALL_DISKS[@]}"; do
  if [[ "${STATE[$d]}" == pristine ]]; then
    log "partitioning $d"
    printf 'label: gpt\n,,%s\n' "$LVM_PART_GUID" | sfdisk --quiet --wipe always "$d"
    settle
    blockdev --rereadpt "$(readlink -f "$d")" 2>/dev/null || true
    settle
    p="$(first_part "$d")"
    [[ -n "$p" ]] || die "no partition appeared on $d after sfdisk"
    old_sig="$(blkid -p -o value -s TYPE "$p" 2>/dev/null || true)"
    if [[ -n "$old_sig" ]]; then
      if [[ "${ALLOW_OLD_DATA:-0}" == 1 ]]; then
        log "old '$old_sig' contents found on $p — wiping the signature (ALLOW_OLD_DATA=1)"
        wipefs --all --quiet "$p"
      else
        die "$p holds old '$old_sig' contents that were hidden under the wiped partition table.
       Nothing on it was overwritten. Look at what it is first (lsblk -f, sudo pvs); if it can go,
       re-run with ALLOW_OLD_DATA=1 (an old LVM PV in a volume group needs: sudo pvremove -ff -y $p)."
      fi
    fi
    log "pvcreate $p"
    pvcreate -y -q "$p"
  elif [[ "${STATE[$d]}" == stale:* ]]; then
    p="$(first_part "$d")"
    log "wiping the old '${STATE[$d]#stale:}' signature on $p, pvcreate"
    wipefs --all --quiet "$p"
    pvcreate -y -q "$p"
  else
    p="$(first_part "$d")"
  fi
  PART["$d"]="$p"
done

ensure_vg() {  # ensure_vg NAME PV...
  local vg="$1"; shift
  if vgs "$vg" >/dev/null 2>&1; then
    for pv in "$@"; do
      [[ "$(vg_of "$pv")" == "$vg" ]] || die "VG $vg exists but $pv is not one of its PVs (it is in '$(vg_of "$pv")')"
    done
    log "VG $vg already exists with the expected PVs — skip"
  else
    for pv in "$@"; do
      [[ -z "$(vg_of "$pv")" ]] || die "$pv already belongs to VG '$(vg_of "$pv")'"
    done
    log "vgcreate $vg $*"
    vgcreate -q "$vg" "$@"
  fi
}
ensure_vg "$SSD_VG" "${PART[$SSD_DISK]}"
if (( ${#HDDS[@]} )); then
  hdd_parts=(); for d in "${HDDS[@]}"; do hdd_parts+=("${PART[$d]}"); done
  ensure_vg "$HDD_VG" "${hdd_parts[@]}"
fi

ensure_lv() {  # ensure_lv VG NAME SIZE LABEL
  local vg="$1" name="$2" size="$3" label="$4" dev="/dev/$1/$2"
  if lvs "$vg/$name" >/dev/null 2>&1; then
    log "LV $vg/$name already exists — skip"
  else
    log "lvcreate $vg/$name $size"
    lvcreate -y -q -W y -n "$name" -L "$size" "$vg"
    settle
  fi
  if [[ -z "$(blkid -o value -s TYPE "$dev" 2>/dev/null || true)" ]]; then
    log "mkfs.ext4 $dev (label $label)"
    mkfs.ext4 -q -m 1 -L "$label" "$dev"
  else
    log "$dev already has a filesystem — skip mkfs"
  fi
}
ensure_lv "$SSD_VG" docker "$DOCKER_LV_SIZE" vulcan-docker
ensure_lv "$SSD_VG" ci     "$CI_LV_SIZE"     vulcan-ci

echo
log "result:"
RESULT_VGS=("$SSD_VG"); if (( ${#HDDS[@]} )); then RESULT_VGS+=("$HDD_VG"); fi
pvs -o pv_name,vg_name,pv_size,pv_free 2>/dev/null
vgs -o vg_name,pv_count,lv_count,vg_size,vg_free "${RESULT_VGS[@]}"
lvs -o lv_name,vg_name,lv_size "${RESULT_VGS[@]}" 2>/dev/null || true
echo
log "next: sudo ./scripts/host-boot.sh"
