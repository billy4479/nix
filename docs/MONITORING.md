# Monitoring (`serverone` and `vps-proxy`)

`serverone` runs Prometheus, local exporters, Alertmanager (Telegram), and containerized Grafana (`https://grafana.polpetta.online`). Configuration, scrape jobs, and alert rules live in [`system/hosts/serverone/monitoring.nix`](../system/hosts/serverone/monitoring.nix) and [`services/services/grafana/`](../services/services/grafana/), tested by `checks.x86_64-linux.monitoring` and `checks.x86_64-linux.server-policy`.

## Non-obvious design notes

- **Probes:** every `polpetta.services` `web` endpoint gets an automatic blackbox HTTP probe (prefer an unauthenticated health endpoint via `web.probe.path`; set `probe.unauth = true` only when 401/404 is the only unauthenticated response). Endpoints with `probe.timeout` move to the 6m `blackbox-http-slow` job; `ContainerDown` uses `last_over_time(...[10m])` so slow-job samples do not go stale past Prometheus's 5m lookback.
- **Listeners:** all exporters and Alertmanager bind `127.0.0.1` (Alertmanager cluster listener disabled). Only Prometheus binds `0.0.0.0:9090` with firewall access restricted to the container bridge so Grafana can scrape it at `10.0.1.1:9090`.
- **Telegram formatting:** Alertmanager uses the custom HTML template in [`system/hosts/serverone/alertmanager-telegram.tmpl`](../system/hosts/serverone/alertmanager-telegram.tmpl) (rendered and validated in `checks.x86_64-linux.monitoring`) instead of Alertmanager's raw default label dump.
- **Independent VPS monitor:** [`system/hosts/vps-proxy/public-health-monitor.nix`](../system/hosts/vps-proxy/public-health-monitor.nix) runs every minute on `vps-proxy` so a `serverone` or home-ISP outage still reaches Telegram. It probes `https://headscale.polpetta.online/health` pinned to `87.106.25.93`, alerts after 3 consecutive failures, and sends one recovery message.
- **Storage maintenance notifications:** on `serverone`, `smartd` direct Telegram alerts are disabled (handled via `smartctl_exporter` -> Alertmanager). ZFS scrubs (`zfs-scrub-notify.nix`) and monthly long SMART tests (`smart-long-test.timer`) still ping Telegram directly on start/completion.
- **ZFS textfile metrics:** `prometheus-zpool-textfile.timer` runs every minute on `serverone` to export pool scrub/error/IO metrics (`zpool_*`), per-dataset logical write and ZIL counters (`zfs_dataset_*_total` from `/proc/spl/kstat/zfs/<pool>/objset-*`), and per-dataset live vs. snapshot space (`zfs_dataset_used_bytes`, `zfs_dataset_used_by_snapshots_bytes`).

## Operator commands

```sh
# Trigger / inspect the independent VPS public health check (on vps-proxy)
sudo systemctl start public-health-monitor
journalctl -u public-health-monitor

# Trigger storage maintenance notifications manually (on serverone)
sudo systemctl start zfs-scrub
sudo systemctl start smart-long-test
```
