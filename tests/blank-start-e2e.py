#!/usr/bin/env python3
"""The app starts even when every third-party server hangs.

2026-12-30: the pages loaded a Google Fonts stylesheet from <head>. A request
that hangs (no error, no answer) blocks both the paint and the scripts that
follow: white page, no request to the relay. An abort does not reproduce it.
Usage: python3 tests/blank-start-e2e.py [repo_dir]
"""
import os
import sys
import threading
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

from browser_guard import ensure as _ensure_browser

_ensure_browser()

from playwright.sync_api import sync_playwright  # noqa: E402

REPO = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
fails = []


def check(name, cond, got):
    print(("  [PASS] " if cond else "  [FAIL] ") + name + ("" if cond else f" — got: {got}"))
    if not cond:
        fails.append(name)


class H(SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass


srv = ThreadingHTTPServer(("127.0.0.1", 0), partial(H, directory=REPO))
threading.Thread(target=srv.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{srv.server_address[1]}/"

with sync_playwright() as p:
    b = p.chromium.launch()
    for page in ("index.html", "debug.html", "fallback.html"):
        ctx = b.new_context(viewport={"width": 320, "height": 690})
        outside = []
        # Neither answered nor aborted: the request stays pending.
        ctx.route(lambda u: not u.startswith(BASE), lambda r: outside.append(r.request.url))
        pg = ctx.new_page()
        pg.goto(BASE + page, wait_until="commit")
        try:
            pg.wait_for_function("() => document.readyState !== 'loading'"
                                 " && performance.getEntriesByName('first-contentful-paint').length", timeout=5000)
            ok = True
        except Exception:  # noqa: BLE001
            ok = False
        check(f"{page}: painted and parsed with third parties hanging", ok, outside)
        check(f"{page}: loads nothing from another origin", not outside, outside)
        if ok:
            n = pg.evaluate("""() => Promise.all(["700 16px 'DM Sans'", "500 16px 'JetBrains Mono'"]
                .map(f => document.fonts.load(f).then(l => l.length, () => 0)))""")
            check(f"{page}: both bundled fonts load", n == [1, 1], n)
        ctx.close()
    b.close()
srv.shutdown()

print("FAILED: " + ", ".join(fails) if fails else "ALL PASS")
sys.exit(1 if fails else 0)
