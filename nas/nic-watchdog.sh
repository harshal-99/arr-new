#!/bin/sh
# NIC receive-stall watchdog for the QNAP TS-433 NAS (192.168.0.18)
# The NAS's 2.5GbE port (eth0, Realtek RTL8125, r8125 driver) periodically
# stops receiving: the link stays up but the NIC drops nearly every inbound
# frame (`ethtool -S eth0` rx_mac_missed climbs into the millions), so the NAS
# goes dark for every client - and the ARR stack's CIFS mount goes stale -
# until the link is reset (cable replug, router reboot or NAS reboot).
# This pings the gateway and the ARR host; when neither answers for about a
# minute while the cable is still connected, it renegotiates the link (the
# same effect as a replug), falling back to a full interface bounce.
#
# Logging (to $LOG_DIR/nic-watchdog.log, rotated to .1 at $LOG_MAX_KB):
#   check    - every check where a target failed, the carrier was down, or
#              rx_mac_missed grew by >= $MISSED_ALERT since the last check;
#              shows each target's ping result and the NIC counter deltas
#   recovered - when a degraded run ends: its length and counter deltas
#   status   - every $STATUS_EVERY checks: counter deltas over that period
# so an outage records what the NAS itself saw, not only what clients saw.
#
# Stale SMB clients: when an SMB client vanishes mid-transfer (the Mac Tdarr
# node sleeping, 2026-12-06), the NAS keeps the connection open, floods the
# gone client with duplicate ACKs and stops accepting new connections or
# answering pings - for 18 to 65 minutes - so the ARR stack's CIFS mount
# hangs. Each check, every established SMB (445) connection whose LAN peer
# looks gone is counted: either its ARP entry is unresolved (flags 0x0: the
# NAS asked and got no answer) or it ignores 3 ARP probes sent now. The probe
# is needed because the cache entry can stay resolved while the client is
# gone (the Windows Tdarr node, 2026-12-07: the NAS flooded its MAC for 28
# minutes without ever re-ARPing, so the cache check alone never reaped it).
# After $SMB_STALE_CHECKS checks in a row the watchdog saves a
# diagnostics snapshot (smb-stale-*.txt) and kills that client's smbd, which
# closes the connection. A client that wakes up just reconnects.
# Every port-445 socket counts, in any state but LISTEN and with or
# without an owning smbd: on 2026-12-09 the stuck socket to 192.168.0.41
# dropped out of the ESTABLISHED-with-pid view 4 minutes before the outage,
# so the reaper forgot it while the NAS stayed dark for 2 hours. An ownerless
# socket can't be closed by killing smbd (and QTS has no `ss -K`), and its
# ~180 dup ACKs/s show something kept sending to it as the client (it stopped
# when the BE400 restarted). So the reap also drops that client's port-445
# traffic both ways with iptables, which ends the ACK loop and lets the
# kernel time the socket out. The drop is lifted when the client answers ARP
# again or after $SMB_BLOCK_MAX seconds.
# A client stays tracked once flagged, even if netstat stops listing its
# socket: on 2026-12-09 21:48 win-lap's (192.168.0.182) socket left the list
# 3 minutes into the count while the NAS kept dup-ACKing it until 21:53, and
# the reaper silently forgot it. A tracked client is dropped from tracking
# only when it answers ARP again or its block times out.
# Reaping is OFF by default since 2026-12-11: the "storm" is not the NAS's
# doing. Captures show each flow is one frame replayed byte-for-byte (same IP
# id for hours), alongside BE400-forwarded internet frames to the same gone
# client, so a device between the NAS and the client replays the last frames
# queued for that MAC. Killing smbd and dropping 445 on the NAS changed
# nothing on 2026-12-11 (reaped 07:20, outage 07:21-07:40, cleared by a BE400
# restart). The check still logs and saves an smb-stale-*.txt snapshot;
# NIC_WATCHDOG_SMB_REAP=1 turns the kill/drop back on.
# Runs as root from autorun.sh (see nas/autorun.sh); busybox sh compatible.

IFACE="${NIC_WATCHDOG_IFACE:-eth0}"
TARGETS="${NIC_WATCHDOG_TARGETS:-192.168.0.1 192.168.0.19}"
INTERVAL="${NIC_WATCHDOG_INTERVAL:-15}"
FAILS="${NIC_WATCHDOG_FAILS:-4}"
COOLDOWN="${NIC_WATCHDOG_COOLDOWN:-300}"
STATUS_EVERY="${NIC_WATCHDOG_STATUS_EVERY:-20}"
MISSED_ALERT="${NIC_WATCHDOG_MISSED_ALERT:-20000}"  # baseline ~1400/check (2026-11-14)
LOG_MAX_KB="${NIC_WATCHDOG_LOG_MAX_KB:-1024}"
LOG_DIR="${NIC_WATCHDOG_LOG_DIR:-/share/CACHEDEV1_DATA/.nic-watchdog}"
PIDFILE="${NIC_WATCHDOG_PIDFILE:-/var/run/nic-watchdog.pid}"
SMB_REAP="${NIC_WATCHDOG_SMB_REAP:-0}"                  # 1 = kill smbd + drop 445
SMB_STALE_CHECKS="${NIC_WATCHDOG_SMB_STALE_CHECKS:-12}" # 12 x 15 s = 3 min
SMB_BLOCK_MAX="${NIC_WATCHDOG_SMB_BLOCK_MAX:-1800}"     # longest a gone client stays dropped
SMB_STATE_DIR=/tmp/nic-watchdog-smb
SMB_DIAG_KEEP=20

if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    echo "nic-watchdog already running (pid $(cat "$PIDFILE"))"
    exit 0
fi
echo $$ > "$PIDFILE"

# The data volume may not be mounted yet this early in boot.
log() {
    if [ -d "$LOG_DIR" ] || mkdir -p "$LOG_DIR" 2>/dev/null; then
        logfile="$LOG_DIR/nic-watchdog.log"
    else
        logfile=/tmp/nic-watchdog.log
    fi
    echo "$(date '+%F %T') $*" >> "$logfile"
    size_kb=$(du -k "$logfile" 2>/dev/null | awk '{print $1}')
    if [ "${size_kb:-0}" -ge "$LOG_MAX_KB" ]; then
        mv -f "$logfile" "$logfile.1"
    fi
}

# Also surfaces in QTS Notification Center / QuLog as a warning.
event() {
    log "$*"
    /sbin/log_tool -t 1 -a "[NIC watchdog] $*" >/dev/null 2>&1
}

reachable() {
    for t in $TARGETS; do
        ping -c 1 -W 2 "$t" >/dev/null 2>&1 && return 0
    done
    return 1
}

# Pings every target (no short-circuit) so the log shows which ones answered.
# Sets: probe_result ("192.168.0.1=ok 192.168.0.19=FAIL"), probe_ok (0/1),
# probe_allok (0/1).
probe() {
    probe_result=""
    probe_ok=0
    probe_allok=1
    for t in $TARGETS; do
        if ping -c 1 -W 2 "$t" >/dev/null 2>&1; then
            probe_result="$probe_result $t=ok"
            probe_ok=1
        else
            probe_result="$probe_result $t=FAIL"
            probe_allok=0
        fi
    done
    probe_result="${probe_result# }"
}

# Counter names differ by driver: eth0 is Realtek r8125, eth1 (Adapter 2) is
# Rockchip stmmac (rk_gmac-dwmac). The stmmac equivalents are mapped onto the
# same four columns so logs from either port read the same way:
#   rx_mac_missed <- rx_missed_cntr + mmc_rx_fifo_overflow
#   rx_missed     <- rx_overflow_cntr
#   rx_pause_on   <- mmc_rx_pause_frames
#   tx_pause_on   <- mmc_tx_pause_frame
# Prints "rx_mac_missed rx_missed rx_pause_on tx_pause_on" (0 if absent).
counters() {
    ethtool -S "$IFACE" 2>/dev/null | awk '
        $1 == "rx_mac_missed:"        { m = $2 }
        $1 == "rx_missed:"            { r = $2 }
        $1 == "rx_pause_on:"          { rp = $2 }
        $1 == "tx_pause_on:"          { tp = $2 }
        $1 == "rx_missed_cntr:"       { m += $2 }
        $1 == "mmc_rx_fifo_overflow:" { m += $2 }
        $1 == "rx_overflow_cntr:"     { r += $2 }
        $1 == "mmc_rx_pause_frames:"  { rp += $2 }
        $1 == "mmc_tx_pause_frame:"   { tp += $2 }
        END { print m + 0, r + 0, rp + 0, tp + 0 }'
}

missed() {
    counters | awk '{print $1}'
}

# "rx_mac_missed=+N rx_missed=+N rx_pause_on=+N tx_pause_on=+N" between two
# counters() snapshots passed as 8 args. A reset counter (driver reload)
# shows as a negative delta.
deltas() {
    echo "rx_mac_missed=+$(($5 - $1)) rx_missed=+$(($6 - $2)) rx_pause_on=+$(($7 - $3)) tx_pause_on=+$(($8 - $4))"
}

# "<peer ip> <pid or -> <state>" for each SMB socket (local port 445, any
# state but LISTEN, owned by smbd or not) from a client on
# $IFACE's subnet (IPv4-mapped IPv6 addresses are folded to IPv4).
smb_clients() {
    # -W: busybox otherwise truncates long (IPv4-mapped IPv6) addresses.
    netstat -tnpW 2>/dev/null | awk -v net="$1" '
        $1 ~ /^tcp/ && $4 ~ /:445$/ && $6 != "LISTEN" {
            peer = $5; sub(/^::ffff:/, "", peer); sub(/:[0-9]+$/, "", peer)
            pid = $7; sub(/\/.*/, "", pid)
            if (pid !~ /^[0-9]+$/) pid = "-"
            if (index(peer, net) == 1) print peer, pid, $6
        }'
}

# Drop (or stop dropping) port-445 traffic to and from client $2.
smb_block() {
    iptables -C INPUT -s "$2" -p tcp --dport 445 -j DROP 2>/dev/null
    present=$?
    if [ "$1" = on ]; then
        [ "$present" -eq 0 ] && return 0
        iptables -I INPUT -s "$2" -p tcp --dport 445 -j DROP &&
            iptables -I OUTPUT -d "$2" -p tcp --sport 445 -j DROP
    else
        while iptables -D INPUT -s "$2" -p tcp --dport 445 -j DROP 2>/dev/null; do :; done
        while iptables -D OUTPUT -d "$2" -p tcp --sport 445 -j DROP 2>/dev/null; do :; done
    fi
}

# Lift the drop on client $1 (no-op if it isn't dropped), saying why.
smb_unblock() {
    b="$SMB_STATE_DIR/$1.blocked"
    [ -e "$b" ] || return 0
    smb_block off "$1"
    if [ "$SMB_REAP" = 1 ]; then
        event "SMB client $1: stopped dropping its port-445 traffic ($2, after $(( $(date +%s) - $(cat "$b") ))s)"
    else
        log "smb client $1: no longer tracked ($2, $(( $(date +%s) - $(cat "$b") ))s after the report)"
    fi
    rm -f "$b"
}

# Succeeds when client $1 looks gone: the kernel has an ARP entry for it
# that never resolved (flags 0x0), or it answers none of 3 ARP probes.
client_gone() {
    awk -v ip="$1" '$1 == ip && $3 == "0x0" { found = 1 } END { exit !found }' /proc/net/arp && return 0
    ! arping -q -c 3 -w 3 -I "$IFACE" "$1" >/dev/null 2>&1
}

smb_diag() {
    f="$LOG_DIR/smb-stale-$(date +%Y%m%d-%H%M%S).txt"
    {
        echo "== $(date '+%F %T') stale SMB client $1"
        echo "-- uptime/loadavg"; uptime; cat /proc/loadavg
        echo "-- netstat -tnp"; netstat -tnp 2>&1
        echo "-- /proc/net/arp"; cat /proc/net/arp
        echo "-- /proc/net/snmp"; cat /proc/net/snmp
        echo "-- /proc/net/netstat"; cat /proc/net/netstat
        echo "-- conntrack"; cat /proc/sys/net/netfilter/nf_conntrack_count 2>&1
        echo "-- iptables -L -n -v"; iptables -L -n -v 2>&1 | head -120
        echo "-- top"; top -b -n 1 2>&1 | head -30
        echo "-- softirqs"; cat /proc/softirqs
        echo "-- ethtool -S $IFACE"; ethtool -S "$IFACE" 2>&1
        echo "-- dmesg tail"; dmesg 2>&1 | tail -40
    } > "$f" 2>&1
    # shellcheck disable=SC2012 # names are our own timestamps
    ls -t "$LOG_DIR"/smb-stale-*.txt 2>/dev/null | tail -n +$((SMB_DIAG_KEEP + 1)) | xargs rm -f 2>/dev/null
    echo "$f"
}

# One pass over the SMB connections; called every check.
smb_check() {
    [ -d "$SMB_STATE_DIR" ] || mkdir -p "$SMB_STATE_DIR"
    addr=$(ip -4 addr show "$IFACE" 2>/dev/null | awk '$1 == "inet" { split($2, a, "."); print a[1] "." a[2] "." a[3] "."; exit }')
    [ -n "$addr" ] || return 0
    clients=$(smb_clients "$addr")
    now=$(date +%s)
    # Clients with a socket now, plus every client already being tracked.
    tracked=$(ls "$SMB_STATE_DIR" 2>/dev/null | sed 's/[.]blocked$//')
    for ip in $( { echo "$clients" | awk 'NF { print $1 }'; echo "$tracked"; } | awk 'NF' | sort -u); do
        state="$SMB_STATE_DIR/$ip"
        socks=$(echo "$clients" | awk -v ip="$ip" '$1 == ip { printf "%s%s/%s", sep, $3, $2; sep = " " }')
        [ -n "$socks" ] || socks="none listed"
        if ! client_gone "$ip"; then
            [ -e "$state" ] && log "smb client $ip answering ARP again after $(cat "$state") checks; not reaping"
            rm -f "$state"
            smb_unblock "$ip" "it answers ARP again"
            continue
        fi
        if [ -e "$state.blocked" ]; then
            if [ $((now - $(cat "$state.blocked"))) -ge "$SMB_BLOCK_MAX" ]; then
                smb_unblock "$ip" "block time limit, sockets still open: $socks"
                rm -f "$state"
            fi
            continue
        fi
        n=$(( $(cat "$state" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$state"
        [ "$n" -eq 1 ] && log "smb client $ip not answering ARP with SMB sockets open ($socks); reaping after $SMB_STALE_CHECKS checks"
        [ "$n" -lt "$SMB_STALE_CHECKS" ] && continue
        pids=$(echo "$clients" | awk -v ip="$ip" '$1 == ip && $2 != "-" { print $2 }' | sort -u | tr '\n' ' ')
        diag=$(smb_diag "$ip")
        if [ "$SMB_REAP" != 1 ]; then
            event "SMB client $ip gone for ~$((n * INTERVAL))s with SMB sockets $socks; reaping disabled (diagnostics: $diag)"
            # Report once; the .blocked marker holds it quiet (no iptables
            # rule is added) until it answers ARP or SMB_BLOCK_MAX passes.
            echo "$now" > "$state.blocked"
            rm -f "$state"
            continue
        fi
        event "SMB client $ip gone for ~$((n * INTERVAL))s with SMB sockets $socks; killing smbd (${pids:-none}) and dropping its port-445 traffic (diagnostics: $diag)"
        if smb_block on "$ip"; then
            echo "$now" > "$state.blocked"
        else
            event "SMB client $ip: iptables drop failed"
        fi
        if [ -n "$pids" ]; then
            # shellcheck disable=SC2086 # pids is a space-separated list
            kill $pids 2>/dev/null
            sleep 5
            for p in $pids; do
                kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null
            done
        fi
        rm -f "$state"
    done
}

log "started (iface=$IFACE targets=$TARGETS interval=${INTERVAL}s fails=$FAILS cooldown=${COOLDOWN}s status_every=$STATUS_EVERY missed_alert=$MISSED_ALERT smb_reap=$SMB_REAP smb_stale_checks=$SMB_STALE_CHECKS rx_mac_missed=$(missed))"

fails=0
last_reset=0
checks=0
bad_run=0          # consecutive degraded checks (any target failed / no carrier)
prev=$(counters)   # snapshot at the previous check
status_base=$prev  # snapshot at the last status line
run_base=$prev     # snapshot when the current degraded run started
run_start=""
while true; do
    carrier="$(cat /sys/class/net/"$IFACE"/carrier 2>/dev/null)"
    probe
    now_c=$(counters)
    # shellcheck disable=SC2086 # word-splitting the snapshots is intended
    step=$(deltas $prev $now_c)
    step_missed=$(echo "$step" | sed 's/^rx_mac_missed=+\(-*[0-9]*\).*/\1/')

    degraded=0
    if [ "$carrier" != "1" ] || [ "$probe_allok" -ne 1 ]; then
        degraded=1
    fi

    if [ "$degraded" -eq 1 ]; then
        if [ "$bad_run" -eq 0 ]; then
            run_start=$(date '+%T')
            run_base=$prev
        fi
        bad_run=$((bad_run + 1))
    fi

    # A real unplug or router reboot drops carrier; only act when the link
    # claims to be up but nothing gets through.
    if [ "$carrier" = "1" ] && [ "$probe_ok" -eq 0 ]; then
        fails=$((fails + 1))
    else
        fails=0
    fi

    if [ "$degraded" -eq 0 ] && [ "$bad_run" -gt 0 ]; then
        # shellcheck disable=SC2086
        log "recovered after $bad_run degraded checks (~$((bad_run * INTERVAL))s, since $run_start) $(deltas $run_base $prev)"
        bad_run=0
    fi
    if [ "$degraded" -eq 1 ] || [ "${step_missed:-0}" -ge "$MISSED_ALERT" ]; then
        log "check carrier=${carrier:-?} $probe_result fails=$fails/$FAILS $step"
    fi

    if [ "$fails" -ge "$FAILS" ]; then
        now=$(date +%s)
        if [ $((now - last_reset)) -ge "$COOLDOWN" ]; then
            last_reset=$now
            event "No reply from $TARGETS for ~$((FAILS * INTERVAL))s with $IFACE link up (rx_mac_missed=$(missed)); renegotiating link"
            defroute="$(ip route show default | head -1)"
            ethtool -r "$IFACE"
            sleep 20
            if reachable; then
                event "$IFACE recovered after link renegotiation (rx_mac_missed=$(missed))"
            else
                log "still unreachable after renegotiation; bouncing $IFACE"
                ip link set "$IFACE" down
                sleep 5
                ip link set "$IFACE" up
                sleep 15
                # Taking the interface down deletes its routes.
                if [ -n "$defroute" ] && ! ip route show default | grep -q .; then
                    ip route add $defroute
                fi
                if reachable; then
                    event "$IFACE recovered after interface bounce (rx_mac_missed=$(missed))"
                else
                    event "$IFACE still unreachable after interface bounce; will retry in ${COOLDOWN}s"
                fi
            fi
        else
            log "would reset $IFACE but in cooldown ($((COOLDOWN - (now - last_reset)))s left)"
        fi
        fails=0
    fi

    smb_check

    checks=$((checks + 1))
    if [ "$checks" -ge "$STATUS_EVERY" ]; then
        # shellcheck disable=SC2086
        log "status last ~$((checks * INTERVAL))s: $(deltas $status_base $now_c) total_rx_mac_missed=${now_c%% *}"
        status_base=$now_c
        checks=0
    fi

    prev=$now_c
    sleep "$INTERVAL"
done
