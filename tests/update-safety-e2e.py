#!/usr/bin/env python3
"""Service worker update: never cut an action short, never lie about the version.

Before 2026-12-24 the page reloaded the moment a new worker took over, wiping
settings being typed and possibly cancelling a wake POST in transit, and the
footer showed the next version with a ✓ while it was still installing.
Before 2026-12-30b an update missing a page or a script the app needs to start
was accepted and the complete old cache deleted: with a silent network, the next
opening stayed on the splash logo (cases 10 to 13).
Usage: python3 tests/update-safety-e2e.py [repo_dir]
"""
import os
import re
import shutil
import sys
import tempfile
import threading
import time
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

from browser_guard import ensure as _ensure_browser

_ensure_browser()

from playwright.sync_api import sync_playwright  # noqa: E402

REPO = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OLD, NEW = "2026-01-01a", "2099-01-01a"
CONFIGURED = "index.html?host=example.invalid&mac=AABBCCDDEEFF&relay=https://relay.invalid&token=x"
# The relay is faked in the page: the wake stays in transit until __wolDone().
FAKE_RELAY = """
  const real = window.fetch;
  window.fetch = function (u, o) {
    u = String(u && u.url || u);
    if (u.indexOf('relay.invalid/wol') >= 0)
      return new Promise(r => { window.__wolDone = () => r(new Response('{}', {status: 200})); });
    if (u.indexOf('.invalid') >= 0)
      return Promise.resolve(new Response('{"up":false}', {status: 200, headers: {'Content-Type': 'application/json'}}));
    return real.apply(this, arguments);
  };"""
fails = []


def check(name, cond, got):
    print(("  [PASS] " if cond else "  [FAIL] ") + name + ("" if cond else f" — got: {got}"))
    if not cond:
        fails.append(name)


class Site:
    """A served copy of the app, installed as OLD, then republished as NEW."""

    def __init__(self, browser, precache_ms=None):
        self.precache_ms = precache_ms
        self.fail = self.hold = None
        self.mute = None  # an Event: requests are accepted, unanswered until it is set
        self.release = threading.Event()
        self.hits = []  # (seconds, file, muted): what a failed case is explained with
        self.dir = tempfile.mkdtemp()
        for f in os.listdir(REPO):
            if os.path.isfile(os.path.join(REPO, f)):
                shutil.copy(os.path.join(REPO, f), self.dir)
        # CSP allows https only; this server is http (temp copy only).
        p = os.path.join(self.dir, "index.html")
        t = open(p).read()
        open(p, "w").write(t.replace("connect-src https:", "connect-src 'self' https:"))
        self.publish(OLD)
        site = self

        class H(SimpleHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                f = self.path.split("?")[0].split("/")[-1]
                site.hits.append((round(time.monotonic(), 1), f or "./", bool(site.mute)))
                # Second-grained dates: OLD and NEW written back to back gave 304.
                del self.headers["If-Modified-Since"]
                if site.mute:
                    site.mute.wait(20)
                    return
                if f == site.hold:
                    site.release.wait(20)
                if f == site.fail:
                    self.send_error(503)
                    return
                try:
                    super().do_GET()
                except (BrokenPipeError, ConnectionResetError):
                    pass

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), partial(H, directory=self.dir))
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}/"
        self.ctx = browser.new_context(viewport={"width": 360, "height": 780})
        self.ctx.add_init_script(FAKE_RELAY)
        pg = self.open(CONFIGURED)
        pg.wait_for_function("() => navigator.serviceWorker.controller", timeout=10000)
        pg.close()
        self.publish(NEW)

    def publish(self, v):
        p = os.path.join(self.dir, "sw.js")
        t = open(p).read()
        t = re.sub(r"(var CACHE = 'plex-jqh-omv-v8-)[^']+", r"\g<1>" + v, t)
        if self.precache_ms:  # a hung file must not cost the real 30 s
            t = re.sub(r"(PRECACHE_TIMEOUT_MS = )\d+", rf"\g<1>{self.precache_ms}", t)
        open(p, "w").write(t)

    def open(self, page="index.html"):
        pg = self.ctx.new_page()
        pg.goto(self.url + page)
        return pg

    def installed(self, pg):
        """The new worker is active, and had time to reload the page."""
        pg.wait_for_function("""() => navigator.serviceWorker.getRegistration().then(r =>
            !r.installing && !r.waiting && caches.keys().then(k => k.length === 1 && k[0].includes('2099')))""",
                             timeout=10000)
        pg.wait_for_timeout(1500)

    def close(self):
        self.release.set()
        self.ctx.close()
        self.srv.shutdown()
        self.srv.server_close()
        shutil.rmtree(self.dir, ignore_errors=True)


def footer(pg):
    pg.wait_for_function("() => /v8/.test(document.getElementById('footerVersion').textContent)", timeout=10000)
    return pg.text_content("#footerVersion .v-label")


def updated(pg):
    try:
        pg.wait_for_function("() => /2099/.test((document.querySelector('#footerVersion .v-label')||{}).textContent)"
                             " && !window.__mark", timeout=10000)
        return True
    except Exception:  # noqa: BLE001
        return False


def cache_names(pg):
    return pg.evaluate("() => caches.keys()")


def starts_offline(s):
    """Opened from the home screen while the network accepts and never answers."""
    muted = s.mute = threading.Event()
    pg = s.ctx.new_page()
    try:
        pg.goto(s.url, wait_until="commit", timeout=5000)
        pg.wait_for_function("() => typeof showToast === 'function'", timeout=4000)
        return True
    except Exception:  # noqa: BLE001
        return False
    finally:
        s.mute = None
        muted.set()  # or a hung sw.js check would hold back every later one
        pg.close()


def why_not_updated(s, pg, before, t0):
    state = """() => navigator.serviceWorker.getRegistration().then(r => caches.keys().then(k => ({
        installing: r && r.installing && r.installing.state, waiting: !!(r && r.waiting),
        active: r && r.active && r.active.state, caches: k, mark: window.__mark || null,
        footer: document.getElementById('footerVersion').textContent})))"""
    out = {"state": pg.evaluate(state), "hits": [(round(h[0] - t0, 1), h[1]) for h in s.hits[before:]]}
    pg.evaluate("() => window.dispatchEvent(new Event('focus'))")
    out["after a return to the app"] = updated(pg)
    return out


def incomplete_update_cases(b, engine):
    for n, bad, how in (("10", "app.js", "fail"), ("11", "", "fail"), ("12", "preconnect.js", "hold")):
        s = Site(b, precache_ms=1500)
        setattr(s, how, bad)
        pg = s.open()
        pg.wait_for_timeout(4000)
        names = cache_names(pg)
        what = f"{bad or './'} {'hangs' if how == 'hold' else 'fails'}"
        check(f"{n} [{engine}] {what}: only the complete old version is kept",
              len(names) == 1 and OLD in names[0], names)
        pg.close()
        check(f"{n} [{engine}] {what}: the app still starts on a silent network", starts_offline(s), "blocked")
        if n == "10":
            s.fail = None
            before, t0 = len(s.hits), time.monotonic()
            pg = s.open()
            ok = updated(pg)
            check(f"{n} [{engine}] file back: the next opening updates", ok, "" if ok else why_not_updated(s, pg, before, t0))
        s.close()

    s = Site(b, precache_ms=1500)
    s.hold = "icon-512-v4.png"
    pg = s.open()
    check(f"13 [{engine}] an icon hangs: the update still goes through", updated(pg), footer(pg))
    pg.close()
    check(f"13 [{engine}] and the app starts on a silent network", starts_offline(s), "blocked")
    s.close()


with sync_playwright() as p:
    for engine in os.environ.get("PWA_ENGINES", "chromium,webkit").split(","):
        b = getattr(p, engine).launch()
        incomplete_update_cases(b, engine)
        b.close()

    b = p.chromium.launch()

    s = Site(b)
    pg = s.open()
    check("1 idle page: reloads by itself", updated(pg), footer(pg))
    s.close()

    s = Site(b)
    s.hold = "app.js"
    pg = s.open()
    pg.evaluate("() => { window.__mark = 1; showSettings(); }")
    pg.wait_for_timeout(400)
    pg.fill("#cfgTitle", "Salon")
    s.release.set()
    s.installed(pg)
    v = pg.evaluate("() => [window.__mark, document.getElementById('cfgTitle').value]")
    check("2 settings open: typing kept", v == [1, "Salon"], v)
    ok = OLD in footer(pg) and pg.evaluate("() => document.getElementById('vLatest').hidden")
    check("3 installed but not loaded: old version shown, no ✓", ok, footer(pg))
    pg.evaluate("() => window.cancelSettings && cancelSettings()")
    check("4 settings closed: reloads by itself", updated(pg), footer(pg))
    s.close()

    s = Site(b)
    s.hold = "app.js"
    pg = s.open()
    pg.evaluate("() => { window.__mark = 1; postWol(); }")
    s.release.set()
    s.installed(pg)
    m = pg.evaluate("() => window.__mark")
    check("5 wake in transit: no reload", m == 1, m)
    pg.evaluate("() => window.__wolDone && window.__wolDone()")
    check("6 wake delivered: reloads by itself", updated(pg), footer(pg))
    s.close()

    s = Site(b)
    s.hold = "icon-512-v4.png"
    s.open().wait_for_timeout(1200)
    pg = s.open()
    pg.wait_for_timeout(1200)
    ok = OLD in footer(pg) and pg.evaluate("() => document.getElementById('vLatest').hidden")
    check("7 install under way, second opening: old version, no ✓", ok, footer(pg))
    s.close()

    s = Site(b)
    s.hold = "icon-512-v4.png"
    fresh = b.new_context()
    fresh.add_init_script(FAKE_RELAY)
    pg = fresh.new_page()
    pg.goto(s.url + CONFIGURED)
    pg.wait_for_timeout(800)
    s.release.set()
    check("9 first visit on a slow network: the version ends up shown", updated(pg), pg.text_content("#footerVersion"))
    fresh.close()
    s.close()

    s = Site(b)
    s.fail = "debug.js"
    pg = s.open()
    check("8 one file fails: the update still goes through", updated(pg), footer(pg))
    s.close()
    b.close()

print("ALL PASS" if not fails else "FAIL: " + ", ".join(fails))
sys.exit(0 if not fails else 1)
