"""Temporary. VARIANT x N rounds of: install OLD, refused NEW, file back, reopen (WebKit)."""
import os, shutil, sys, tempfile, time
sys.argv = sys.argv[:1]
here = os.path.dirname(os.path.abspath(__file__))
src = open(os.path.join(here, "update-safety-e2e.py")).read()
exec(src[:src.index("with sync_playwright() as p:")].replace("__file__", repr(os.path.join(here, "x.py"))))
V, N = os.environ["VARIANT"], int(os.environ.get("N", "6"))

REPO0, REPO = REPO, tempfile.mkdtemp()
for f in os.listdir(REPO0):
    if os.path.isfile(os.path.join(REPO0, f)):
        shutil.copy(os.path.join(REPO0, f), REPO)


def patch(f, a, b):
    t = open(os.path.join(REPO, f)).read()
    assert t.count(a) == 1, (f, a, t.count(a))
    open(os.path.join(REPO, f), "w").write(t.replace(a, b))


if V == "skiplate":  # skipWaiting only once the install has succeeded
    patch("sw.js", "e.waitUntil(precache());\n  self.skipWaiting();",
          "e.waitUntil(precache().then(function(){ return self.skipWaiting(); }));")
if V == "oneupdate":  # register() already checks: no second concurrent job
    patch("app.js", ".then(function(reg){\n    if(reg&&reg.update)reg.update();\n  }).catch(function(){});\n  // 1.",
          ".catch(function(){});\n  // 1.")
if V == "late":  # the exact app.js of the fix
    shutil.copy(os.path.join(here, "zz-late-app.js"), os.path.join(REPO, "app.js"))
if V == "retry":  # a refused essential file is asked again, 2 s apart, before giving up
    patch("sw.js", "return Promise.all(FILES.map(fetchFile))", """var again = function(f, left){
    return fetchFile(f).catch(function(e){
      if (!left) throw e;
      return new Promise(function(r){ setTimeout(r, 2000); }).then(function(){ return again(f, left - 1); });
    });
  };
  return Promise.all(FILES.map(function(f){ return again(f, 3); }))""")

STATE = """() => navigator.serviceWorker.getRegistration().then(r => caches.keys().then(k => ({
  i: r && r.installing && r.installing.state, w: !!(r && r.waiting), a: r && r.active && r.active.state, k})))"""
bad = 0
with sync_playwright() as p:
    b = p.webkit.launch()

    class Persistent:
        def new_context(self, **kw):
            self.dir = tempfile.mkdtemp()
            return p.webkit.launch_persistent_context(self.dir, **kw)

    pers = Persistent()
    for k in range(N):
        s = Site(pers if V == "persistent" else b, precache_ms=1500)
        s.fail = "app.js"
        pg = s.open(); pg.wait_for_timeout(4000)
        st1 = pg.evaluate(STATE); pg.close()
        if V != "nomute":
            starts_offline(s)
        s.fail = None
        n0, t0 = len(s.hits), time.monotonic()
        pg = s.open(); ok = updated(pg)
        line = {"ok": ok, "after refusal": st1}
        if not ok:
            bad += 1
            line["stuck"] = pg.evaluate(STATE)
            line["hits"] = [(round(h[0] - t0, 1), h[1]) for h in s.hits[n0:]]
            pg.close(); time.sleep(5)
            pg = s.open(); line["all pages closed 5 s"] = updated(pg)
            if V == "persistent" and not line["all pages closed 5 s"]:
                s.ctx.close()
                s.ctx = p.webkit.launch_persistent_context(pers.dir, viewport={"width": 360, "height": 780})
                s.ctx.add_init_script(FAKE_RELAY)
                pg = s.open(); line["app killed and reopened"] = updated(pg)
        print("ROUND", V, line, flush=True)
        s.close()
print(f"RESULT {V} stuck={bad}/{N}")
