#!/usr/bin/env bash
# Runs on the Oracle VPS (not the home host), once a minute from home-watch.timer.
# Watches the home host from outside, so it still alerts when the host is frozen,
# powered off or offline -- the cases every monitor on the host itself misses.
#
# Checks:
#   host     - tailscale ping to harshal-mini-pc (fails: host frozen/off, home internet
#              down, or the host's tailscale key expired)
#   jellyfin - Jellyfin /health through its tailnet sidecar
#   public   - Jellyfin /health through the public name (VPS Caddy -> tailnet)
# A check alerts after FAIL_THRESHOLD consecutive failures and again on recovery.
# While "host" is down, the other two are not alerted separately (they depend on it).
# If the VPS's own tailscaled is not Running, nothing is checked; that is alerted instead.
#
# Config: /etc/home-watch.env (DISCORD_WEBHOOK_URL=...). `home-watch.sh test` sends a test message.
set -uo pipefail

[[ -r /etc/home-watch.env ]] && . /etc/home-watch.env
: "${DISCORD_WEBHOOK_URL:?DISCORD_WEBHOOK_URL not set in /etc/home-watch.env}"
HOST_NODE="${HOST_NODE:-harshal-mini-pc}"
JELLYFIN_TAILNET_URL="${JELLYFIN_TAILNET_URL:-http://jellyfin-media-server:8096/health}"
JELLYFIN_PUBLIC_URL="${JELLYFIN_PUBLIC_URL:-https://jellyfin-hp.dns.navy/health}"
FAIL_THRESHOLD="${FAIL_THRESHOLD:-3}"
STATE_DIR="${STATE_DIR:-/var/lib/home-watch}"

mkdir -p "$STATE_DIR"

notify() {
  local msg="[home-watch] $1"
  echo "$msg"
  jq -n --arg c "$msg" '{content: $c}' |
    curl -s -m 15 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
      --data-binary @- "$DISCORD_WEBHOOK_URL" | grep -q '^2' || echo "Discord post failed" >&2
}

fmt_duration() {
  local s=$1
  if ((s >= 3600)); then printf '%dh%02dm' $((s / 3600)) $((s % 3600 / 60))
  else printf '%dm%02ds' $((s / 60)) $((s % 60)); fi
}

# record <name> <ok:0|1> <description> [suppress_alert:0|1]
# State file holds: "<consecutive_failures> <first_failure_epoch> <alerted:0|1>"
record() {
  local name=$1 ok=$2 desc=$3 suppress=${4:-0} f="$STATE_DIR/$1" now fails=0 since=0 alerted=0
  now=$(date +%s)
  [[ -f $f ]] && read -r fails since alerted <"$f"
  if ((ok)); then
    if ((alerted)); then
      notify "RECOVERED: $desc is back (down $(fmt_duration $((now - since))), since $(date -d @"$since" '+%F %H:%M %Z'))"
    fi
    echo "0 0 0" >"$f"
    return
  fi
  ((fails == 0)) && since=$now
  fails=$((fails + 1))
  if ((fails >= FAIL_THRESHOLD && !alerted && !suppress)); then
    notify "DOWN: $desc has failed $fails checks in a row (since $(date -d @"$since" '+%F %H:%M %Z'))"
    alerted=1
  fi
  echo "$fails $since $alerted" >"$f"
}

health_ok() { [[ $(curl -s -m 15 "$1" 2>/dev/null) == Healthy ]]; }

if [[ ${1:-} == test ]]; then
  notify "test message from $(hostname) -- alerts are wired up"
  exit 0
fi

state=$(tailscale status --json 2>/dev/null | jq -r .BackendState 2>/dev/null)
if [[ $state != Running ]]; then
  record vps-tailscale 0 "the VPS's own tailscaled (state: ${state:-unknown}), so home checks are paused"
  exit 0
fi
record vps-tailscale 1 "the VPS's own tailscaled"

host_ok=0
tailscale ping -c 3 --timeout 5s "$HOST_NODE" >/dev/null 2>&1 && host_ok=1
record host "$host_ok" "home host $HOST_NODE on the tailnet (frozen/off, home internet down, or tailscale logged out)"

suppress=$((1 - host_ok))
jf_ok=0; health_ok "$JELLYFIN_TAILNET_URL" && jf_ok=1
record jellyfin "$jf_ok" "Jellyfin via its tailnet sidecar ($JELLYFIN_TAILNET_URL)" "$suppress"
pub_ok=0; health_ok "$JELLYFIN_PUBLIC_URL" && pub_ok=1
record public "$pub_ok" "public Jellyfin ($JELLYFIN_PUBLIC_URL)" "$suppress"
