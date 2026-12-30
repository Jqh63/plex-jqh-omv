# CLAUDE.md — plex-jqh-omv

> Read first by any AI tool working in this repo. Kept short by design —
> the scope is small (~600 lines, PWA with extracted JS modules).

## Context

Public-facing PWA for Wake-on-LAN and status monitoring of a media
server. Pure HTML / JS / CSS, served by GitHub Pages. The repo is
**public**.

The project backs a personal use case (the author's home Plex / OMV
setup) but the code itself is **generic**: MAC, host, port and apps
are passed via URL parameters or the settings UI, never hardcoded.
Anyone can fork and configure their own instance.

The end-user UI is in **French** (the author's family is French — see
`<html lang="fr">`, button labels, toasts). Keep user-facing strings
in French; everything else (commits, PRs, docs, code comments) in
English.

The **roadmap, decisions and broader homelab context** for this PWA
live in the author's **private `knowledge-base` repo**. Don't duplicate
roadmap items here — link or summarize when needed, but the source of
truth is private.

The PWA used to depend on `depicus.com` (3rd-party WoL relay, served
via iframe). Since v3.0 (2026-05-24) the dependency is replaced by a
self-hosted relay (FastAPI + Caddy on a small always-free VM). The
relay's source lives **alongside the PWA in this repo** under
[`relay/`](relay/) — see *Scope* below. The PWA does a `fetch POST`
to the relay's `/wol` endpoint with proper success/failure feedback
(the previous `no-cors` iframe was a black box).

## Non-negotiable rules

1. **No personal data in code or commits.** No real MAC address, no
   real host, no LAN IP, no real DuckDNS domain. Always use
   placeholders like `AABBCCDDEEFF` / `myserver.example.com`. Real
   values live only in the shared URL and the user's localStorage.
2. **No force-push.** Ever.
3. **Noreply git identity** configured locally:
   `Jqh63 <12471916+Jqh63@users.noreply.github.com>`. Never expose a
   personal email in a commit.
4. **No secrets** (tokens, API keys, passwords) in code — by design
   the project doesn't need any. If a feature would require one, that
   feature is out of scope (see *Scope* below).
5. **Don't modify `CLAUDE.md` without an explicit request.** Same for
   any future `decisions/` or `BACKLOG.md` if they appear. Improving
   project doc on your own initiative is out of scope — propose, then
   wait for go.

## Workflow

- Every change goes through a **short-lived branch + PR** — no direct
  pushes to `main`.
- Branch format: `<type>/<short-subject>` — types match commit types:
  `feat`, `fix`, `docs`, `chore`, `refactor`, `security`.
- Commits are **Conventional Commits in English, imperative mood**:
  `type: short description` (no scope — the repo is single-project).
  End-user-facing strings inside the code stay in French; this rule
  is about commit messages, PR titles/bodies and docs.
- Open PRs with `gh pr create -R Jqh63/plex-jqh-omv`. Merge via the
  GitHub UI or `gh pr merge <num> -R Jqh63/plex-jqh-omv --merge
  --delete-branch` (preserve commit history, do not squash).
- **`-R Jqh63/<repo>` on EVERY `gh pr` / `gh issue` command, no
  exception** — including right after a `cd`. The agent sandbox shares
  a working directory across four checkouts and the cwd of a shell call
  does not reliably persist, so without `-R` the repo is resolved from
  whatever directory is current. PR numbers overlap across the repos,
  which makes the mistake silent and destructive: on 2026-07-18 a
  `gh pr merge 137` meant for this repo targeted `knowledge-base#137`,
  an unrelated PR.

## Before committing

Quick local checks before every commit:

- `git status` — confirm only the intended files are staged
- `git diff --cached` — read the actual staged changes
- `grep -E '(sk-|ghp_|Bearer |password\s*=)' <changed-files>` — last
  line of defense against secrets in this public repo
- Verify the commit message follows Conventional Commits (English,
  imperative, no trailing period)

If something looks off (unexpected file, suspicious-looking string,
unclear scope), stop and surface it before pushing.

## Editing discipline

- **Atomicity** — 1 commit = 1 logical change. Don't bundle a fix
  with an unrelated refactor. Open separate PRs.
- **Targeted edits** — prefer `Edit` on the precise location over
  full-file rewrites. Don't re-read files \"to understand the
  context\" beyond what the task actually needs.
- **Don't auto-fix unrelated issues.** If you spot a problem outside
  the current task (a typo in a comment, a missing aria-label, an
  outdated link), don't silently fix it on the side. Surface it,
  propose an action (issue, follow-up PR, leave it), and let the
  author decide. Keeps PRs focused and reviewable.
- **No speculative features.** Don't add error handling, validation
  or abstractions for cases that can't happen. The code is small
  enough that explicit beats clever.

## Versioning and propagation

The service worker (`sw.js`) caches the app. **Bump the `CACHE` name in the same
PR as any change to a served file** — without it the browser keeps serving the
old assets to installed users.

```js
var CACHE = 'plex-jqh-omv-v8-2026-07-29a';
//                         ^^  ^^^^^^^^^^^
//                         |   date of the deploy, + a letter for a second
//                         |   deploy the same day (a, b, c…)
//                         generation of the architecture
```

- **The date is what you bump**, every time. Nothing to guess: today's date,
  plus the next letter if you already shipped today. A footer still showing
  yesterday tells you at a glance that a device has not taken the new code —
  which a minor number never could.
- **The generation (`v8`) moves only on a deep rewrite backed by an ADR**
  (v7 → v8 = the single-probe model). It is the "something major changed"
  signal, and it is visible on every family phone. A fix, a test or a UI tweak
  — however important — does not touch it.
- `sw.js` stays the **only** marker to edit. The app footer, the debug page and
  `fallback.html` all derive their label from the cache name at runtime through
  the shared parser in `version.js`, so there is no second marker to sync.
  Pinned by `tests/version-footer-e2e.py` (parser cases + the rendered footer
  over http, since a service worker needs a real origin).
- **Marks next to the version** (2026-11-07, same rule as pock and dash-pat):
  **✓** = latest published (`sw.js` re-read `no-store` on open, on return to
  the app and every 5 min; no verdict ⇒ no ✓), **⟳** = a newer one is
  published (the SW reloads on its own; **a tap on ⟳ reloads now**), **✦** =
  this device took a new version < 24 h ago. A tap on ✓ or ✦ shows its detail;
  nothing else is visible (family phones).
  ⚠️ `sw.js` must **never** be served from or written to the SW cache — the
  fetch handler returns early for it. Otherwise the miss-refill caches it on
  the first check and ✓ shows after a deploy (pock#68). Pinned by layer F of
  `tests/version-footer-e2e.py` (real server, `sw.js` rewritten mid-flight).

> **Why not a rising minor** (the pre-2026-07-29 `vX.Y`). It did two
> incompatible jobs: cache-buster, which must change on *every* deploy, and
> milestone label. The first inflated the second into noise — `v8.53 … v8.66`,
> three bumps in one day, none of them saying what changed. What a change means
> lives in prose (`plex/pwa-wol.md` in knowledge-base, the BACKLOG, the commit
> message), never in a number. Legacy `vX.Y` labels in code comments are
> **frozen, not renamed**: several are cross-referenced by ADRs. New notes are
> dated (`// 2026-07-29 — …`).

No staging environment — `main` is production via GitHub Pages. Test
on the public URL after merge.

The e2e suites test the **working tree** by default (`file://` on this
checkout). To gate the live deploy after a merge: `PWA_BASE=deployed
python3 tests/cold-radio-e2e.py` (or any explicit URL). The default used
to be the deployed site — a deterministic v8.49 regression read as a
"pre-existing flaky" for exactly that reason (2026-07-19), hence the
flip.

## Architecture traps to avoid

Three constraints were learned the hard way and the fix lives in the
code. Don't undo them without re-bisecting:

- **Robust PWA auto-update needs a layered defence — no single trigger
  is reliable on Android standalone.** Required pieces:
  1. `register('sw.js', { updateViaCache: 'none' })` — without it the
     browser may serve a stale `sw.js` from its HTTP cache for up to
     24h, blocking the whole update chain.
  2. `reg.update()` after `register()` — explicit check at page load.
  3. `window 'focus'` listener — Chrome desktop, sometimes Android.
  4. `document 'visibilitychange'` listener — most reliable trigger
     on Android PWA standalone (foreground return from app switcher
     often doesn't fire `focus` but always fires `visibilitychange`).
  5. 5-minute `setInterval` safety net — catches PWAs left open for
     hours without any event firing.

  Plus the usual `skipWaiting` + `clients.claim` + `controllerchange
  → reload` on the consumer side. Those only fire *after* the browser
  has actually detected a new SW — they don't trigger the detection.

- **SW install has two non-obvious requirements stacked:**
  1. **A missing file blocks the install only if the app needs it to
     start** (`ESSENTIAL` in `sw.js`: the page and the scripts
     `index.html` loads). The previous complete version then stays in
     control until the next update check. Every other file (icons, fonts,
     side pages) stays optional. Neither extreme works: `cache.addAll`
     lets a missing icon block the update, and tolerating every file
     replaced a complete cache with a partial one, so the next opening on
     a silent network stayed on the splash logo (2026-12-30). A script
     added to `index.html` goes into `ESSENTIAL` too. Pinned by
     `tests/update-safety-e2e.py`.
  2. Plain `c.add(url)` routes the asset fetch through the browser HTTP
     cache, which can hand back a stale older copy and silently precache
     it into the brand-new CACHE — defeating the whole point of the
     bump (observed v2.25 → v2.26: SW activated as v2.26 but served
     v2.25 indefinitely). Wrap each URL in `new Request(url, { cache:
     'reload' })` to force a fresh network read at precache time.

  Note: any client running a SW version that lacks the layered
  detection or the tolerant install will still need one manual
  refresh to cross over. The fixes are forward-acting only.

- **A diagnostic instrument is judged on three axes, at design time —
  not just on what it records.** The paint journal (`logPaint` /
  `debug.html`) and the relay's served-verdict log exist to be read by
  someone reconstructing a chronology, usually days later and often on a
  phone. So each of them must be:
  1. **bounded** — size (the journal is a hard 40-entry ring) *and*
     retention (journald on the VM, watched by `log-footprint`);
  2. **readable over time** — an entry from Tuesday must not render like
     one from this morning. ⚠️ The relay logs in **UTC** while the PWA
     renders local time; correlating the two ends without noticing that
     has already inverted a diagnosis;
  3. **provably alive** — a silent instrument and a dead one look alike.

  ⚠️ **The trigger is a change to EFFECTIVE retention**, not to size:
  widening a ring, collapsing entries, lengthening a cycle. Collapsing
  the journal on the *shape* of a detail (2026-07-30) let 40 slots cover
  days instead of an hour at identical cost — and instantly made the
  date-less `hh:mm:ss` render wrong, a defect no size metric would ever
  surface. Re-check axes 2 and 3 in the same PR.

## Intentionally limited scope

- **No JS framework, no build step, no `package.json`.** Single HTML
  file = maximum portability and easy visual audit.
- **No tracking, no cookies.**
- **One co-located backend, by exception: the WoL relay** (under
  [`relay/`](relay/)). It is the only server-side component the PWA
  strictly depends on, and the wire contract between the two is
  small and stable enough that they evolve together. **No applicative
  coupling beyond the HTTP contract** — the runtime contract is
  `POST /wol` + `GET /status` (since v7.0 the status path is the relay
  oracle; `GET /health` / `/health/deep` are only hit by the settings
  "Tester le relais" button). A relay that answers `/status` with a
  degraded verdict (e.g. 503 when `STATUS_TARGET_URL` is unset) must not
  cost the PWA its wake button: app.js treats an *answered* `/status`
  failure as "relay alive, oracle degraded" and keeps WoL enabled, vs. a
  *transport* failure which marks the relay unreachable. The relay must
  keep working without assuming anything about the caller. **Any other
  future backend stays in its own repo** — this exception is not a
  precedent.

## Claude Code tooling (.claude/)

No skills in this repo (removed 2026-08-02 — see the `knowledge-base` ADR
`2026-08-02-suppression-skills-knowledge-base`: they restated doctrine already
in context and had drifted; this section itself still claimed a "visible version
marker" that § *Versioning and propagation* had ruled out). The three gestures
they carried:

- **Release a PWA version** → § *Versioning and propagation* above. `sw.js` is
  the only marker to edit.
- **Run the tests** → `tests/README.md` is the authority (suites, engines,
  traps). Layer 1 `python3 tests/state-machine-sim.py`, layer 2
  `python3 tests/cold-radio-e2e.py` (both engines = the merge gate; a PARTIAL
  banner prints when you forget one). ⚠️ `PWA_BASE` is not shared vocabulary:
  `cold-radio-e2e.py` wants a **page** URL, `fallback-e2e.py` wants the
  **directory**.
- **Deploy the WoL relay** → `relay/README.md` § *GitOps deploy channel*:
  merge first, then `bash relay/scripts/deploy.sh`, then
  `ssh wol-relay-deploy status` / `health`.

## When in doubt

Ask the author rather than guessing. The repo is small and context
is rarely ambiguous — but when it is, one question beats a commit
that has to be reverted.
