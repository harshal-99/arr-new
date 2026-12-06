#!/usr/bin/env python3
"""Read the Airtel ZTE F670L ONT's web UI (192.168.1.1) with Playwright.

The ONT holds the Airtel PPPoE session (WAN-TR069_INTERNET), so its "Online
Duration" says when the Airtel session last reconnected. That tells a real
line/PPPoE drop apart from loss that happened while the session stayed up
(e.g. 2026-12-06 13:34, when the session had been up for 11 h). Its PON page
gives the optical receive power: GPON ONTs stop working around -27 to -28 dBm,
and this line read -26.2 dBm on 2026-12-06.

Uses the same venv and system Chrome as scripts/be400.py:
    python3 -m venv ~/.local/share/arr-be400/venv
    ~/.local/share/arr-be400/venv/bin/pip install playwright
Put ONT_USER and ONT_PASSWORD in .env.

Usage (with that venv's python):
    scripts/ont.py status [--quiet]
        print signal + internet session state, append a row to
        diagnostics/ont/status.csv
    scripts/ont.py log
        download Management & Diagnosis > Log Management > Download Log to
        diagnostics/ont/log-*.log (empty unless "Save Log" is on)
    scripts/ont.py enable-log
        turn "Save Log" on (a settings change on the ONT; done 2026-12-06)

Always logs out at the end, so a leftover session doesn't block the web UI.
"""
import argparse
import csv
import datetime as dt
import os
import re
import sys

from playwright.sync_api import sync_playwright

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
OUT_DIR = os.path.join(REPO, "diagnostics", "ont")
STATUS_CSV = os.path.join(OUT_DIR, "status.csv")
CSV_FIELDS = ["time", "rx_dbm", "tx_dbm", "module_temp_c", "onu_state",
              "ipv4_status", "online_s", "connected_since", "disconnect_reason"]
# Below this the line is within ~1-2 dB of where GPON optics stop receiving.
RX_WARN_DBM = -25.0


def env_value(name):
    """Read NAME from the environment, else from the repo's .env."""
    if os.environ.get(name):
        return os.environ[name]
    try:
        with open(os.path.join(REPO, ".env")) as fh:
            for line in fh:
                m = re.match(rf"^\s*{name}\s*=\s*(.*)$", line)
                if m:
                    return m.group(1).strip().strip("'\"")
    except FileNotFoundError:
        pass
    return ""


def page_text(page):
    text = page.inner_text("body")
    i = text.find("Page Information")
    return text[i:] if i >= 0 else text


def login(page, url, user, password):
    page.goto(url + "/", wait_until="networkidle", timeout=30000)
    page.fill("#Frm_Username", user)
    page.fill("#Frm_Password", password)
    page.click("#LoginId")
    try:
        page.locator("#mgrAndDiag").wait_for(timeout=20000)
    except Exception:
        lines = [t.strip() for t in page.inner_text("body").split("\n") if t.strip()]
        hint = [t for t in lines if re.search(r"incorrect|invalid|wrong|locked|logged|attempt", t, re.I)]
        raise SystemExit("ONT login failed" + (f": {' | '.join(hint)}" if hint else ""))


def logout(page):
    try:
        page.get_by_text("Logout", exact=True).first.click(timeout=5000)
        page.locator("#Frm_Username").wait_for(timeout=10000)
    except Exception:
        print("warning: logout not confirmed; the ONT session will time out on its own", file=sys.stderr)


def open_page(page, top, sub):
    page.click(f"#{top}")
    page.wait_for_timeout(1500)
    page.click(f"#{sub}")
    page.wait_for_timeout(2500)


def field(text, label):
    m = re.search(rf"{re.escape(label)}\s*(.+)", text)
    return m.group(1).strip() if m else ""


def duration_s(text):
    """'1 d 2 h 32 min 24 s' -> seconds (None if nothing parses)."""
    units = {"d": 86400, "day": 86400, "days": 86400, "h": 3600, "min": 60, "s": 1}
    total, found = 0, False
    for n, u in re.findall(r"(\d+)\s*(days?|d|h|min|s)\b", text):
        total += int(n) * units[u]
        found = True
    return total if found else None


def read_status(page):
    now = dt.datetime.now().replace(microsecond=0)
    open_page(page, "internet", "internetStatus")
    pon = page_text(page)  # the status page opens on its PON tab
    row = {
        "time": now.isoformat(sep=" "),
        "rx_dbm": field(pon, "Optical Module Input Power(dBm)"),
        "tx_dbm": field(pon, "Optical Module Output Power(dBm)"),
        "module_temp_c": field(pon, "Operating Temperature of the Optical Module(°C)"),
        "onu_state": field(pon, "ONU state"),
    }
    page.get_by_text("WAN", exact=True).last.click()
    page.wait_for_timeout(3000)
    wan = page_text(page)
    m = re.search(r"Connection Name\s*WAN-TR069_INTERNET(.*?)(?:Connection Name|$)", wan, re.S)
    sect = m.group(1) if m else ""
    online = duration_s(field(sect, "IPv4 Online Duration"))
    row.update({
        "ipv4_status": field(sect, "IPv4 Connection Status"),
        "online_s": "" if online is None else str(online),
        "connected_since": "" if online is None else (now - dt.timedelta(seconds=online)).isoformat(sep=" "),
        "disconnect_reason": field(sect, "Disconnect Reason"),
    })
    return row


def save_status(row):
    new = not os.path.exists(STATUS_CSV)
    with open(STATUS_CSV, "a", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=CSV_FIELDS)
        if new:
            w.writeheader()
        w.writerow(row)


def describe(row):
    parts = [f"internet session {row['ipv4_status'] or '?'}"]
    if row["connected_since"]:
        parts.append(f"since {row['connected_since']} ({int(row['online_s']) / 3600:.1f} h)")
    if row["disconnect_reason"] and row["disconnect_reason"] != "None":
        parts.append(f"reason {row['disconnect_reason']}")
    rx = row["rx_dbm"]
    sig = f"rx {rx} dBm, tx {row['tx_dbm']} dBm, module {row['module_temp_c']} C"
    try:
        if float(rx) < RX_WARN_DBM:
            sig += f" (LOW: below {RX_WARN_DBM} dBm)"
    except ValueError:
        pass
    return "; ".join(parts) + "; " + sig


def download_log(page):
    open_page(page, "mgrAndDiag", "logMgr")
    path = os.path.join(OUT_DIR, f"log-{dt.datetime.now():%Y%m%d-%H%M%S}.log")
    with page.expect_download(timeout=30000) as dl:
        page.click("#Btn_save_LogManagerConf")
    dl.value.save_as(path)
    size = os.path.getsize(path)
    print(f"wrote {path} ({size} bytes)" + ("; empty, is Save Log on?" if size == 0 else ""))


def enable_log(page):
    open_page(page, "mgrAndDiag", "logMgr")
    if page.is_checked("#LogEnable1"):
        print("Save Log was already on")
        return
    page.check("#LogEnable1")
    page.click("#Btn_apply_LogManagerConf")
    page.wait_for_timeout(4000)
    open_page(page, "mgrAndDiag", "logMgr")  # reload to confirm it stuck
    if not page.is_checked("#LogEnable1"):
        raise SystemExit("Save Log still off after Apply")
    print(f"Save Log on (log level {page.input_value('#LogLevel')})")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("command", choices=["status", "log", "enable-log"])
    ap.add_argument("--url", default=env_value("ONT_URL") or "http://192.168.1.1")
    ap.add_argument("--quiet", action="store_true", help="status: print only the one-line summary")
    ap.add_argument("--headed", action="store_true", help="show the browser window")
    a = ap.parse_args()

    user, password = env_value("ONT_USER") or "admin", env_value("ONT_PASSWORD")
    if not password:
        raise SystemExit("set ONT_PASSWORD in .env (the ONT admin password)")
    os.makedirs(OUT_DIR, exist_ok=True)

    with sync_playwright() as p:
        browser = p.chromium.launch(channel="chrome", headless=not a.headed)
        page = browser.new_page(viewport={"width": 1440, "height": 900}, accept_downloads=True)
        try:
            login(page, a.url, user, password)
            if a.command == "status":
                row = read_status(page)
                save_status(row)
                print(describe(row) if a.quiet else "\n".join(f"{k}: {v}" for k, v in row.items()))
            elif a.command == "log":
                download_log(page)
            else:
                enable_log(page)
        except Exception:
            shot = os.path.join(OUT_DIR, f"{a.command}-{dt.datetime.now():%Y%m%d-%H%M%S}-error.png")
            page.screenshot(path=shot, full_page=True)
            print(f"error screenshot: {shot}", file=sys.stderr)
            raise
        finally:
            logout(page)
            browser.close()


if __name__ == "__main__":
    main()
