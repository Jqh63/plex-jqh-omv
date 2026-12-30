import os, sys
sys.argv = sys.argv[:1]
here = os.path.dirname(os.path.abspath(__file__))
src = open(os.path.join(here, "update-safety-e2e.py")).read()
src = src[:src.index("with sync_playwright() as p:")].replace("__file__", repr(os.path.join(here, "x.py")))
src = src.replace('("11", "", "fail"), ("12", "preconnect.js", "hold")', '')
i = src.index('    s = Site(b, precache_ms=1500)\n    s.hold = "icon-512-v4.png"')
exec(src[:i])
with sync_playwright() as p:
    b = p.webkit.launch()
    for k in range(25):
        incomplete_update_cases(b, "webkit")
    b.close()
print("fails", len(fails)); sys.exit(1)
