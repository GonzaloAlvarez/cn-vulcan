# cn-vulcan

The host edge and host services of `vulcan.lan`, the homelab's build and coding server (HP ProDesk 600 G2 SFF, i7-6700, 62 GB, Debian 13, `10.0.0.231`).

vulcan runs several stacks, so this repo holds what exists once per host, the way `cn-home` does on kaiser and `cn-authentik` does on neptune:

| Piece | What it does |
|---|---|
| `traefik-lan` | Host-network Traefik: 80/443 with step-ca leaves, and TCP 2222 for GitLab's git-over-SSH. Sibling stacks publish on `127.0.0.1:<port>` and get a router in `traefik-lan/dynamic.yml.tmpl`. |
| `cockpit` | System console at `https://system.vulcan.lan`, LAN only. |
| `watchtower` | The one Watchtower for the host, with SMTP notifications. |
| `node-exporter-lan`, `smartctl-exporter`, `promtail-lan` | Host metrics, SMART for the four drives and the journal, all to kaiser (`grafana.kaiser.lan`, dashboard *vulcan.lan overview*). |
| `scripts/host-*.sh` | The sudo steps: disks, mounts and boot guards, firewall, packages, the sshd exception for Cockpit. |

Application stacks on this host: [cn-gitlab](../cn-gitlab/).

## Health checks

```sh
docker compose -p cn-vulcan ps                       # six services Up
findmnt /srv/docker /srv/ci /var/lib/docker /var/lib/containerd   # four mounts, all on the SSD
df -h / /home /srv/docker /srv/ci
sudo vgs; sudo lvs                                   # main, ssd (docker 80G + ci 200G), hdd (no LVs)
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9100/metrics   # 200
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9633/metrics   # 200
curl -sI https://system.vulcan.lan | head -1         # 200, step-ca leaf
sudo ufw status | grep cn-vulcan                     # four rules
~/dev/amun-docker/verify --host vulcan.lan           # from the Mac
```

## Storage layout

| VG | Drives | LVs | Purpose |
|---|---|---|---|
| `main` | NVMe (partition 4) | `home` 420 GB | `/home`, including GitLab's data under `~/cn-gitlab/data` |
| `ssd` | Samsung SATA SSD 477 GB | `docker` 80 GB → `/srv/docker`; `ci` 200 GB → `/srv/ci`; about 197 GB free | Docker's stores; the CI daemon's store; later the artifact tier |
| `hdd` | Seagate 931 GB + WD 466 GB (1.36 TB) | none yet | later the repository tier (image cache, package mirrors) |

`/` is only 31 GB. Docker 29 keeps images in containerd's store, which is **not** under `/var/lib/docker`, so both `/var/lib/docker` and `/var/lib/containerd` are bind mounts of directories on `/srv/docker`.

When you create LVs on `hdd`, pin each to one drive (`lvcreate -n <name> -L <size> hdd /dev/disk/by-id/<drive>-part1`) or mirror it (`--type raid1 -m1`, up to 466 GB). A linear LV that spans both drives is lost when either fails, and the two drives also differ in physical block size (4096 on the Seagate, 512 on the WD; LVM warns about it). Both magnetic drives are about ten years old, and the Seagate has three old uncorrectable-read entries in its error log (no reallocated or pending sectors): check the SMART row on the dashboard before trusting either with a sole copy of anything.

**Kernel names are not stable on this host.** The SSD was `sdc` when Debian was installed and `sda` after the next reboot. Use `/dev/disk/by-id/…` (and `…-part1`) for anything done by hand: `pvremove`, `wipefs`, `smartctl`, `lvcreate` with a PV argument. The SMART dashboard labels drives by kernel name too; `smartctl_device{model_name=…}` tells which is which.

Grow a volume online: `sudo lvextend -r -L +50G ssd/ci`.

## First install

Order matters: the disks and mounts come before Docker.

1. **Address.** pfSense static mapping `10.0.0.231` for MAC `dc:4a:3e:67:bb:8a` (cn-home `LAN_STATIC_MAPPINGS`), DNS records in `cn-dnsdhcpd/dns/records.tsv` and pfSense Host Overrides in cn-home `LAN_HOSTS` for `system.vulcan.lan`, `gitlab.vulcan.lan`, `gitlab.lab.gn.al`, `registry.lab.gn.al`, `pages.lab.gn.al`. Reboot to take the lease. The address must stay outside `10.0.0.192/27`, which `k8s-router` advertises to the tailnet.
2. **Disks.** Review the plan, then apply:
   ```sh
   sudo ./scripts/host-storage.sh         # prints every disk, its serial, its state and the plan
   sudo ./scripts/host-storage.sh --apply
   ./scripts/host-boot.sh                 # prints what would change
   sudo ./scripts/host-boot.sh --apply
   sudo reboot                            # the four mounts must come back on their own
   ```
   A wiped partition table does not mean an empty disk: old filesystems survive underneath and reappear once a partition is created at the same offset. The script probes each new partition and stops if it finds anything; `ALLOW_OLD_DATA=1` lets it continue once you have looked. `sudo HDD_DISKS= ./scripts/host-storage.sh --apply` sets up the SSD alone and leaves the magnetic drives for a later run.
3. **Docker.** `sudo apt-get update` must be clean, then `amun docker`. Check `df -h /` does not grow after a `docker pull`.
4. **Secrets.** `kauket request vulcan` on the host (once), `kauket approve` on the Mac, then `kauket get vulcan.cn_vulcan_env`.
5. **Host steps and the stack.**
   ```sh
   sudo ./scripts/host-packages.sh
   sudo ./scripts/host-firewall.sh
   sudo ./scripts/host-cockpit.sh     # sshd: passwords from loopback only, for Cockpit
   ./setup.sh
   amun docker         # installs docker-compose@cn-vulcan and the reconcile cron
   ```
6. **Monitoring.** `./grafana/build-dashboards.py` writes the dashboard into `../cn-observability`; the scrape jobs and alerts are in that repo. Deploy with `~/dev/cn-home/deploy --with-observability`.

## Deploy a change

```sh
cd ~/cn-vulcan && git pull && ./setup.sh
```

`setup.sh` re-renders the three templates and recreates only the containers whose rendered file changed. Traefik does not watch its file here (CI containers can exhaust inotify instances, and a failed watch serves no routes), so a route change is a recreate of `traefik-lan`: a few seconds without LAN ingress on this host, including git SSH.

To add a stack to this host: publish its backend on `127.0.0.1:<port>`, add routers inside the `LLM-AGENT EDIT TARGET` block of `traefik-lan/dynamic.yml.tmpl`, add any new variable to the `envsubst` list in `setup.sh` and to `.env.example`, register the names in Technitium and pfSense, then `./setup.sh`.

## Cockpit

Sign in at `https://system.vulcan.lan` with a **host account and its password**, for example `gonzalo` and its Linux (PAM) password.

The container is only the Cockpit web service. It takes the user name and password from the login page, logs in to the host's sshd on `127.0.0.1` with them, and pushes its bridge over that SSH session. So:

- The host's sshd is key-only (amun). `scripts/host-cockpit.sh` adds one exception, in `/etc/ssh/sshd_config.d/10-cn-vulcan-cockpit.conf`: passwords are accepted for connections coming **from the host itself** (`Match Address 127.0.0.1,::1`). From the LAN and the tailnet sshd still offers public keys only. `sudo ./scripts/host-cockpit.sh --remove` takes the exception away again (Cockpit logins then fail).
- Changing the password is `passwd` on the host. Any account that can log in to the host can log in to Cockpit; what it may do there is what it may do on the host.
- Administrative access uses the account's sudo rights (`gonzalo`: passwordless).
- The Storage page needs `udisks2` and `udisks2-lvm2` on the host. Networking and Software Updates stay empty: the host uses ifupdown, not NetworkManager, and has no PackageKit.
- **LAN only.** There is no Consul registration and no tailnet route, and the router refuses `10.1.1.158` (infra-exit), which is the address tailnet clients arrive from when they use the LAN subnet route. Break-glass from outside is SSH to the host.
- The login page is a place where the account password can be guessed from the LAN, a few tries per SSH connection. Keep that password a real one. (Accepted by the operator on 2026-12-07 in exchange for signing in with the normal account.)

## State, backup, restore

Stateless apart from the certificates, which are not backed up by design:

| State | Where | After a loss |
|---|---|---|
| step-ca certificates | volume `traefik_lan_acme` | re-issued on start (7-day leaves) |

`.env` is `vulcan.cn_vulcan_env` in Kauket. The LVM layout is reproducible from `scripts/host-storage.sh`.

## Updates

Watchtower runs daily at 04:00 for every container on the host that does not carry `com.centurylinklabs.watchtower.enable=false`. Pinned here: `traefik:v3.6.9` (fleet-wide pin; move with the other hosts) and `smartctl-exporter:v0.13.0` (same pin as kaiser, so both feed one dashboard; move together). GitLab, its runner and the CI daemon are pinned and upgraded deliberately from cn-gitlab.

## Troubleshooting

- **`TRAEFIK DEFAULT CERT` on a name.** step-ca HTTP-01 failed: the name is missing in Technitium or in pfSense's Host Overrides, or UFW does not admit port 80 from pki.
- **Docker does not start after a reboot.** `systemctl status docker` shows which guard refused: a missing mount (`findmnt /var/lib/docker`; check the SSD and `sudo vgs`) or no network yet (`cn-vulcan-wait-network`, retried by systemd until the lease arrives).
- **A route change has no effect.** The file provider does not watch; run `./setup.sh`.
- **Cockpit login fails with the right password.** `journalctl -u ssh | tail` shows what sshd saw. "Failed password … from 127.0.0.1" means the password is wrong for that account. No password attempt at all means the loopback exception is missing (`sudo ./scripts/host-cockpit.sh`; check with `sudo sshd -T -C user=gonzalo,host=localhost,addr=127.0.0.1 | grep passwordauthentication`). A host-key error in `docker compose logs cockpit` means the host key changed: `./setup.sh` rewrites `cockpit/known_hosts`, then recreate `cockpit`.
- **After an unexpected reboot**, sweep for containers that snapshotted an empty resolver: `sudo sh -c 'grep -l "NO EXTERNAL NAMESERVERS" /var/lib/docker/containers/*/resolv.conf'` and recreate what it lists.
