#!/usr/bin/env python3
"""Generate the vulcan.lan host overview for kaiser's Grafana.

    ./grafana/build-dashboards.py [path/to/cn-observability]

Writes grafana/dist/vulcan-overview.json and, when a cn-observability checkout
is found (default: ../cn-observability next to this repo), copies it to
config/grafana/provisioning/dashboards/vulcan-overview.json there. Nothing on
vulcan consumes it: kaiser scrapes vulcan's node-exporter-lan (:9100) and
smartctl-exporter (:9633) with host="vulcan" and its Loki holds the host
journal. Keep the uid stable (vulcan-overview). Panel helpers follow
cn-nvr/grafana/build-dashboards.py.
"""
import json, pathlib, sys

ROOT = pathlib.Path(__file__).resolve().parent
PROM = {"type": "prometheus", "uid": "prometheus"}
LOKI = {"type": "loki", "uid": "loki"}
H = 'host="vulcan"'
# Filesystems worth a panel: root (31 GB), the NVMe home volume (GitLab data),
# the SSD volume holding Docker's and containerd's stores, the CI daemon's store.
MOUNTS = [("/", "/ (root, 31 GB)"), ("/home", "/home (NVMe, GitLab data)"),
          ("/srv/docker", "/srv/docker (SSD, Docker)"), ("/srv/ci", "/srv/ci (SSD, CI)")]
RED = [{"color": "green", "value": None}, {"color": "orange", "value": 75}, {"color": "red", "value": 90}]
UPDOWN = [{"type": "value", "options": {"0": {"text": "DOWN", "color": "red"}, "1": {"text": "UP", "color": "green"}}}]
OKFAIL = [{"type": "value", "options": {"0": {"text": "FAILING", "color": "red"}, "1": {"text": "OK", "color": "green"}}}]
BAD0 = [{"color": "red", "value": None}, {"color": "green", "value": 1}]


def q(expr, legend=None, ref="A", instant=False):
    t = {"datasource": PROM, "expr": expr, "refId": ref}
    if legend:
        t["legendFormat"] = legend
    if instant:
        t["instant"] = True
    return t


def row(pid, title, y):
    return {"id": pid, "type": "row", "title": title, "collapsed": False,
            "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []}


def stat(pid, title, targets, x, y, w, h, unit=None, thresholds=None, decimals=None, mappings=None,
         color_mode="value", text_mode="auto"):
    fc = {"unit": unit} if unit else {}
    if decimals is not None:
        fc["decimals"] = decimals
    fc["thresholds"] = {"mode": "absolute", "steps": thresholds or [{"color": "green", "value": None}]}
    if mappings:
        fc["mappings"] = mappings
    return {"id": pid, "type": "stat", "title": title, "datasource": PROM, "targets": targets,
            "gridPos": {"x": x, "y": y, "w": w, "h": h},
            "fieldConfig": {"defaults": fc, "overrides": []},
            "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                        "colorMode": color_mode, "graphMode": "none", "textMode": text_mode, "orientation": "auto"}}


def ts(pid, title, targets, x, y, w, h, unit=None, min_=None, max_=None, stack=False, thresholds=None):
    fc = {"custom": {"lineWidth": 1, "fillOpacity": 10, "showPoints": "never"}}
    if stack:
        fc["custom"]["stacking"] = {"mode": "normal", "group": "A"}
    if unit:
        fc["unit"] = unit
    if min_ is not None:
        fc["min"] = min_
    if max_ is not None:
        fc["max"] = max_
    if thresholds:
        fc["thresholds"] = {"mode": "absolute", "steps": thresholds}
        fc["custom"]["thresholdsStyle"] = {"mode": "line"}
    return {"id": pid, "type": "timeseries", "title": title, "datasource": PROM, "targets": targets,
            "gridPos": {"x": x, "y": y, "w": w, "h": h},
            "fieldConfig": {"defaults": fc, "overrides": []},
            "options": {"legend": {"displayMode": "list", "placement": "bottom", "showLegend": True},
                        "tooltip": {"mode": "multi", "sort": "desc"}}}


def logs(pid, title, expr, x, y, w, h):
    return {"id": pid, "type": "logs", "title": title, "datasource": LOKI,
            "targets": [{"datasource": LOKI, "expr": expr, "refId": "A"}],
            "gridPos": {"x": x, "y": y, "w": w, "h": h},
            "options": {"showTime": True, "wrapLogMessage": True, "sortOrder": "Descending",
                        "dedupStrategy": "none", "enableLogDetails": True, "prettifyLogMessage": False}}


def fs_used(mount):
    return (f'(1 - node_filesystem_avail_bytes{{{H},mountpoint="{mount}"}}'
            f' / node_filesystem_size_bytes{{{H},mountpoint="{mount}"}}) * 100')


def vulcan_overview():
    p = []
    y = 0
    # ── at a glance ──────────────────────────────────────────────────────
    p.append(row(1, "At a glance", y)); y += 1
    p.append(stat(2, "Node exporter", [q('up{job="vulcan-node"}')], 0, y, 3, 4, mappings=UPDOWN, thresholds=BAD0))
    p.append(stat(3, "SMART exporter", [q('up{job="vulcan-smart"}')], 3, y, 3, 4, mappings=UPDOWN, thresholds=BAD0))
    p.append(stat(4, "Uptime", [q(f'time() - node_boot_time_seconds{{{H}}}')], 6, y, 3, 4, unit="s", decimals=1))
    p.append(stat(5, "CPU usage", [q(f'(1 - avg(rate(node_cpu_seconds_total{{{H},mode="idle"}}[5m]))) * 100')], 9, y, 3, 4,
                  unit="percent", decimals=0, thresholds=RED))
    p.append(stat(6, "Memory used", [q(f'(1 - node_memory_MemAvailable_bytes{{{H}}} / node_memory_MemTotal_bytes{{{H}}}) * 100')],
                  12, y, 3, 4, unit="percent", decimals=0, thresholds=RED))
    p.append(stat(7, "Load (5m) per core", [q(f'node_load5{{{H}}} / count(count by (cpu) (node_cpu_seconds_total{{{H},mode="idle"}}))')],
                  15, y, 3, 4, unit="short", decimals=2,
                  thresholds=[{"color": "green", "value": None}, {"color": "orange", "value": 1}, {"color": "red", "value": 2}]))
    p.append(stat(8, "Drives failing SMART", [q(f'count(smartctl_device_smart_status{{{H}}} == 0) or vector(0)')], 18, y, 3, 4,
                  thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 1}]))
    p.append(stat(9, "Hottest drive", [q(f'max(smartctl_device_temperature{{{H},temperature_type="current"}})')], 21, y, 3, 4,
                  unit="celsius", decimals=0,
                  thresholds=[{"color": "green", "value": None}, {"color": "orange", "value": 50}, {"color": "red", "value": 60}]))
    y += 4
    for i, (mount, label) in enumerate(MOUNTS):
        p.append(stat(10 + i, f"Disk used: {label}", [q(fs_used(mount))], i * 6, y, 6, 4, unit="percent", decimals=0, thresholds=RED))
    y += 4

    # ── trends ───────────────────────────────────────────────────────────
    p.append(row(20, "Trends", y)); y += 1
    p.append(ts(21, "CPU usage by mode", [q(f'avg by (mode) (rate(node_cpu_seconds_total{{{H}}}[5m])) * 100', "{{mode}}")],
                0, y, 12, 8, unit="percent", min_=0, stack=True))
    p.append(ts(22, "Memory", [q(f'node_memory_MemTotal_bytes{{{H}}}', "total"),
                               q(f'node_memory_MemTotal_bytes{{{H}}} - node_memory_MemAvailable_bytes{{{H}}}', "used", ref="B"),
                               q(f'node_memory_SwapTotal_bytes{{{H}}} - node_memory_SwapFree_bytes{{{H}}}', "swap used", ref="C")],
                12, y, 12, 8, unit="bytes", min_=0))
    y += 8
    p.append(ts(23, "Load average", [q(f'node_load1{{{H}}}', "1m"), q(f'node_load5{{{H}}}', "5m", ref="B"),
                                     q(f'node_load15{{{H}}}', "15m", ref="C")], 0, y, 12, 7, unit="short", min_=0))
    p.append(ts(24, "Network throughput (per interface)", [
        q(f'rate(node_network_receive_bytes_total{{{H},device!~"lo|docker.*|br-.*|veth.*|tailscale.*"}}[5m]) * 8', "rx {{device}}"),
        q(f'rate(node_network_transmit_bytes_total{{{H},device!~"lo|docker.*|br-.*|veth.*|tailscale.*"}}[5m]) * 8', "tx {{device}}", ref="B")],
        12, y, 12, 7, unit="bps", min_=0))
    y += 7

    # ── storage ──────────────────────────────────────────────────────────
    p.append(row(30, "Storage", y)); y += 1
    p.append(ts(31, "Filesystem usage", [q(fs_used(m), label, ref=chr(65 + i)) for i, (m, label) in enumerate(MOUNTS)],
                0, y, 12, 8, unit="percent", min_=0, max_=100,
                thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 90}]))
    p.append(ts(32, "Disk I/O (per drive)", [
        q(f'rate(node_disk_read_bytes_total{{{H},device!~"loop.*|dm-.*"}}[5m])', "read {{device}}"),
        q(f'rate(node_disk_written_bytes_total{{{H},device!~"loop.*|dm-.*"}}[5m])', "write {{device}}", ref="B")],
        12, y, 12, 8, unit="Bps", min_=0))
    y += 8
    p.append(ts(33, "Free space", [q(f'node_filesystem_avail_bytes{{{H},mountpoint="{m}"}}', label, ref=chr(65 + i))
                                   for i, (m, label) in enumerate(MOUNTS)], 0, y, 12, 7, unit="bytes", min_=0))
    p.append(ts(34, "Disk busy time (per drive)", [
        q(f'rate(node_disk_io_time_seconds_total{{{H},device!~"loop.*|dm-.*"}}[5m]) * 100', "{{device}}")],
        12, y, 12, 7, unit="percent", min_=0, max_=100))
    y += 7

    # ── drive health ─────────────────────────────────────────────────────
    p.append(row(40, "Drive health (SMART)", y)); y += 1
    p.append(stat(41, "SMART status per drive", [q(f'smartctl_device_smart_status{{{H}}}', "{{device}}")], 0, y, 8, 5,
                  mappings=OKFAIL, thresholds=BAD0, text_mode="value_and_name"))
    p.append(stat(42, "Power-on time per drive", [q(f'smartctl_device_power_on_seconds{{{H}}}', "{{device}}")], 8, y, 8, 5,
                  unit="s", decimals=1, text_mode="value_and_name"))
    p.append(stat(43, "NVMe / SSD wear used", [q(f'smartctl_device_percentage_used{{{H}}}', "{{device}}")], 16, y, 8, 5,
                  unit="percent", decimals=0, thresholds=RED, text_mode="value_and_name"))
    y += 5
    p.append(ts(44, "Drive temperature", [q(f'smartctl_device_temperature{{{H},temperature_type="current"}}', "{{device}}")],
                0, y, 12, 7, unit="celsius",
                thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 55}]))
    # Raw counters that precede a failure on magnetic drives. Any non-zero
    # value here is the reason to stop trusting that drive.
    bad = "Reallocated_Sector_Ct|Current_Pending_Sector|Offline_Uncorrectable|Reported_Uncorrect"
    p.append(ts(45, "Reallocated / pending / uncorrectable sectors (raw)", [
        q(f'smartctl_device_attribute{{{H},attribute_value_type="raw",attribute_name=~"{bad}"}}', "{{device}} {{attribute_name}}")],
        12, y, 12, 7, unit="short", min_=0))
    y += 7

    # ── stacks ───────────────────────────────────────────────────────────
    p.append(row(50, "Stacks on this host (amun-docker reconciler)", y)); y += 1
    p.append(stat(51, "Boot unit active", [q(f'resilience_boot_unit_active{{{H}}}', "{{stack}}")], 0, y, 8, 4,
                  mappings=UPDOWN, thresholds=BAD0, text_mode="value_and_name"))
    p.append(stat(52, "Last reconcile succeeded", [q(f'resilience_reconcile_success{{{H}}}', "{{stack}}")], 8, y, 8, 4,
                  mappings=OKFAIL, thresholds=BAD0, text_mode="value_and_name"))
    p.append(stat(53, "Since last reconcile", [q(f'time() - resilience_reconcile_last_run_seconds{{{H}}}', "{{stack}}")], 16, y, 8, 4,
                  unit="s", decimals=0, text_mode="value_and_name",
                  thresholds=[{"color": "green", "value": None}, {"color": "orange", "value": 600}, {"color": "red", "value": 1800}]))
    y += 4
    p.append(ts(54, "Repairs by the reconciler (per hour)", [
        q(f'increase(resilience_reconcile_repairs_total{{{H}}}[1h])', "{{stack}}")], 0, y, 24, 6, unit="short", min_=0))
    y += 6

    # ── logs ─────────────────────────────────────────────────────────────
    p.append(row(60, "Logs (kaiser Loki)", y)); y += 1
    p.append(logs(61, "Errors and warnings on vulcan", '{host="vulcan"} |~ "(?i)(error|fatal|panic|fail)"', 0, y, 24, 9)); y += 9
    return {
        "annotations": {"list": []}, "editable": True, "graphTooltip": 1, "links": [],
        "panels": p, "refresh": "30s", "schemaVersion": 39,
        "tags": ["vulcan", "homelab", "node-exporter"],
        "templating": {"list": []}, "time": {"from": "now-3h", "to": "now"},
        "timezone": "browser", "title": "vulcan.lan overview", "uid": "vulcan-overview", "version": 1,
    }


def write(path, obj):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2, sort_keys=False) + "\n")
    print("wrote", path, f"({len(obj['panels'])} panels)")


if __name__ == "__main__":
    dash = vulcan_overview()
    ids = [x["id"] for x in dash["panels"]]
    assert len(ids) == len(set(ids)), "duplicate panel ids"
    write(ROOT / "dist/vulcan-overview.json", dash)
    obs = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT.parent.parent / "cn-observability"
    target = obs / "config/grafana/provisioning/dashboards"
    if target.is_dir():
        write(target / "vulcan-overview.json", dash)
    else:
        print(f"note: {target} not found — copy grafana/dist/vulcan-overview.json there by hand")
