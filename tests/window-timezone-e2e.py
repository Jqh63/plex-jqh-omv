#!/usr/bin/env python3
"""The uptime window is the HOME's clock, whatever the phone's timezone.

Before 2026-12-30 it was compared to the phone's own hours: in the US the app
presumed "on" for a server that was off (and the reverse), and announced the
auto-wake at a French hour without saying so. The label is in phone time.
Usage: python3 tests/window-timezone-e2e.py [repo_dir]
"""
import os
import sys
from datetime import datetime

from browser_guard import ensure as _ensure_browser

_ensure_browser()

from playwright.sync_api import sync_playwright  # noqa: E402

REPO = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
URL = ("file://" + os.path.join(os.path.abspath(REPO), "index.html")
       + "?host=h.invalid&mac=AABBCCDDEEFF&relay=https://r.invalid&token=x&window=13h50-00h10")
IN, OUT = "2026-12-30T20:00:20Z", "2026-12-31T02:00:20Z"  # 21:00 and 03:00 at home
SUMMER = "2026-07-15T02:00:20Z"  # 04:00 at home
# (phone timezone, instant, in window, auto-wake label, last window end)
CASES = [
    ("Europe/Paris", IN, True, "13h50", "2026-12-29T23:10:00Z"),
    ("Europe/Paris", OUT, False, "13h50", "2026-12-30T23:10:00Z"),
    ("America/New_York", IN, True, "07h50", "2026-12-29T23:10:00Z"),
    ("America/New_York", OUT, False, "07h50", "2026-12-30T23:10:00Z"),
    ("America/Los_Angeles", IN, True, "04h50", "2026-12-29T23:10:00Z"),
    ("America/Los_Angeles", SUMMER, False, "04h50", "2026-07-14T22:10:00Z"),
    ("Asia/Kolkata", OUT, False, "18h20", "2026-12-30T23:10:00Z"),
]
fails = 0
with sync_playwright() as p:
    for engine in os.environ.get("PWA_ENGINES", "chromium,webkit").split(","):
        b = getattr(p, engine).launch()
        for tz, now, inside, label, ended in CASES:
            ctx = b.new_context(timezone_id=tz, viewport={"width": 320, "height": 700})
            pg = ctx.new_page()
            pg.route("https://**", lambda r: r.abort())
            pg.clock.set_fixed_time(datetime.fromisoformat(now.replace("Z", "+00:00")))
            pg.goto(URL)
            got = pg.evaluate("""() => { wakeFailed = false; setOffline();
                const s = document.getElementById('statusSub');
                return [inUptimeWindow(), windowStartLabel(), new Date(windowEndedAtMs()).toISOString(),
                        s.textContent, s.scrollWidth > s.clientWidth]; }""")
            want = [inside, label, ended.replace("Z", ".000Z"),
                    "" if inside else "réveil auto à " + label, False]
            ok = got == want
            fails += not ok
            print(f"  [{'PASS' if ok else 'FAIL'}] {engine} {tz} {now}" + ("" if ok else f" — got {got}, want {want}"))
            ctx.close()
        b.close()
print("ALL PASS" if not fails else f"{fails} FAIL")
sys.exit(1 if fails else 0)
