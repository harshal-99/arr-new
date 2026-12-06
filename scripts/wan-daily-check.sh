#!/usr/bin/env bash
# Daily headless Claude check of internet-only (WAN) outages since the
# 2026-11-30 Airtel dual-PPPoE fix; emails the verdict via the claude.ai Gmail
# connector. Run by systemd/arr-wan-check.{service,timer}.
set -euo pipefail

REPO=/home/harshal/arr-new
CLAUDE=/home/harshal/.local/bin/claude
ONT_PY=/home/harshal/.local/share/arr-be400/venv/bin/python
LOG_DIR="$REPO/diagnostics/wan-check"
mkdir -p "$LOG_DIR"

# WAN_CHECK_EMAIL (recipient) lives in the gitignored .env.
set -a; . "$REPO/.env"; set +a
: "${WAN_CHECK_EMAIL:?set WAN_CHECK_EMAIL in .env}"

read -r -d '' PROMPT <<EOF || true
Daily read-only check: did the 2026-11-30 Airtel network change stop the internet drops? Do NOT change any router, system or repo settings, and do not commit or push.

Context: this runs on the home server (repo $REPO). Until 2026-11-30 09:30 IST the TP-Link Archer BE400 router dialled its own PPPoE session through the Airtel ZTE ONT's Bridge connection while the ONT ran a second PPPoE session, and the host saw about 10 internet-only outages in the 10 days Nov 20-30 (roughly 1 per day, 2-37 min each). At 09:30 IST on 2026-11-30 the BE400 was switched to Dynamic IP behind the ONT's routed session (ONT LAN4 bound to WAN-TR069_INTERNET, BE400 WAN = 192.168.1.2, ONT DMZ -> BE400), and BE400 ECO Mode was turned off.

Network layout: Airtel ZTE ONT (192.168.1.1, holds the Airtel PPPoE session) -> BE400 router (192.168.0.1) -> a 2.5G switch on a BE400 LAN port, with this host (192.168.0.19) and, since 2026-12-06, the NAS (192.168.0.18) both on that switch.

Steps:
1. Run: python3 -I $REPO/scripts/classify-outages.py --since '2026-11-30 09:30'. It groups the ping logger's 5-second samples (diagnostics/ping/*.csv) into loss episodes and labels each by its most common sample category, with the full mix in brackets:
   - AIRTEL: internet lost while gateway, NAS and ONT all answer (upstream Airtel)
   - ONT: internet lost and the ONT unreachable too (BE400 WAN port/cable or ONT LAN side)
   - WAN: internet-only from before the ONT was monitored (2026-12-05), so ONT vs Airtel is unknown
   - ROUTER: the BE400 stopped answering entirely (hang/reboot, ~2 min)
   - LAN: NAS and/or gateway partly lost - the home LAN failing, NOT the ISP
   - NAS: only the NAS lost
   Only AIRTEL, ONT and WAN episodes count as internet drops for judging the router change; report ROUTER, LAN and NAS separately. Also run it with no --since (default: the last 24 h) for the last-day view, and check journalctl --list-boots | tail -3 for host reboots.
2. Run: journalctl --user -u arr-ping-logger --since '24 hours ago' --no-pager | grep -E 'NAS unreachable|LAN capture'. List any captures taken (files under /var/log/arr-flood-capture/) so the owner knows there is evidence to look at; do not analyse them.
3. Check that the BE400 is still behind the ONT: ping -c1 -t2 -W2 1.1.1.1 should report 'Time to live exceeded' from 192.168.1.1.

4. Run: $ONT_PY -I $REPO/scripts/ont.py status --quiet. It logs into the ONT (read-only) and prints the Airtel internet session state, when it last connected, and the fibre receive power (rx dBm). Then read $REPO/diagnostics/ont/status.csv and journalctl --user -u arr-ping-logger --since '24 hours ago' --no-pager | grep 'ONT after episode' (snapshots taken right after each internet-loss episode). A connected_since that changed within the last 24 h means the Airtel session reconnected; an internet drop with no reconnect means traffic was lost while the session stayed up. A nightly reconnect around 02:15 is normal for Airtel. GPON optics stop receiving at about -27 to -28 dBm; a healthy line reads -8 to -24 dBm.

Report, briefly: days since the change; internet drops (AIRTEL/ONT/WAN) since the change, each with start time (IST), duration and label; the internet-drop rate per day against the ~1/day baseline (note that the baseline counted some LAN episodes too, so it overstates the real pre-change internet rate); internet drops in the last 24 h; then ROUTER, LAN and NAS episodes in the last 24 h with times and durations, and any captures taken; whether hop 2 is still 192.168.1.1; the ONT fibre rx power (flag it if below -25 dBm or lower than the earliest row in status.csv by 1 dB or more) and Airtel session reconnects in the last 24 h, saying for each internet drop whether the session reconnected during it; and a one-line verdict covering both internet (fix holding / too early / drops continuing) and LAN (quiet / ROUTER or LAN episodes continuing).

5. Email the report with the Gmail send_message tool to $WAN_CHECK_EMAIL (the owner; send to nobody else). Subject: 'Home WAN check YYYY-MM-DD: <verdict>' (IST date). Body: the verdict on the first line, then the report as plain text. Send exactly one email per run, even if a step failed; in that case say which step failed and why.
EOF

cd "$REPO"
LOG="$LOG_DIR/$(date +%F).log"
: > "$LOG"

# The internet may itself be down at run time (as on 2026-12-01 and 12-03),
# which is exactly when the report matters. Retry only when Claude could not
# reach its API at all, so a run that may already have emailed never repeats.
for attempt in 1 2 3 4 5 6; do
  echo "== attempt $attempt $(date -Is)" >> "$LOG"
  if "$CLAUDE" -p "$PROMPT" \
      --model sonnet \
      --permission-mode auto \
      --allowedTools "Bash Read Glob Grep mcp__claude_ai_Gmail__send_message" \
      >> "$LOG" 2>&1; then
    exit 0
  fi
  tail -n 3 "$LOG" | grep -q "Can't reach the API server" || exit 1
  [ "$attempt" -lt 6 ] && sleep 15m
done
exit 1
