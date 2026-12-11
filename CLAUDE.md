# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Repository conventions (style, validation, commits, Docker context) are in @AGENTS.md.

## What This Repo Is

A Docker Compose-based home media server stack ("ARR stack") running on Linux. It orchestrates automated media acquisition (Radarr, Sonarr; Lidarr is defined but commented out), downloading (qBittorrent), indexing (Prowlarr), subtitles (Bazarr), media serving (Jellyfin), and remote access (Tailscale).

## Key Files

- `docker-compose.yml` — the entire stack definition; this is the primary file to edit
- `.env` — secrets (gitignored); `.env.sample` lists every variable — `TS_AUTHKEY` (Tailscale) and the `STREAMYSTATS_*` secrets are required, the rest are optional or used by specific scripts
- `.env.sample` — template showing required env vars
- `scripts/start-arr-stack.sh` — boot script that waits for Docker daemon then runs `docker compose up -d`
- `scripts/backup-and-update.sh` — script to back up configuration, pull updates, and restart services
- `scripts/restore-backup.sh` — script to restore stack configurations from backups
- `systemd/arr-stack.service` — tracked copy of the systemd user service for auto-start on boot; deploy by copying/symlinking to `~/.config/systemd/user/arr-stack.service` then `systemctl --user daemon-reload`
- `scripts/mount-watchdog.sh` + `sudoers.d/arr-mount-watchdog` — run every 5 min by the user units `arr-mount-watchdog.{service,timer}` (live only in `~/.config/systemd/user/`, not tracked); checks the host NAS mount and the containers' `/data`, restarts the stack when it stays stale, and when the host CIFS mount itself is wedged (dead SMB session reused by every new mount, automount EBUSY) kills the containers holding it and runs `sudo -n umount -l /mnt/hdd/data` before restarting. That unmount needs the sudoers rule: `sudo install -m 440 -o root -g root sudoers.d/arr-mount-watchdog /etc/sudoers.d/arr-mount-watchdog && sudo visudo -c`. Pre-restart snapshots go to `diagnostics/stale-mount-*.log`
- `scripts/ping-logger.sh` + `systemd/arr-ping-logger.service` — always-on logger that pings gateway/NAS/1.1.1.1 every 5s into `diagnostics/ping/ping-YYYY-MM-DD.csv` (14-day retention; also pings the Airtel ONT 192.168.1.1, in the last two columns since 2026-12-05) along with the CPU package temperature and cumulative thermal-throttle count (fsynced every sample, since the host has frozen silently at 93-95 °C under Tdarr load; a `CPU package at ...C` journal line is logged at ≥95 °C), and on a loss streak logs to the journal and asks the NAS (via `ssh nas`) whether it can reach the WAN too — to localise partial-packet-loss outages; deploy by symlinking into `~/.config/systemd/user/` then `systemctl --user enable --now arr-ping-logger.service`
- `scripts/be400.py` — Playwright (system Google Chrome) login to the TP-Link Archer BE400 router UI, whose login is encrypted in-browser so curl can't do it; `login` / `explore` screenshot, `syslog` downloads Advanced → System → System Log (a .tar.gz, extracted to `diagnostics/be400/syslog-*.log`). Always logs out, since the BE400 allows one admin session. Needs `BE400_PASSWORD` in `.env` and a venv: `python3 -m venv ~/.local/share/arr-be400/venv && ~/.local/share/arr-be400/venv/bin/pip install playwright`; run with that venv's python
- `scripts/ont.py` — Playwright login to the Airtel ZTE F670L ONT (192.168.1.1, holds the Airtel PPPoE session `WAN-TR069_INTERNET`); `status` records the session's connected-since time and the fibre rx power to `diagnostics/ont/status.csv` (a drop with no reconnect means loss while the session stayed up; rx was −26.2 dBm on 2026-12-06, near the −27/−28 dBm GPON limit), `log` downloads the ONT log (Save Log turned on 2026-12-06), `enable-log` turns it on. Needs `ONT_USER`/`ONT_PASSWORD` in `.env` and the BE400 venv. The ping logger runs `status` after each episode with internet loss (journal line `ONT after episode`, at most every 10 min), and the daily WAN check reports it. When the NAS stays unreachable ~3 min while the BE400 answers, it also downloads the BE400 syslog (`be400.py syslog`, journal line `BE400 syslog during NAS outage`, at most every 20 min), because the BE400 keeps its log in RAM and a restart wipes it; this logs out any open BE400 admin session
- `scripts/wan-daily-check.sh` + `systemd/arr-wan-check.{service,timer}` — daily 08:47 IST headless Claude run that counts internet drops (via `scripts/classify-outages.py`) and reports router/LAN episodes separately since the 2026-11-30 Airtel router change and emails the verdict to `WAN_CHECK_EMAIL` (from `.env`) via the Gmail connector; retries every 15 min (up to 6 tries) when the API is unreachable, logs to `diagnostics/wan-check/YYYY-MM-DD.log`; deploy by symlinking both units into `~/.config/systemd/user/` then `systemctl --user enable --now arr-wan-check.timer`
- `scripts/arr-flood-capture` + `sudoers.d/arr-flood-capture` — one-minute promiscuous header capture (`tcpdump -e -s 128`) of `enp3s0` plus before/after NIC counters and neighbour table, started by the ping logger (`sudo -n`) whenever a loss streak begins, to identify the traffic present when the NAS drops off; rate-limited to one per 20 min, keeps the newest 40; with the argument `nas` (also allowed by the sudoers rule) it records only ARP/ICMP/NAS traffic plus `arping` probes, triggered once the NAS has been unreachable for 10 samples (needs `iputils-arping`), written as `nas-*.pcap`; output in `/var/log/arr-flood-capture/` (group-readable by `harshal`). Runs as root from a root-owned copy with no arguments: `sudo install -m 755 -o root -g root scripts/arr-flood-capture /usr/local/sbin/arr-flood-capture && sudo install -m 440 -o root -g root sudoers.d/arr-flood-capture /etc/sudoers.d/arr-flood-capture && sudo visudo -c`. Re-run the first install after editing the script. Frames the switch sends only to the NAS port are invisible from here
- `nas/nic-watchdog.sh` + `nas/autorun.sh` — tracked copies of a watchdog that runs **on the QNAP NAS** (192.168.0.18), not this host: the NAS's 2.5GbE Realtek port (eth0, r8125) periodically stops receiving while the link stays up (`ethtool -S eth0` `rx_mac_missed` climbs into the millions), taking the NAS — and the stack's CIFS mount — offline until the link is reset; the watchdog pings the gateway and this host and renegotiates/bounces eth0 when both stop answering. It also reaps stale SMB clients: an SMB (445) connection whose LAN peer stops answering ARP for 3 min (a client that slept or changed address mid-transfer, which left the NAS refusing new connections and pings for up to an hour on 2026-12-06) gets a diagnostics snapshot (`smb-stale-*.txt` in the log dir) and a QTS event. Since 2026-12-11 it only logs: the floods turned out to be byte-identical frames replayed by a device in the path (they include BE400-forwarded internet traffic, and the IP id stays fixed for hours), so killing smbd or dropping port 445 on the NAS can't stop them. Only a BE400 restart has cleared them. `NIC_WATCHDOG_SMB_REAP=1` turns the kill/drop back on. `nas/autorun.sh` sets which port it watches (`IFACE`); `nas/PORT2-MIGRATION.md` is the runbook for moving 192.168.0.18 from Adapter 1/eth0 to Adapter 2/eth1 (1GbE, stmmac — the watchdog maps its counters onto the same columns). Deployed to the NAS flash config partition (`sudo /etc/init.d/init_disk.sh mount_flash_config` → copy both into `/tmp/nasconfig_tmp/` → `umount_flash_config`) and started at boot by QTS autorun (Control Panel → Hardware → "Run user defined processes during startup"); logs to `/share/CACHEDEV1_DATA/.nic-watchdog/nic-watchdog.log` and the QTS event log
- `vps/home-watch.{sh,service,timer}` — tracked copies of an outside-in watcher that runs **on the Oracle VPS** (`ssh 161.118.187.50`), not this host, so it still alerts when this host freezes, loses power or loses internet. Every minute it `tailscale ping`s `harshal-mini-pc` and checks Jellyfin `/health` both via the tailnet sidecar and via the public name. After 3 consecutive failures it posts DOWN to Discord, and posts RECOVERED with the downtime when the check passes again. Jellyfin alerts are suppressed while the host itself is down. The webhook (the Diun one) lives in `/etc/home-watch.env` on the VPS, mode 600. Deploy: copy the script to `/usr/local/bin/`, the units to `/etc/systemd/system/`, then `sudo systemctl daemon-reload && sudo systemctl enable --now home-watch.timer`. `sudo home-watch.sh test` sends a test message; state is in `/var/lib/home-watch/`
- `nut/` + `scripts/configure-ups.sh` — tracked copy of the NUT config for the APC UPS (USB to this host, device `apc1500`); this host runs `upsd` on port 3493 and shuts itself down on low battery, and the NAS logs in as the `nasmonitor` client (configured in QTS, not here). Passwords are `${NUT_*_PASSWORD}` placeholders filled from `.env` at install time. Deploy with `sudo scripts/configure-ups.sh`, which also works around a restart deadlock between `nut-driver-enumerator` and `nut-server`. Re-run it after Ubuntu release upgrades, because they replace `/etc/nut/*` with stock files and leave NUT failing
- `samba/tdarr-transcode.conf` + `scripts/check-samba.sh` — tracked copy of the `[tdarr-transcode]` Samba share that remote Tdarr nodes mount as their transcode cache; its `path` must equal `TDARR_TRANSCODE_ROOT` (the server's `/temp`). Ubuntu release upgrades replace `/etc/samba/smb.conf` with the stock file and drop the share, so nodes fail to start — run `scripts/check-samba.sh` (no sudo) after upgrades; it diffs the live share against the tracked file and prints the re-append command if it is missing. Nodes authenticate as `harshal` (`sudo smbpasswd -a harshal` if the Samba password was lost)
- `systemd/mnt-hdd-data.mount.d/override.conf` — drop-in that disables the start limit on the NAS CIFS mount (`/mnt/hdd/data`), so it keeps retrying when this host boots before the router/NAS after a power cut instead of hitting `mount-start-limit-hit` and leaving every `/data` container exited; deploy with `sudo install -D -m 644 systemd/mnt-hdd-data.mount.d/override.conf /etc/systemd/system/mnt-hdd-data.mount.d/override.conf` then `sudo systemctl daemon-reload`
- `sysctl.d/61-panic-reboot.conf` — tracked copy of `kernel.panic_on_oops=1` + `kernel.panic=10`, so a kernel oops (e.g. the CIFS client crashing when the NAS NIC stalls mid-write) reboots the host after 10s instead of leaving it hung and unreachable; deploy by copying to `/etc/sysctl.d/61-panic-reboot.conf` then `sudo sysctl --system`
- `sysctl.d/60-arp-flux-fix.conf` — tracked copy of the ARP-flux fix for the dual-homed (wired + Wi-Fi, same-subnet) host; deploy by copying to `/etc/sysctl.d/60-arp-flux-fix.conf` then `sudo sysctl --system`

## Common Commands

```bash
# Start all services
docker compose up -d

# Stop all services
docker compose down

# Restart a single service
docker compose up -d --force-recreate <service-name>

# View logs for a service
docker compose logs -f <service-name>

# Check running containers
docker ps

# Auto-start service control
systemctl --user start arr-stack.service
systemctl --user stop arr-stack.service
systemctl --user status arr-stack.service
journalctl --user -u arr-stack.service -f
```

## Outage Diagnosis

When internet, NAS or service downtime is reported, gather evidence before naming a cause: `diagnostics/ping/` CSVs, the NAS watchdog log, `ethtool -S` on both ends, sysstat, `sensors`, and `journalctl -b -1` for the previous boot. Then lay out 2–3 competing hypotheses with the evidence for and against each, and keep them all open until the evidence rules the others out.

- Topology: Airtel ONT (192.168.1.1) → BE400 router (192.168.0.1) → a 2.5G switch on a BE400 LAN port, with this host and the NAS (eth1) both on that switch since 2026-12-06. So host↔NAS traffic no longer crosses the BE400. Before that the NAS was on its own BE400 LAN port. If other devices stayed online, the ISP and router are unlikely to be the cause.
- Run `scripts/classify-outages.py --since '<date>'` before calling anything an internet outage: it labels each loss episode by all its samples (AIRTEL / ONT / ROUTER / LAN / NAS), and judging by an episode's first sample has mislabelled hours-long LAN failures as ISP drops.
- If there's an abrupt gap in the logs, ask whether the user force-shut a frozen host before concluding the power was lost.
- If the breakage started after an Ubuntu release upgrade, start with `scripts/check-samba.sh` and `sudo scripts/configure-ups.sh`, because upgrades replace `/etc/samba/smb.conf` and `/etc/nut/*` with stock files.

## Service APIs

- Jellyfin authenticates with `Authorization: MediaBrowser Token="$JELLYFIN_API_KEY"`. The legacy `X-Emby-Token` header returns 401.

## Architecture

### Network & Identity
Containers share a single Docker bridge network (`arr_network`), except `caddy`, `beszel-agent` and `vps-proxy-tunnel`, which use `network_mode: host`, and the Tailscale sidecars, which join their app's network namespace. Inter-container communication uses service names as hostnames (e.g., `http://qbittorrent:8080`, `http://prowlarr:9696`). Caddy (`caddy` service, config in `caddy/Caddyfile`) is the reverse proxy.

`arr_network` has `enable_ipv6: true` (subnet `fd00:dead:beef::/64`) so containers can fall back to IPv6 egress if IPv4 internet access is down — this is what lets the Tailscale sidecar reach `controlplane.tailscale.com` during an IPv4 outage. `x-common-keys` sets both IPv4 and IPv6 DNS resolvers (`1.1.1.1`/`1.0.0.1` and `2606:4700:4700::1111`/`::1001`) for the same reason. This requires host-level setup that lives outside this repo (see below).

### Shared Storage Pattern
All *arr apps and qBittorrent mount the same `/data` host path, enabling hardlinks instead of file copies:
- `/data/torrents/{movies,tv,music}` — download destination
- `/data/media/{movies,tv,music}` — media library

The `hotio/*` images all run as `PUID=1000 / PGID=1000` (defined in `x-common-keys`). Host paths under `/docker/appdata/<service>` store per-service config.

### Tailscale Sidecars
`tailscale-jellyfin`, `tailscale-radarr`, `tailscale-sonarr` and `tailscale-uptime-kuma` each use `network_mode: "service:<app>"` — sharing that app's network namespace so Tailscale exposes it on the tailnet. They do **not** inherit `x-common-keys` (run as root). Each keeps its state in a named Docker volume (`tailscale-<app>-state`) to avoid host permission issues.

### Service Dependency Chain
Prowlarr manages indexers → syncs to Radarr/Sonarr → they push downloads to qBittorrent → completed downloads are hardlinked into `/data/media` → Jellyfin serves from `/data/media` (read-only mount). Cleanuparr watches qBittorrent and the Radarr/Sonarr queues, removing stalled, failed, or malicious downloads (config is done via its web UI, not env vars, so it needs no `/data` mount — only API connections to qBittorrent and the *arr apps). Streamystats pulls watch statistics from Jellyfin's API (server URL + API key entered through its own setup wizard on first login, not an env var) and needs its own Postgres instance, which the `streamystats-aio` image bundles in-container — its data lives in the named volume `streamystats-data` rather than a `/docker/appdata` bind mount, since that Postgres process runs as root (same reasoning as the Tailscale state volumes).

## Service Ports

| Service       | Port |
|---------------|------|
| Jellyfin      | 8096 |
| Radarr        | 7878 |
| Sonarr        | 8989 |
| Bazarr        | 6767 |
| Prowlarr      | 9696 |
| qBittorrent   | 8080 |
| Profilarr     | 6868 |
| FlareSolverr  | 8191 |
| Cleanuparr    | 11011 |
| Streamystats  | 3009 |
| Jackett       | 9117 |
| Seerr         | 5055 |
| Tdarr         | 8265 |
| AdGuard Home  | 3000 (setup), 8085 (UI), 53 on 192.168.0.19 |
| Beszel        | 8090 |
| Uptime Kuma   | 3001 |
| Homepage      | 3005 |
| Caddy         | 80 (host network; `*.localhost` / `*.lan` names) |

## Important Constraints

- **Bind mounts for app config** use `/docker/appdata/<service>` — these must be owned by UID/GID 1000 on the host
- **Tailscale state** must use a named Docker volume (not a bind mount) to avoid root ownership conflicts
- The user must be in the `docker` group (`sudo usermod -aG docker $USER`) to run without sudo
- `profilarr/` directory and `.env` are gitignored
- **IPv6 support for `arr_network`** requires host-level Docker daemon config, not tracked in this repo. On a fresh host, set this up before `docker compose up`:
  ```bash
  # /etc/docker/daemon.json
  { "ip6tables": true }

  # /etc/sysctl.d/99-docker-ipv6-forward.conf
  net.ipv6.conf.all.forwarding=1
  ```
  Then `sudo sysctl --system && sudo systemctl restart docker`. Without this, `enable_ipv6: true` in `docker-compose.yml` will still bring the network up, but containers won't get NAT66 egress over IPv6.
