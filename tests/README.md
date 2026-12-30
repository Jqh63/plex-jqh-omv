# plex-jqh-omv tests

Two-layer test suite for the PWA's v8 status / probe / cold-radio resume
state machine, plus the render pins that guard what the eye actually sees.

> **Why the render pins exist.** Four defects in a single day (2026-07-28) were
> found by looking at the RENDER while every assertion stayed green: a mask
> applied by a CSS class that an inline style silently beat, a string truncated
> at 360 px, a label off-centre in a card of the right height, and a focus ring
> that Chromium was drawing by itself. On this tile, an assertion about styles
> is not an assertion about what the family sees — measure positions, sizes and
> computed values, and verify the pin FAILING against the code before the fix.

## Layout

| File | What | Speed |
|---|---|---|
| `state-machine-sim.py` | Deterministic Python sim of the app.js v8 timer/fetch logic. `OldCascade` (v7 baseline) vs `V8App` on the status scenarios + a contrast check. Models the v8.4 power-button honesty (`BuggyButtonApp` baseline) AND the v8.5 status-card honesty (`BuggyCardApp` baseline) — the confident green ("Serveur allumé" / "En ligne") lights once a live probe settles, never off a cache pre-paint; a relay `stale=true` up is still trusted as up (a healthy home is almost always served stale → gating green on `!stale` stuck the indicator orange, so honesty keys on "a live probe settled this session", not the stale flag). v8.5 also shortens the self-healing poll (15 s → 8 s) so a just-stopped home corrects to red in ~8 s, asserted via `expect_red_by`. | ~50 ms |
| `cold-radio-e2e.py` | Playwright headless drives the PWA on Chromium **and WebKit/Safari** (cross-browser, see § Engines) with mocked network + spoofed visibilitychange. 30 scenarios × engine. **Runtime (2026-07-29, after the parallel fan-out): ~190 s both engines, ~180 s chromium-only** — the two engines now run as one subprocess each and no longer wait for one another (`PWA_PARALLEL=0` restores the streaming sequential run) — 80 % of the family is on Android, so `PWA_ENGINES=chromium` is the iteration mode (the run prints a loud PARTIAL banner) and both engines are the merge gate. The suite drives the app on a shortened status poll (`?poll=`, test-only knob in app.js, `PWA_POLL_MS` to change it): the relay-down warn only hardens on the 3rd consecutive miss, which at the production 8 s cadence meant sampling at T+18/T+26 — cumulated wait went 158 s → 102 s per engine, same property, same positive control. ⚠️ The sentence that used to close here — "what is left is per-scenario browser overhead, not waiting" — was measured FALSE on 2026-07-29: waits are 108 s of the ~187 s, overhead 28 s. See the runtime note below. Covers the **status** machine — it never fires a wake. Since 2026-07-28 it can also take the **radio** away (`offline=True`, plus `restore_online_at_s`/`phase` to give it back): route interception answers even in an offline context, so an offline scenario whose plans still serve `up` tests a state that cannot exist — the plans must fail too, and `phase` lets them key on the radio rather than on a call count. Since 2026-07-29 it also drives the **relay-less install** (`no_relay=True`, no `&relay=` in the URL) — a fork's default, where `probe()` takes its own branch and the direct-home fetch IS the verdict; those three scenarios assert `counters['relay'] == 0`, because a relay call in that mode means the branch under test was never entered. | ~190 s both |
| `flaky-net-sim.py` | Playwright on a **latency-only** tape: the home is UP for the whole run, the relay always holds the right answer, ONLY `/status` latency varies — so every non-green second on screen is a NETWORK artefact, which is exactly the 2026-08-16 complaint. Samples the VISIBLE label 4×/s (the paint ring records decisions; this records the screen). Carries the **v8.76 grace pin**: a cold open with ONE missed probe must show zero unknown (it flashed 0,3 s before the fix — verified failing), with the 3-miss run as positive control (it MUST still reach `Statut inconnu`, else the pin would also pass on an app that never admits doubt) and a settled-verdict run pinning immunity to latency. ⚠️ Three instrument bugs were paid to get trustworthy numbers, all documented in its docstring: `time.sleep()` in a sync route handler stalls Playwright's dispatch thread (impossible timings); a relay served over `http://` is silently ignored by `validRelay()`, so the app runs its relay-LESS branch and prints a confident result about the wrong code path (the tell is `src=poll` instead of `src=hb` in the journal); and an expected label of `"Serveur"` instead of `"En ligne"` skews the whole tally. | ~190 s |
| `wake-e2e.py` | Playwright headless on the **wake** paths, which `cold-radio-e2e.py` does not touch — and where the 2026-07-14 bug lived. Pins v8.45: a wake must not survive a background freeze and repaint its countdown when the app is reopened — both for a wake this device TAPPED (`wolSent`) and, crucially, for one it merely ADOPTED from the relay (`remoteWaking`, the AM5 logon task's wake — the variant actually hit). Uses Playwright's **clock API** to reproduce the Android freeze/thaw. Two traps it exists to avoid, both of which produced a green-but-worthless test on the first pass: for the **reap** scenarios assert on the countdown (`powerProgress`), not the status card; and jump time with `set_system_time`, **not** `fast_forward` (the latter also fires the thawed poll timer, which reaps the wake on its own — the test would pass even without the fix). ⚠️ v8.53 — that first trap was half a misreading: the card being "repainted to Vérification… while the countdown keeps ticking" was not only a fixture artefact, it was a **real defect** on adopted wakes (`setRechecking` guarded `wolSent` but not `remoteWaking`). `remote-wake-outlives-the-relay-waking-signal` now asserts on the card ON PURPOSE. It also has to **sample** across the ~2.5 s (`DOWN_RECHECK_MS`) contradiction window rather than snapshot once — a single late snapshot passes against the bug. ⚠️ v8.72 — `degraded-resume-does-not-paint-green-early` replays the 2026-08-03 IRL bug (green 29 s early, then stuck): the wake hold cached a bare `up`, and a resume pre-painted that cache through `setOnline()`, which also **ends the wake**. The scenario needs **no time travel** — the wake is live and must stay so; what it needs is a poll *after* the resume (the assertion that catches the second half: green that came to stay, not just early) and the ready-at-the-end positive control, without which "never go green" would pass. ⚠️ v8.77 — `late-adopted-wake-still-shows-a-timer` covers the structural window nothing else did: the relay advertises `waking` for 150 s while the ETA is ~80 s, so a PWA opened cold in that 70 s tail adopts a wake **older than the ETA**. `startCountdown` clamped the anchor to the ETA, which froze the label ("démarrage en cours sans timer", reported 2026-08-17). The assertion is that the label **moves** between two samples — a frozen widget reads as a hung app — with an early adopter as positive control, without which "the label moves" would pass on an app that ticks meaningless strings. ⚠️ The truncation of that longer label is **not** covered by `text-overflow-e2e.py` (it audits tile labels/subs, never `powerLabel`), and the obvious `scrollWidth > clientWidth` predicate is **inert** here: the label is not width-constrained, so a 432 px string in a 256 px viewport reports "ok" while overflowing the screen. Measure the bounding rect against the viewport instead. | ~85 s |
| `fallback-e2e.py` | Playwright on **`fallback.html`**, the manual-wake page — which had zero coverage until 2026-07-27 while becoming the family's real degraded path (v8.53 promotes it to a full-size call to action on ANY failed wake). Static page, so no network mocking. Pins: parameters rendered from the URL, the copyable PowerShell / `wakeonlan` commands filled with the user's OWN values, `?ip=` winning over the domain in those commands (its whole reason to exist is a DNS outage) with a malformed-IP control, click-to-copy actually reaching the clipboard, and its **failure** state being visible rather than silent. ⚠️ Two traps met while writing it: the Linux/macOS command sits in a collapsed `<details>`, so `inner_text` returns `""` and reads as an app bug — assert on `text_content`; and the test MAC must differ from the page's own placeholder, or "filled with the real value" cannot be told apart from "fell back to the example". Clipboard cases need a secure context (`http://127.0.0.1`), and self-skip on `file://`. | ~10 s |
| `layout-stability-e2e.py` | Render pins: **nothing below the tile may move** when a line appears. Reported by the user in 2026-07-28 and measured at 360 px — the wake progress bar shifted the page 10,5 px (and the power button under the thumb), promoting the manual-wake link 6,5 px, both at once 17 px. Asserts **absolute positions** of what sits below, so a shift reintroduced by another route (margin, display toggle, extra line) still fails; carries a positive control that the promotion still reads as an alarm, since "reserve space" could otherwise be passed by deleting the feature. | ~5 s |
| `tile-crossfade-e2e.py` | Render pins for the v8.58 tile text fade — measures **computed opacity over time**, not a resting state. Includes the anti-blink control: an identical repaint must be a no-op, or the tile would fade every 8 s in the most common state. | ~5 s |
| `screen-fade-e2e.py` | Render pins for the v8.59 `main ↔ settings` fade + toast timing. The reflow between the class add and remove is load-bearing: without it the fade silently no-ops while every `display` assertion stays green. | ~5 s |
| `text-overflow-e2e.py` | **Truncation audit** of every user-visible string: each tile label/sub at 256/280/300/320/360/384/412 px CSS, plus the toasts. Reported by Yann 2026-07-28 ("les sous-titres souvent coupés") and found at **320 px** — the width an Android phone reaches on the 'large' *display size* setting, which the earlier 360 px pins never covered. Asserts `scrollWidth > clientWidth` (the DOM text still reads fine, so nothing else notices) and, for toasts, more than two lines. Two traps met writing it: `getBoundingClientRect().height` includes padding, so dividing it by the line height reported 3 lines for a 4-word toast — measure against a one-line baseline in the same box; and a font-scale axis was **inert**, because all 32 font sizes in `index.html` are `px`, never `rem` (which is itself a finding: Android's text-size setting does nothing here — but the family uses the *display size* slider, which divides the CSS width instead, hence the 256/280 columns). Also pins that the <=300 px wrap does not move the power button, **with a positive control** (a deliberately 3-line sub must move it, or the pin measures nothing). | ~15 s |
| `version-footer-e2e.py` | Pins the version label the family SEES (`#footerVersion`) and the `version.js` parser behind it. Two layers: parser cases evaluated in the page (the update beat where the OLD and NEW caches coexist cannot be staged live), and the **rendered** footer over `http://` — a service worker needs a real origin, `file://` cannot register one. Exists because the footer had zero coverage: asked whether the version was visible anywhere, I grepped, answered "nowhere in the UI", and was wrong. The render layer immediately caught a real pre-existing bug the parser layer could not see — on a FIRST visit the cache does not exist yet when the page reads it, so the footer stayed `—` until the next launch. | ~10 s |
| `update-safety-e2e.py` | Pins what a service worker update must not break, on a real local server with `sw.js` republished: an idle page reloads by itself; a page with the settings open or a wake POST in transit reloads only afterwards; the footer names the version actually running (no ✓ while the next one installs); a failed side file does not block the update (tolerant install, on purpose), while a missing page or script the app needs to start does, on Chromium and WebKit (2026-12-30): the complete old version stays and still opens on a silent network. | ~50 s |
| `blank-start-e2e.py` | Every third-party request **hangs** (never answers): the three pages must still paint and run, load nothing from another origin, and use the two bundled fonts. Guards against the Google Fonts stylesheet that could keep the app white (2026-12-30) | nothing, own local server |
| `window-timezone-e2e.py` | The uptime window follows the home's clock on phones set to Paris, New York, Los Angeles and Kolkata, on Chromium and WebKit; the auto-wake label is in phone time and fits 320 px (2026-12-30) | ~15 s |
| `a11y-e2e.py` | Accessibility pins (v8.55): the power button announces its **visible** label (`aria-labelledby`, not a frozen `aria-label`), `prefers-reduced-motion` stops the two infinite animations **without losing their information**, and `:focus-visible` draws OUR ring — a pin that first passed against the unfixed code because Chromium draws its own. | ~5 s |
| `settings-field-states-e2e.py` | Render pins for the **state** of the settings fields (2026-09-07): a field the family cannot edit must not paint like one they can. `cfgWindow` had been correctly locked since v8 and the hint said so, but the sheet carried a `:disabled` rule for `.test-btn` and **none** for `.field input`. Measured on both engines BEFORE writing the fix: normal / disabled / readonly computed identical on Chromium *and* WebKit — never a per-engine default, so engine-sniffing would have found nothing. Pins the relay-owned window as `readonly` (not `disabled`: the value must stay selectable and in the accessibility tree), the token + test button as inert with no relay URL and live again on the keystroke that provides one, and an in-flight test surviving a re-render.  Since 2026-09-07 it also sweeps the settings screen at **256/280/300/320/360/412/1280 px** on both engines, with an armed positive control: the 16px bump made every field wider, and `text-overflow-e2e.py` audits tile labels and toasts — **never this screen** — so its green proved nothing about Android's *display size* range or desktop Chrome. Two traps met writing it: the distinctness rows first included `cursor`, which **passes against the unfixed code** (a disabled input gets a different UA cursor with no rule at all) and is invisible on the phones the family actually uses — assert on opacity/border/background only; and a missing selector or helper aborted the whole run before the second engine, so every row now degrades to a failure instead. | ~10 s |
| `reprovision-confirm-e2e.py` | Pins that a provisioning **link** cannot silently repoint an already configured app at another server (2026-09-27, security). Before the fix `?host=evil&relay=https://evil` rebuilt the stored config with no prompt, turning the home-screen icon into a Plex-login phishing page. Rows: first provisioning and same-server refresh stay **silent** (positive controls — a fix that prompted on every link would pass the security rows and ruin onboarding), a host or relay change **prompts**, refused keeps the stored server and still strips the params. Verified failing on the unfixed code (8 rows, both engines). Row L (2026-12-09, claude-security F1): a same-host link that changes only `?relay=` drops the stored token instead of carrying it to the new origin — verified failing on the unfixed code (2 rows), controls keep a link-supplied or bare-link token. Dialogs are answered through Playwright's `dialog` event. | ~10 s |
| `contrast-e2e.py` | **WCAG AA contrast** of every visible text node on `index` (up / down / unknown / no-network / settings), `fallback` (details open and closed) and `debug`, with the OS in light AND dark mode (2026-10-31). Composites alpha backgrounds and ancestor opacity, so a dimmed parent counts. Also asserts `color-scheme` contains `dark` — without it Chrome drew native controls light on the dark palette. Exempt by construction, as WCAG allows: disabled controls and server-dependent tiles while the server is off (click blocked); tile pictograms are graphics (3:1). Ported from `pock/tests/contrast.py`. Verified failing on the previous palette (16/16 views). | ~30 s |
| `mobile-text-shots.py` | Renders the tile's states at phone widths and pins card height + vertical centring across them, plus truncation. The suite that caught "…données m…" at 360 px. | ~10 s |
| `../relay/tests/` | `pytest` on the relay itself (heartbeat oracle, stale verdict, wake campaign, boot ETA to services-ready, target resolution + `TARGET_IP` fallback). Run: `cd relay && python3 -m pytest -q` (30 tests, ~2 s). The PWA suites mock the relay; these pin the thing being mocked. | ~2 s |
| `screenshots/` | E2E output, gitignored. | — |

> **Where the runtime actually goes** (measured 2026-07-29 with `PWA_TIMING=1`,
> after two confident wrong guesses — browser launch is 0.15 s, not a
> bottleneck, and there is no hidden cost outside the scenarios). Per engine:
> 108 s of fixed sample waits across 27 scenarios, 28 s of browser/context/goto
> overhead, 51 s for the four special runners (resume ×2, clockjump, watchdog)
> — ~187 s, against a 190 s wall clock. **The time IS the waiting**, and that
> waiting encodes real timing properties (`DOWN_RECHECK_MS`, the 3-miss relay
> debounce, `CHECK_WATCHDOG_MS`): shortening it would weaken what the scenarios
> prove. What was free to remove is the engines queueing behind each other,
> hence the fan-out. Going below ~190 s means running SCENARIOS concurrently,
> which needs `collect_results()` restructured so every scenario is launched
> before any assertion reads it — not attempted, and not worth it until the
> suite grows.

> ⚠️ **WebKit and route interception (2026-07-27).** Playwright's WebKit drops
> route interception for *some* requests: the first `/status` is served by the
> handler, a later one escapes to the real network and dies on DNS. The app then
> gets a genuine transport failure and correctly commits red — so the scenario
> goes red while the code behaved perfectly. Three scenarios had been failing
> for that reason alone (`opaque-fallback-shows-unknown-not-green`,
> `relay-single-miss-debounced-no-warn`, `transient-relay-false-down-no-red`),
> long enough that WebKit's whole verdict had become background noise. The
> danger is not the noise but what it hides: on those runs WebKit is not testing
> what the scenario claims, and the family does use iOS. `_watch_interception`
> now detects a mock host reaching the real network and reports those scenarios
> as **`SKIP-ENV`**, so the remaining FAILs stay meaningful. ⚠️ **A mocked
> failure is not lost interception** (fixed 2026-07-28 while adding the offline
> scenarios): `route.abort()` also raises `requestfailed`, so every scenario
> that simulates a dead leg looked like a harness failure — and since that
> downgrades a FAIL to `SKIP-ENV`, a REAL regression in those scenarios was
> being swallowed. The handlers now record the URLs they abort ON PURPOSE, and
> the watcher ignores them. `ctx.route` instead
> of `page.route` was tried and does **not** fix it; a real fix needs a local
> HTTPS mock server (the PWA's `validRelay` refuses plain http), which is worth
> doing the day WebKit coverage of those three paths actually matters.

> **The wake paths went untested in a browser until 2026-07-14** — which is exactly
> why two bugs shipped there. If you touch `sendWol()`, the countdown, `setOffline()`
> or `setRechecking()`, `wake-e2e.py` is the layer that has to stay green.

## The v8 model (what's under test)

v4→v7 accumulated a *ladder* of cold-radio defences (retry chain, two
fail-streaks, all-timeout HOLD, adaptive tick) all fighting one root cause: a
5 s status timeout was too tight against a cold mobile radio (~3 s to warm) +
TLS handshake, so the fetch timed out and the code cascaded — up to ~33 s of
orange "Vérification…/reconnexion…" on reopen (the IRL "PWA en background,
réouverture → check orange 30 s ou plus").

v8 deletes the pile. `checkStatus()` fires `probe()`, which resolves EXACTLY
ONCE to `{up, relayReachable}` and never rejects: one relay `/status` fetch
(`PROBE_TIMEOUT_MS`, generous so the radio warms inside the attempt) and, on
its failure, one direct-home fallback (`HOME_FALLBACK_TIMEOUT_MS`). No retry,
no hold, no streak. A `probeGen` counter drops a stale in-flight probe that
resolves after a resume (the Android suspend-mid-fetch race). Worst case =
PROBE + HOME ≈ 13 s and only on a genuine relay+home outage; the common reopen
settles in <3 s.

> ⚠️ **`PWA_BASE` defaults to the WORKING TREE** (`file://` on this checkout),
> so both E2E suites are a *pre*-merge gate. This was flipped on 2026-07-19: the
> old default was the deployed app, and a green run proved nothing about
> uncommitted changes (it bit us on 2026-07-18 — new scenarios "passed" against
> the live v8.47, then again with a deterministic v8.49 regression read as
> "pre-existing flaky"). To gate the live deploy *after* a merge, opt in
> explicitly: `PWA_BASE=deployed python3 tests/…` (or any explicit URL).

## CI

`.github/workflows/browser-tests.yml` runs every file of this directory on each
pull request and on `main` (since 2026-11-12; before that nothing but a person
ran them). It reports, it does not block. The four long suites get one runner
each, the short ones share one; `fallback-e2e.py` is served over
`http://127.0.0.1` there so its clipboard rows run, and a `SKIP` line fails the
job — on a runner every precondition is provided, so a skip is a hole. Measured
on the trial run: 15 suites green, `wake-e2e.py` green 3 passes out of 3 at
~157 s (about twice the workstation). A suite added here is picked up by its
file name; nothing to declare.

## When to use which

- **State-machine sim** — change app.js timing logic, run in <1 s, get a
  verdict on every scenario. It also asserts the headline property: the orange
  card is never held longer than `max_orange_s` (one PROBE+HOME). The
  `contrast` check confirms `OldCascade` does measurably worse on the
  cold-radio scenarios, so they genuinely exercise the fix. This is where the
  v8 design was iterated before touching any JS.

- **Real-browser E2E** — drives the actual `app.js` through real fetch +
  timer + visibilitychange paths in Chromium. Catches anything the sim misses
  (real fetch rejection, CSS rendering, DOM mounting, real `visibilitychange`
  semantics). The E2E is the source of truth; the sim is a fast first line.

Both should pass before claiming a UX timing fix works. Neither models a real
mobile radio — validate on a real Android device over 4G/WG before closing a
cold-radio change.

## Run

> **Before any browser suite: nothing to remember.** Every Playwright suite calls
> `browser_guard.ensure()` on import. It is a no-op (one `ldd`, a few ms) when the
> engines are healthy, and it is idempotent -- repeated calls in one process cost
> nothing. When the system libraries are gone (browser binaries survive a container
> recreate, their `.so` files do not), the suite stops immediately with the command
> to run instead of dying mid-way in loader noise. Set `BROWSER_ENSURE_CMD` to a
> command that installs the deps and the guard will run it, then **re-verify** --
> it never reports "repaired" on the strength of an exit code alone.
>
> `python3 tests/browser-guard-selftest.py` pins that behaviour, positive control
> included (a repair command that fixes nothing must still fail).


State machine sim — no setup, no network, just Python 3.12+:

```bash
python3 tests/state-machine-sim.py
# expect: V8App: all scenarios PASS  /  Contrast: confirmed
#         Button honesty: confirmed  /  Card honesty: confirmed
```

Real-browser E2E — needs Playwright + a browser:

```bash
python3 -m pip install --user playwright
python3 -m playwright install chromium
# Validate the WORKING TREE before merge (the default; flat HTML/JS → file:// works):
python3 tests/cold-radio-e2e.py
# Or the live deploy (post-merge gate): PWA_BASE=deployed python3 tests/cold-radio-e2e.py
# expect: [chromium] ALL PASS (29 scenarios)  /  ALL ENGINES PASS
```

⚠️ `PWA_BASE` is **not** shared vocabulary: `cold-radio-e2e.py` takes the page
URL, while `fallback-e2e.py` treats anything not ending in `.html` as a base
directory and appends `fallback.html` — pointing it at `index.html` runs the
whole suite against the wrong page and reports a wall of failures that say
nothing. Run `fallback-e2e.py` with no `PWA_BASE` (it defaults to the local
file), or with a directory URL.

The render + a11y pins take no `PWA_BASE` — they always read the working tree:

```bash
for t in layout-stability tile-crossfade screen-fade a11y; do
  python3 tests/$t-e2e.py || echo "FAILED: $t"
done
python3 tests/mobile-text-shots.py
python3 tests/fallback-e2e.py
python3 tests/flaky-net-sim.py   # latency-only tape (PWA_ENGINES=chromium,webkit OK); LATENCIES=9.5,0.3 RUN_S=45 to explore
( cd relay && python3 -m pytest -q )
```

### Engines (cross-browser — Chromium + WebKit/iOS)

The suite runs every scenario on each engine in `PWA_ENGINES`
(default `chromium,webkit`):

- **chromium** — the Blink baseline = Chrome desktop / Android Chrome.
- **webkit** — Playwright's WebKit is the same WebCore/JSCore engine Safari
  ships, so it's the **best headless approximation of iOS Safari** short of a
  real iPhone (catches `:has()`, `100dvh`, `env(safe-area-inset-*)`, WebKit CSS
  quirks). It is **not** a real device — a physical iPhone over 4G/WG stays the
  gold standard, this is the fast first line.

An engine whose browser can't launch (binary or system libs missing) is
**SKIPPED with a note**, never a hard failure — so the Chromium gate still
works on a host without the WebKit deps. WebKit needs a heavy lib stack
(`libgtk-4`, `libgstreamer`, `libwoff2dec`, `libenchant`, …) that requires root:

```bash
# On a root-capable host (NOT the code-server sandbox, which has no sudo):
python3 -m playwright install --with-deps webkit
# Then both engines run from a plain invocation. To run one only:
PWA_ENGINES=chromium python3 tests/cold-radio-e2e.py
PWA_ENGINES=webkit   python3 tests/cold-radio-e2e.py
```

> The code-server sandbox gets the WebKit deps **on demand** (same flow as
> Chromium): if the lane SKIPs after a container recreate, run
> `ssh omv-deploy setup-codeserver-browser` once — it installs the Chromium +
> WebKit system libs via a pinned root exec (route documented in the private
> knowledge-base repo, `code-server/README.md` § Playwright). Both engines run
> there since 2026-07-19; a missing install only degrades WebKit to SKIP —
> Chromium is never affected.
> Engine coverage caveat: this exercises WebCore/JSC, **not** iOS PWA
> OS-level quirks (standalone cookie jar, popup activation, background
> freeze) — those still need a physical iPhone.

## What the E2E actually does

For each scenario:

1. Opens the PWA at `…/?host=test.example.com&relay=https://r.example.com&…`
2. Installs a `page.route()` handler that intercepts requests by parsed URL
   host (`urlparse(url).netloc`, NOT substring — see Gotchas) and plays a
   scripted relay `/status` + direct-home outcome sequence.
3. For resume scenarios, fakes background→foreground via
   `Object.defineProperty(document, 'hidden', …)` + an optional event.
4. Polls DOM state at fixed offsets, captures the transition timeline, and
   checks the expected paints (green / red / warn) and the WoL-button state.

## Gotchas (learned the hard way)

- **Don't substring-match URLs in `page.route()` handlers.** The PWA config
  URL contains the test host as a query param (`?host=test.example.com`), so
  `'test.example.com' in url` also matches the navigation URL itself. Use
  `urlparse(url).netloc` for host equality + path matching.

- **Vite SPA needs HTTP not file://** for `/assets/*` resolution. This PWA is
  flat HTML/JS and works fine via `file://`; dash-pat (Vite) needs a loopback
  http.server.

- **`route.abort()` rejects the fetch INSTANTLY**, while the real PWA timeout
  is `PROBE_TIMEOUT_MS` (8 s, relay, warm) / `COLD_PROBE_TIMEOUT_MS` (15 s,
  relay, cold — v8.77) / `HOME_FALLBACK_TIMEOUT_MS` (5 s, home).
  For failure paths this is fine — app.js's fallback runs identically whether
  the fetch was rejected or timed out. The *timing bounds* (orange ≤ 13 s) are
  the sim's job; the E2E checks the transitions.

  **The one thing `abort()` cannot express** is a relay that answers *slowly*
  rather than not at all — precisely the IRL failure of 2026-08-21 (two probes
  killed at ~8 s by our own budget, the same connection then served in 274 ms).
  That needs the response to actually arrive, late: the `slow-up` plan verdict
  sleeps `COLD_SETUP_S` (9.5 s, deliberately between the warm and cold budgets)
  and then fulfils. Scenario
  `cold-connection-slow-handshake-still-verdicts` — verified failing against
  pre-v8.77 app.js with the exact user-visible symptom (`Statut inconnu`).

- **visibilitychange spoofing** has a stable cross-browser pattern: override
  `document.hidden` AND `document.visibilityState` via
  `Object.defineProperty(…, configurable: true)`, then dispatch the event.

## Adding scenarios

- **state-machine sim** — append a `Scenario(...)` to `SCENARIOS`. Specify
  `relay_outcomes` and `home_outcomes` as lists of `FetchOutcome(latency, ok,
  up, answered)` in call order; the tape repeats its LAST entry once exhausted
  (so a "relay down" tape stays down for both apps regardless of how many
  fetches each makes). `latency=None` = timeout. Set `max_orange_s` to bound
  the orange card, `is_contrast=True` to assert `OldCascade` does worse.

- **E2E** — add a `run_scenario(...)` / `run_resume_scenario(...)` call in
  `main()` with `relay_plan` / `home_plan` lambdas over the 1-indexed call
  number returning `'up'|'down'|'degraded'|'fail'` (relay) or `'ok'|'fail'`
  (home), plus the `sample_delays_s` capture offsets and a verdict tuple.
