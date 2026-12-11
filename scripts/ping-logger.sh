#!/bin/bash
# Continuous ping logger for the ARR Stack host
# network-watchdog.sh only samples every 5 minutes, which is too coarse to
# localise a partial-packet-loss outage (e.g. 2026-09-27, when only this host
# lost gateway/NAS/WAN traffic for ~19 min while its link never dropped).
# This samples every few seconds and records per-target loss/RTT to a daily
# CSV, plus the NIC's received PAUSE-frame counter (a congested switch sends
# these). When loss starts, it also asks the NAS - which is cabled to a BE400
# LAN port, while this host sits behind the 2.5G switch - whether it can reach
# the internet, to tell "router/uplink is bad" apart from "only this host's
# side is bad".
# It also pings the Airtel ONT (192.168.1.1, the BE400's upstream since
# 2026-11-30), so an internet-only drop shows whether the BE400 lost the ONT
# or the ONT lost Airtel. scripts/classify-outages.py labels the episodes.
# It also records the CPU package temperature and the cumulative package
# thermal-throttle count, and fsyncs the CSV after each sample: the host has
# frozen silently under sustained Tdarr load at 93-95 C (2026-09-26,
# 2026-11-27) with nothing in the journal, so the last rows before a freeze
# are the only temperature evidence.

set -uo pipefail

INTERVAL="${PING_LOGGER_INTERVAL:-5}"
COUNT="${PING_LOGGER_COUNT:-3}"
KEEP_DAYS="${PING_LOGGER_KEEP_DAYS:-14}"
STREAK="${PING_LOGGER_STREAK:-2}"
IFACE="${PING_LOGGER_IFACE:-enp3s0}"
NAS_HOST="${PING_LOGGER_NAS_HOST:-192.168.0.18}"
NAS_SSH="${PING_LOGGER_NAS_SSH:-nas}"
WAN_HOST="${PING_LOGGER_WAN_HOST:-1.1.1.1}"
ONT_HOST="${PING_LOGGER_ONT_HOST:-192.168.1.1}"
# Samples of continuous NAS loss (~6.5 s each) before the NAS-focused capture.
NAS_CAPTURE_AFTER="${PING_LOGGER_NAS_CAPTURE_AFTER:-10}"
TEMP_ALERT="${PING_LOGGER_TEMP_ALERT:-95}"
CAPTURE="${PING_LOGGER_CAPTURE:-1}"
CAPTURE_BIN=/usr/local/sbin/arr-flood-capture
# After an episode with internet loss, read the ONT's Airtel session uptime and
# optical power (scripts/ont.py), to tell a PPPoE/line drop from loss with the
# session still up. Needs the be400 venv and ONT_PASSWORD in .env.
ONT_SNAPSHOT="${PING_LOGGER_ONT_SNAPSHOT:-1}"
ONT_PY="${PING_LOGGER_ONT_PY:-$HOME/.local/share/arr-be400/venv/bin/python}"
ONT_SNAPSHOT_GAP="${PING_LOGGER_ONT_SNAPSHOT_GAP:-600}"
# Once the NAS has been unreachable this many samples (~3 min) while the
# BE400 still answers, download the BE400's system log (scripts/be400.py
# syslog). Its log lives in RAM and a router restart, the only thing that has
# cleared these NAS outages (2026-12-09, 2026-12-11), wipes it, so it must be
# saved mid-outage. At most one per BE400_SYSLOG_GAP s. Logs out any admin
# session open in a browser (the BE400 allows one). Needs BE400_PASSWORD.
BE400_SYSLOG="${PING_LOGGER_BE400_SYSLOG:-1}"
BE400_SYSLOG_AFTER="${PING_LOGGER_BE400_SYSLOG_AFTER:-28}"
BE400_SYSLOG_GAP="${PING_LOGGER_BE400_SYSLOG_GAP:-1200}"

# New columns go at the end so positional readers of older files keep working.
HEADER="time,gw_loss,gw_rtt,nas_loss,nas_rtt,wan_loss,wan_rtt,rx_pause_xoff,cpu_temp_c,pkg_throttle_count,ont_loss,ont_rtt"
THROTTLE_FILE=/sys/devices/system/cpu/cpu0/thermal_throttle/package_throttle_count
# thermal_zone numbering is not stable across kernels, so find it by type.
TEMP_FILE=""
for z in /sys/class/thermal/thermal_zone*; do
    if [ "$(cat "$z/type" 2>/dev/null)" = x86_pkg_temp ]; then TEMP_FILE="$z/temp"; break; fi
done

LOG_DIR="$(cd "$(dirname "$0")/.." && pwd)/diagnostics/ping"
mkdir -p "$LOG_DIR"

gateway() {
    ip route show default 2>/dev/null | awk '/default/ {print $3; exit}'
}

# Prints "<loss%>,<avg rtt ms>" (rtt empty when every packet was lost).
probe() {
    ping -n -q -c "$COUNT" -i 0.2 -W 1 "$1" 2>/dev/null | awk -F'[ /]' '
        /packet loss/ { for (i = 1; i <= NF; i++) if ($i ~ /%$/) { sub("%", "", $i); loss = $i } }
        /^rtt|^round-trip/ { rtt = $8 }
        END { printf "%s,%s", (loss == "" ? 100 : loss), rtt }'
}

pause_frames() {
    ethtool -S "$IFACE" 2>/dev/null | awk '/rx_flow_control_xoff/ {print $2; exit}'
}

# Whole degrees C, empty when the sensor is missing.
cpu_temp() {
    [ -n "$TEMP_FILE" ] && awk '{printf "%d", $1 / 1000}' "$TEMP_FILE" 2>/dev/null
}

# Runs in the background so a slow/unreachable NAS can't stall sampling.
check_nas_wan() {
    local out
    # The NAS login isn't root and QNAP's busybox ping needs root, so probe
    # with HTTPS connects instead.
    out="$(timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=5 "$NAS_SSH" \
        "ok=0; for i in 1 2 3; do curl -s -o /dev/null -m 3 https://$WAN_HOST && ok=\$((ok+1)); done; echo \"\$ok/3 HTTPS connects to $WAN_HOST succeeded\"" 2>&1)"
    echo "$(date '+%F %T'): NAS view of WAN during loss: ${out:-no answer from NAS}"
}

# Records a one-minute LAN capture via the root-owned helper (see
# scripts/arr-flood-capture and sudoers.d/arr-flood-capture), so the traffic
# present while the NAS drops off can be identified afterwards. Background,
# like check_nas_wan; the helper rate-limits itself.
# With "nas", records ARP/ICMP/NAS traffic once the NAS has stayed
# unreachable, to see whether its replies reach this host's port at all.
capture_lan() {
    [ "$CAPTURE" = 1 ] && [ -x "$CAPTURE_BIN" ] || return 0
    local out
    if [ "${1:-}" = nas ]; then
        out="$(sudo -n "$CAPTURE_BIN" nas 2>&1)"
    else
        out="$(sudo -n "$CAPTURE_BIN" 2>&1)"
    fi
    echo "$(date '+%F %T'): LAN capture${1:+ ($1)}: ${out:-no output}"
}

# Background, like capture_lan; at most one snapshot per ONT_SNAPSHOT_GAP s.
ont_last=0
ont_snapshot() {
    [ "$ONT_SNAPSHOT" = 1 ] && [ -x "$ONT_PY" ] || return 0
    local out
    out="$(timeout 120 "$ONT_PY" -I "$(dirname "$0")/ont.py" status --quiet 2>&1 | tail -1)"
    echo "$(date '+%F %T'): ONT after episode: ${out:-no output}"
}

# Background, like ont_snapshot.
be400_last=0
be400_syslog() {
    [ "$BE400_SYSLOG" = 1 ] && [ -x "$ONT_PY" ] || return 0
    local out
    out="$(timeout 180 "$ONT_PY" -I "$(dirname "$0")/be400.py" syslog 2>&1 | tail -1)"
    echo "$(date '+%F %T'): BE400 syslog during NAS outage: ${out:-no output}"
}

lossy=0
wan_hit=0
nas_lossy=0
hot=0
while true; do
    ts="$(date '+%F %T')"
    csv="$LOG_DIR/ping-$(date +%F).csv"
    if [ ! -f "$csv" ]; then
        echo "$HEADER" > "$csv"
    elif [ "$(head -1 "$csv")" != "$HEADER" ]; then
        # Started mid-day with an older column layout: keep those rows apart.
        mv "$csv" "${csv%.csv}-old-$(date +%H%M%S).csv"
        echo "$HEADER" > "$csv"
    fi

    gw="$(gateway)"
    # Run the probes concurrently so one interval stays ~1s regardless.
    exec 3< <(probe "${gw:-192.168.0.1}")
    exec 4< <(probe "$NAS_HOST")
    exec 5< <(probe "$WAN_HOST")
    exec 6< <(probe "$ONT_HOST")
    gw_res="$(cat <&3)"; nas_res="$(cat <&4)"; wan_res="$(cat <&5)"; ont_res="$(cat <&6)"
    exec 3<&- 4<&- 5<&- 6<&-
    temp="$(cpu_temp)"
    echo "$ts,$gw_res,$nas_res,$wan_res,$(pause_frames),$temp,$(cat "$THROTTLE_FILE" 2>/dev/null),$ont_res" >> "$csv"
    # fsync only this file. uutils `sync FILE` (Ubuntu 26.04's coreutils)
    # waits on every filesystem, so a hung NAS CIFS mount blocked the logger
    # for the whole outage (2026-12-06 16:26). The timeout is a backstop.
    timeout 5 python3 -I -c 'import os,sys; fd=os.open(sys.argv[1], os.O_WRONLY|os.O_APPEND); os.fsync(fd)' "$csv" 2>/dev/null

    if [ -n "$temp" ] && [ "$temp" -ge "$TEMP_ALERT" ]; then
        [ "$hot" -eq 0 ] && echo "$ts: CPU package at ${temp}C (alert threshold ${TEMP_ALERT}C)"
        hot=1
    elif [ "$hot" -eq 1 ] && [ -n "$temp" ] && [ "$temp" -lt $((TEMP_ALERT - 5)) ]; then
        echo "$ts: CPU package back down to ${temp}C"
        hot=0
    fi

    # The NAS-focused capture: the start-of-loss capture fires before a
    # LAN-wide episode has settled, so take a second one mid-episode.
    if [ "${nas_res%%,*}" = 100 ]; then
        nas_lossy=$((nas_lossy + 1))
        if [ "$nas_lossy" -eq "$NAS_CAPTURE_AFTER" ]; then
            echo "$ts: NAS unreachable for $nas_lossy samples (gateway=${gw_res%%,*}% wan=${wan_res%%,*}% ont=${ont_res%%,*}%)"
            capture_lan nas &
        fi
        if [ "$nas_lossy" -eq "$BE400_SYSLOG_AFTER" ] && [ "${gw_res%%,*}" != 100 ]; then
            now="$(date +%s)"
            if [ $((now - be400_last)) -ge "$BE400_SYSLOG_GAP" ]; then
                be400_last="$now"
                be400_syslog &
            fi
        fi
    else
        nas_lossy=0
    fi

    # Only a loss streak (not a single dropped ping) is reported to the
    # journal and triggers the NAS-side check; the CSV has every sample.
    # The ONT isn't part of the streak test: the internet probe covers it.
    if [[ "${gw_res%%,*}" != 0 || "${nas_res%%,*}" != 0 || "${wan_res%%,*}" != 0 ]]; then
        lossy=$((lossy + 1))
        [ "${wan_res%%,*}" != 0 ] && wan_hit=1
        if [ "$lossy" -eq "$STREAK" ]; then
            echo "$ts: Packet loss started (gateway=${gw_res%%,*}% nas=${nas_res%%,*}% wan=${wan_res%%,*}% ont=${ont_res%%,*}%)"
            check_nas_wan &
            capture_lan &
        fi
    else
        if [ "$lossy" -ge "$STREAK" ]; then
            echo "$ts: Packet loss cleared after $lossy lossy samples"
            now="$(date +%s)"
            if [ "$wan_hit" = 1 ] && [ $((now - ont_last)) -ge "$ONT_SNAPSHOT_GAP" ]; then
                ont_last="$now"
                ont_snapshot &
            fi
        fi
        lossy=0
        wan_hit=0
    fi

    find "$LOG_DIR" -name 'ping-*.csv' -mtime +"$KEEP_DAYS" -delete 2>/dev/null
    sleep "$INTERVAL"
done
