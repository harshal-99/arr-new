#!/usr/bin/env python3
"""Group the ping logger's samples into loss episodes and say which layer failed.

Reads diagnostics/ping/ping-YYYY-MM-DD.csv (written by scripts/ping-logger.sh).
An episode is a run of samples with any loss, split where more than GAP_S
seconds pass without loss. Each lossy sample gets one category:

  ROUTER  gateway 100% lost: the BE400 itself is not answering (hang/reboot)
  LAN     NAS or gateway partly lost: the home LAN is failing (2026-11/12:
          hours long, NAS unreachable, gateway RTT ~5 ms instead of ~1 ms)
  NAS     only the NAS lost
  ONT     internet lost and the ONT (192.168.1.1) also lost: BE400 WAN side,
          the cable, or the ONT's LAN side
  AIRTEL  internet lost while the gateway, NAS and ONT all answer
  WAN     internet lost, gateway and NAS fine, no ONT column (before
          2026-12-05) so ONT vs Airtel can't be told apart

The episode's label is its most common category; the counts are printed too,
because long episodes can mix kinds (2026-12-01: 6 h AIRTEL/WAN, then LAN).
Judging an episode by its first sample alone mislabels LAN-wide failures as
internet-only, which is why this exists.

Usage: classify-outages.py [--since 'YYYY-MM-DD HH:MM'] [--until ...] [--min-samples N]
"""
import argparse
import csv
import datetime as dt
import glob
import os
from collections import Counter

GAP_S = 60
PING_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "diagnostics", "ping")


def num(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


def category(r):
    gw, nas, wan, ont = num(r.get("gw_loss")), num(r.get("nas_loss")), num(r.get("wan_loss")), num(r.get("ont_loss"))
    gw, nas, wan = gw or 0, nas or 0, wan or 0
    if gw >= 100:
        return "ROUTER"
    if gw > 0 or (nas > 0 and wan > 0):
        return "LAN"
    if nas > 0:
        return "NAS"
    if wan > 0:
        if ont is None:
            return "WAN"
        return "ONT" if ont > 0 else "AIRTEL"
    return None


def load(since, until):
    rows = []
    for f in sorted(glob.glob(os.path.join(PING_DIR, "ping-*.csv"))):
        day = os.path.basename(f)[5:15]
        if day < since.strftime("%F") or day > until.strftime("%F"):
            continue
        with open(f, newline="") as fh:
            for r in csv.DictReader(fh):
                try:
                    t = dt.datetime.strptime(r["time"], "%Y-%m-%d %H:%M:%S")
                except (KeyError, TypeError, ValueError):
                    continue
                if since <= t <= until:
                    rows.append((t, r))
    rows.sort(key=lambda x: x[0])
    return rows


def episodes(rows):
    cur = None
    for t, r in rows:
        c = category(r)
        if c is None:
            continue
        if cur and (t - cur["end"]).total_seconds() <= GAP_S:
            cur["end"] = t
        else:
            if cur:
                yield cur
            cur = {"start": t, "end": t, "cats": Counter(), "gw_rtt": []}
        cur["cats"][c] += 1
        rtt = num(r.get("gw_rtt"))
        if rtt:
            cur["gw_rtt"].append(rtt)
    if cur:
        yield cur


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--since", default=None)
    p.add_argument("--until", default=None)
    p.add_argument("--min-samples", type=int, default=2,
                   help="hide episodes with fewer lossy samples (default 2, as the ping logger's streak)")
    a = p.parse_args()
    parse = lambda s: dt.datetime.fromisoformat(s)
    until = parse(a.until) if a.until else dt.datetime.now()
    since = parse(a.since) if a.since else until - dt.timedelta(days=1)

    totals = Counter()
    print(f"Loss episodes {since:%F %H:%M} -> {until:%F %H:%M} (samples every ~5 s)")
    for e in episodes(load(since, until)):
        n = sum(e["cats"].values())
        if n < a.min_samples:
            continue
        label = e["cats"].most_common(1)[0][0]
        totals[label] += 1
        mins = (e["end"] - e["start"]).total_seconds() / 60
        rtt = sum(e["gw_rtt"]) / len(e["gw_rtt"]) if e["gw_rtt"] else 0
        mix = " ".join(f"{k}={v}" for k, v in e["cats"].most_common())
        print(f"{e['start']:%m-%d %H:%M:%S}  {mins:6.1f} min  {label:7s} lossy={n:<5d} [{mix}]  gw_rtt={rtt:.1f}ms")
    print("Totals by label: " + (", ".join(f"{k}={v}" for k, v in totals.most_common()) or "none"))


if __name__ == "__main__":
    main()
