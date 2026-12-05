#!/usr/bin/env python3
"""Log into the TP-Link Archer BE400's web UI with Playwright.

The BE400 encrypts the password in the browser (RSA + AES via its own
JavaScript), so a real browser does the login rather than curl. It drives the
system Google Chrome (channel "chrome"), so no Playwright browser download is
needed.

Setup (once, outside the repo):
    sudo apt-get install -y python3.14-venv
    python3 -m venv ~/.local/share/arr-be400/venv
    ~/.local/share/arr-be400/venv/bin/pip install playwright
Put the router's admin password in .env as BE400_PASSWORD.

Usage:
    ~/.local/share/arr-be400/venv/bin/python scripts/be400.py login
        log in, screenshot the landing page, log out
    ~/.local/share/arr-be400/venv/bin/python scripts/be400.py explore
        log in, save a screenshot plus the visible menu/link text, log out
    ~/.local/share/arr-be400/venv/bin/python scripts/be400.py syslog
        log in, download Advanced > System > System Log (SAVE TO LOCAL), log out

Output goes to diagnostics/be400/ (gitignored). The script always logs out,
because the BE400 allows only one admin session at a time and a leftover one
locks the owner out of the web UI until it times out.
"""
import argparse
import datetime as dt
import os
import re
import sys
import tarfile

from playwright.sync_api import TimeoutError as PWTimeout
from playwright.sync_api import sync_playwright

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
OUT_DIR = os.path.join(REPO, "diagnostics", "be400")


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


def stamp():
    return dt.datetime.now().strftime("%Y%m%d-%H%M%S")


def visible(page, text):
    # Quoted = exact match, so "IPv6" doesn't hit "IPv6 LAN IP:".
    return page.locator(f'text="{text}" >> visible=true').first


def login(page, url, password):
    page.goto(url + "/webpages/index.html", wait_until="networkidle")
    page.locator("input[type=password]:visible").first.fill(password)
    page.get_by_text(re.compile(r"^\s*LOG IN\s*$", re.I)).first.click()
    # The header's "Log Out" appears only once logged in.
    try:
        visible(page, "Log Out").wait_for(timeout=30000)
    except PWTimeout:
        lines = [t.strip() for t in page.locator("body").inner_text().split("\n") if t.strip()]
        hint = [t for t in lines if re.search(r"incorrect|invalid|wrong|locked|another|attempt", t, re.I)]
        raise SystemExit("BE400 login failed" + (f": {' | '.join(hint)}" if hint else " (no dashboard after 30 s)"))
    page.wait_for_load_state("networkidle")


def open_menu(page, *items):
    """Click through menu entries by their visible text, e.g. Advanced, System, System Log."""
    for item in items:
        visible(page, item).click()
        page.wait_for_load_state("networkidle")


def logout(page):
    try:
        visible(page, "Log Out").click(timeout=5000)
    except PWTimeout:
        print("warning: no Log Out button; the session will time out on its own", file=sys.stderr)
        return
    try:  # the confirmation dialog's button is upper-case; the header's is "Log Out"
        visible(page, "LOG OUT").click(timeout=5000)
    except PWTimeout:
        print("warning: no logout confirmation dialog", file=sys.stderr)
    try:
        page.locator("input[type=password]:visible").first.wait_for(timeout=10000)
    except PWTimeout:
        print("warning: still not back at the login page after Log Out", file=sys.stderr)


def save_syslog(page, base):
    open_menu(page, "Advanced", "System", "System Log")
    visible(page, "SAVE TO LOCAL").wait_for(timeout=15000)
    with page.expect_download(timeout=30000) as dl:
        visible(page, "SAVE TO LOCAL").click()
    # The download is a .tar.gz holding ./syslog.log (firmware 1.5.4).
    archive = base + ".tar.gz"
    dl.value.save_as(archive)
    path = base + ".log"
    with tarfile.open(archive) as tf:
        member = next(m for m in tf.getmembers() if m.isfile() and m.name.endswith(".log"))
        with tf.extractfile(member) as src, open(path, "wb") as dst:
            dst.write(src.read())
    os.remove(archive)
    with open(path, errors="replace") as fh:
        lines = [l.rstrip("\n") for l in fh if l.strip()]
    stamps = sorted(l[:19] for l in lines if re.match(r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d", l))
    span = f"{stamps[0]} -> {stamps[-1]}" if stamps else "no timestamps"
    print(f"wrote {path} ({len(lines)} lines, {span})")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("command", choices=["login", "explore", "syslog"])
    ap.add_argument("--url", default=env_value("BE400_URL") or "http://192.168.0.1")
    ap.add_argument("--headed", action="store_true", help="show the browser window")
    a = ap.parse_args()

    password = env_value("BE400_PASSWORD")
    if not password:
        raise SystemExit("set BE400_PASSWORD in .env (the BE400 admin password)")
    os.makedirs(OUT_DIR, exist_ok=True)
    base = os.path.join(OUT_DIR, f"{a.command}-{stamp()}")

    with sync_playwright() as p:
        browser = p.chromium.launch(channel="chrome", headless=not a.headed)
        page = browser.new_page(viewport={"width": 1440, "height": 900}, accept_downloads=True)
        try:
            login(page, a.url, password)
            if a.command == "syslog":
                save_syslog(page, base)
            elif a.command == "explore":
                page.screenshot(path=base + ".png", full_page=True)
                texts = page.locator("a:visible, [role=menuitem]:visible, li:visible > span:visible").all_inner_texts()
                hrefs = page.eval_on_selector_all("a[href]", "els => els.map(e => e.getAttribute('href'))")
                with open(base + ".txt", "w") as fh:
                    fh.write(f"url: {page.url}\ntitle: {page.title()}\n\n-- visible menu/link text\n")
                    fh.write("\n".join(sorted({t.strip() for t in texts if t.strip()})))
                    fh.write("\n\n-- hrefs\n" + "\n".join(sorted({h for h in hrefs if h})) + "\n")
                print(f"wrote {base}.png and {base}.txt")
            else:
                page.screenshot(path=base + ".png", full_page=True)
                print(f"logged in; wrote {base}.png")
        except Exception:
            page.screenshot(path=base + "-error.png", full_page=True)
            print(f"error screenshot: {base}-error.png", file=sys.stderr)
            raise
        finally:
            logout(page)
            browser.close()


if __name__ == "__main__":
    main()
