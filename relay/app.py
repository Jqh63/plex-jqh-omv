"""
HTTP→UDP relay for Wake-on-LAN, deployed on a free-tier GCP e2-micro
in us-east1. Browsers can't open raw UDP sockets, so the PWA POSTs
here and this process fans out the magic packet.

Security model (defense in depth):
- Shared X-Token header (anti-scan)
- MAC allowlist (a leaked token can only wake the listed MAC)
- TARGET_HOST resolved server-side (clients cannot redirect packets
  to arbitrary hosts)
- Sliding-window rate limit per source IP: every /wol call (applied before
  any other check), and on /status the REJECTED attempts only — an
  authenticated poll every ~8 s must never be throttled, several family
  devices sharing one NAT egress IP
- Audit log of every /wol attempt (status + client IP, never token or
  MAC) — visible via `journalctl -u wol-relay`
- CORS restricted to the GitHub Pages origin
- Runs as a non-privileged systemd user, ProtectSystem=strict

Cf. relay/README.md for the full deploy / hardening procedure.
"""
import asyncio
import hashlib
import hmac
import logging
import os
import re
import socket
import threading
import time
from collections import defaultdict, deque
from dataclasses import dataclass
from datetime import datetime
from zoneinfo import ZoneInfo

import httpx
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

ALLOWED_MAC = os.environ["ALLOWED_MAC"].lower()
SHARED_TOKEN = os.environ["WOL_TOKEN"]
TARGET_HOST = os.environ["TARGET_HOST"]
TARGET_PORT = int(os.environ.get("TARGET_PORT", "9"))
# Static last-resort address for TARGET_HOST, used ONLY when DNS resolution
# fails. The target is reached by name through a dynamic-DNS provider, so a
# provider outage — not a home outage — used to make every wake fail with
# 502 dns_resolution_failed while the magic packet would have been perfectly
# deliverable. That failure mode is worth removing rather than documenting:
# it strands the family on a working home.
#
# Safe against the "clients cannot redirect packets" property: this is an
# operator-set env var, never client input, and it is consulted only after
# the DNS path has already failed. Leave unset on a link whose public
# address is not stable — a wrong static IP would silently fan packets at a
# stranger's network. See relay/README.md § Static-IP fallback.
TARGET_IP = os.environ.get("TARGET_IP", "").strip()
_IPV4_RE = re.compile(r"^(\d{1,3}\.){3}\d{1,3}$")
if TARGET_IP and not _IPV4_RE.match(TARGET_IP):
    raise RuntimeError(f"TARGET_IP malformed (want a dotted IPv4): {TARGET_IP!r}")

# Status oracle (v7.0). The relay also answers "is the home server up?" so
# the PWA needs only a single fetch (vs. v6.0's 2 concurrent probes). When
# STATUS_TARGET_URL is unset, /status returns 503 — the PWA fallback path
# (direct HEAD to the home host) keeps up/down detection working.
# Cf. ADR `2026-05-27-pwa-plex-jqh-omv-relay-as-oracle`.
STATUS_TARGET_URL = os.environ.get("STATUS_TARGET_URL")
# Two timeouts because the first poll after long idle (hours) needs more
# budget than warm polls: the persistent httpx client's TLS session dies
# past kernel keepalive (~minutes), and the next /status request must
# re-handshake — typically 1-2 s GCP-to-home cold. A flat 1.5 s left this
# path failing as a false-negative "down" on PWA reopen after a long
# background spell (incident 2026-05-30, ~9 h gap → first attempt timed
# out, retry too tight to recover within the warmed socket window).
#
#   FIRST: 3.0 s — fits a full TLS handshake + HEAD response on a cold
#   socket, while still falling short of the PWA's 5 s STATUS_FETCH_TIMEOUT_MS.
#
#   RETRY: 1.5 s — once a connection is up, polls are ~50-150 ms (RTT to
#   home), so 1.5 s is 10× headroom. Keeps the "home off" verdict snappy
#   (~4.5 s worst case = FIRST + RETRY) rather than 6 s with a flat 3 s.
#
# Override either via env var on links with unusual latencies.
#
# 2026-07-14 — RETRY raised 1.5 s → 4.0 s, on measurement. The comment above assumed the
# retry runs "once a connection is up" (~50-150 ms). That assumption is FALSE here: the
# instrumentation shows attempt=1 failing on nearly every poll (the pooled HTTP/2
# connection to the home dies between polls), so the retry is precisely the attempt that
# must pay a FULL cold handshake — measured at 3.37 s. It was being given 1.5 s. It could
# not succeed, and the relay then declared the home OFF to the whole family. Total worst
# case is now 3.0 + 4.0 = 7 s, still inside the PWA's 8 s probe budget (PROBE_TIMEOUT_MS),
# which is the real constraint on this path.
STATUS_POLL_FIRST_TIMEOUT_S = float(os.environ.get("STATUS_POLL_FIRST_TIMEOUT_S", "3.0"))
STATUS_POLL_RETRY_TIMEOUT_S = float(os.environ.get("STATUS_POLL_RETRY_TIMEOUT_S", "4.0"))
STATUS_CACHE_FRESH_S = int(os.environ.get("STATUS_CACHE_FRESH_S", "5"))
STATUS_CACHE_STALE_S = int(os.environ.get("STATUS_CACHE_STALE_S", "60"))

# Keepalive poll — REMOVED (2026-07-18, KB ADR 2026-07-16 step 4). Its only job was
# to keep the relay→home pull leg warm; with the heartbeat as the primary /status
# source that leg is out of the nominal path, and the loop's raison d'être — plus the
# autoshutdown risk it carried (an inbound 443 connection counts as activity for the
# home's autoshutdown plugin, `sport=443` in its `ss` match) — went with it. If a
# periodic relay→home poller is ever reintroduced, it MUST be gated on the home's
# uptime window again (see _in_uptime_window) or the home will never auto-shut-down.

# Confirm-before-DOWN (2026-07-14) — the real fix, after two wrong ones.
#
# The relay→home leg is simply UNRELIABLE: the instrumentation shows attempt=1 failing
# on essentially every poll (the pooled HTTP/2 connection dies between polls, 30 s
# apart) and attempt=2 paying a fresh ~3.4 s handshake. Chasing that with bigger budgets
# and a keepalive was treating the symptom — some polls will fail, always, and no timeout
# makes a flaky leg reliable.
#
# The actual defect is that ONE failed poll was enough for the relay to declare the home
# OFF — to every PWA in the house, on a home that is running fine. The PWA has never been
# that naive: it demands DOWN_CONFIRM consecutive agreeing verdicts before it commits a
# red. The relay, which is the ORACLE the whole family trusts, had no such guard.
#
# So: an UP verdict commits instantly (optimistic — a home that answers IS up), while a
# DOWN needs STATUS_DOWN_CONFIRM_POLLS consecutive failures before it is believed. Until
# then the last known UP keeps being served. A genuinely-off home simply takes one extra
# poll to be reported — nothing depends on that latency (the nightly shutdown is not a
# race), whereas a false "éteint" is seen by everyone.
STATUS_DOWN_CONFIRM_POLLS = int(os.environ.get("STATUS_DOWN_CONFIRM_POLLS", "2"))
# The home's local timezone — the uptime window is expressed in it, and this VM is UTC.
KEEPALIVE_TZ = os.environ.get("KEEPALIVE_TZ", "Europe/Paris")
_consecutive_poll_failures: int = 0

# Wake-in-progress signal (shared wake-state). After a /wol POST, /status
# advertises `waking: true` for this long while the home is still down, so ANY
# open PWA — not just the device that fired the wake — can show the boot
# countdown. Cleared implicitly once the home answers (an `up` verdict wins).
# Sized a bit above a typical J5005 cold boot (~80 s) plus slack.
WAKE_SIGNAL_TTL_S = int(os.environ.get("WAKE_SIGNAL_TTL_S", "150"))
# Wake-FAILED signal, the mirror of the one above (2026-07-29). Set when a
# campaign runs its full course — bursts plus the grace period up to
# WAKE_SIGNAL_TTL_S — without the home ever answering. Advertised on /status so
# EVERY open PWA agrees that the last attempt failed, instead of each device
# guessing from its own client-side timeout (which only the device that tapped
# ever ran, 5 min after the fact). Cleared by a new /wol and by the home coming
# up. The TTL bounds the claim: past it, "the last wake failed" is no longer
# news about now, the home is simply off.
WAKE_FAIL_SIGNAL_TTL_S = int(os.environ.get("WAKE_FAIL_SIGNAL_TTL_S", "600"))
# How long after arming a campaign we wait before calling it failed. Defaults to
# WAKE_SIGNAL_TTL_S so the two are coherent by construction: the instant the
# relay stops advertising "it's coming up" is the instant it may say "it didn't".
# Separate knob because the test suite runs campaigns on a ~0.2 s scale and
# cannot wait out the production value — while WAKE_SIGNAL_TTL_S itself is
# load-bearing elsewhere (the /wol anchor reset) and must keep its real value.
WAKE_FAIL_GRACE_S = float(os.environ.get("WAKE_FAIL_GRACE_S", str(WAKE_SIGNAL_TTL_S)))
_wake_failed_at: float = 0.0
# Shared boot-ETA (multi-device timer sync). The relay measures the wall-clock
# from a /wol to the next observed "up" flip and keeps a small ring of the last
# few, serving their median as `eta_s` in every /status. Every open PWA seeds its
# wake countdown from that single value, so the timer is identical across devices
# instead of each running its own local boot-history median. In-memory (ephemeral
# on relay restart → falls back to ETA_FALLBACK_S until a few wakes reconverge),
# mirroring the PWA's own client-side history bounds.
BOOT_MIN_MS = 10_000
BOOT_MAX_MS = 300_000
BOOT_HISTORY_MAX = 10
ETA_FALLBACK_S = int(os.environ.get("ETA_FALLBACK_S", "80"))
# A boot sample is only trusted when the up-flip was observed by tight polling
# (an open PWA polls /status every ~8 s). Wider gap ⇒ the flip timestamp mostly
# measures how long the relay went unpolled, not the boot — drop the sample.
BOOT_SAMPLE_MAX_POLL_GAP_S = int(os.environ.get("BOOT_SAMPLE_MAX_POLL_GAP_S", "30"))
_boot_history: deque = deque(maxlen=BOOT_HISTORY_MAX)
# True from a /wol until the next "up" flip consumes it for a boot measurement,
# so a steady-state up (no wake) is never mis-recorded as a boot.
_wake_pending: bool = False

# Usage-log dedupe window: a given client-id's /status poll is logged at most
# once per this interval, turning the 8 s self-healing poll of every open PWA
# into a coarse "PWA was open around time T on device X" signal without flooding
# journalctl. In-memory, bounded like the rate limiter.
USAGE_LOG_DEDUPE_S = int(os.environ.get("USAGE_LOG_DEDUPE_S", "600"))

# Optional scheduled-uptime window, e.g. "13h50-00h10" (also accepts
# "13:50-00:10"; may wrap past midnight). When set, it's echoed verbatim in
# every /status response as "window" and the PWA adopts it automatically —
# the relay acts as the admin-controlled config channel, so installed
# clients pick up the window on their next poll without re-provisioning.
# The relay itself never interprets it (purely client-side display logic).
_WINDOW_RE = re.compile(r"^([01]?\d|2[0-3])[h:]([0-5]\d)\s*-\s*([01]?\d|2[0-3])[h:]([0-5]\d)$")
UPTIME_WINDOW = os.environ.get("UPTIME_WINDOW", "").strip() or None
if UPTIME_WINDOW and not _WINDOW_RE.match(UPTIME_WINDOW):
    raise RuntimeError(f"UPTIME_WINDOW malformed (want HH:MM-HH:MM / HHhMM-HHhMM): {UPTIME_WINDOW!r}")

# Deployable window file — pushed through the GitOps channel (dispatch.sh
# `push-window` / `apply-window`), sourced at home from the versioned
# autoshutdown config: one source of truth for every consumer (PWA clients
# via /status, home-watch window, auto-WoL trigger). Takes precedence over
# the UPTIME_WINDOW env fallback, and is re-read on mtime change so an
# apply-window is live on the next /status poll without a service restart.
WINDOW_FILE = os.environ.get("WINDOW_FILE", "/opt/wol-relay/window").strip()
_window_file_cache: tuple[float, str | None] = (0.0, None)


def current_window() -> str | None:
    global _window_file_cache
    try:
        mtime = os.stat(WINDOW_FILE).st_mtime
    except OSError:
        return UPTIME_WINDOW
    if mtime != _window_file_cache[0]:
        try:
            raw = open(WINDOW_FILE, encoding="utf-8").read().strip()
        except OSError:
            return UPTIME_WINDOW
        val = raw if raw and _WINDOW_RE.match(raw) else None
        if raw and val is None:
            logger.warning("window file %s malformed (%r) — ignored", WINDOW_FILE, raw)
        _window_file_cache = (mtime, val)
    return _window_file_cache[1] or UPTIME_WINDOW

# Send the magic packet multiple times to compensate for UDP drop. Each
# packet is ~100 bytes so 3 sends = ~300 bytes total, negligible. The
# 500 ms gap leaves room for transient network blips without piling up
# packets back-to-back.
PACKET_REPEATS = 3
PACKET_GAP_S = 0.5

# Server-side wake campaign (2026-07-17, KB ADR 2026-07-16). The retry POSTs
# used to live in the PWA page as setTimeouts — but Android FREEZES a
# backgrounded PWA, so "tap Allumer, pocket the phone" froze the retries
# before they fired. The +15 s one is precisely the retry that matters: it
# walks past the router's ARP cache TTL (a fresh ARP entry unicasts the magic
# packet to the sleeping NIC instead of broadcasting). So the campaign now
# runs HERE, on the always-up relay: a /wol arms a task that re-sends the
# packets at these offsets until the home answers. Waking stops depending on
# the phone's sleep state.
#
# Stop conditions (any of): the /status verdict flips to a fresh UP (an open
# PWA polls every ~8 s during a boot, and the first post-WoL heartbeat is instant);
# the uptime window closes when the campaign was armed inside it (a click at
# 00:09 must not re-wake a home that just shut down on schedule — yo-yo); the
# offsets are exhausted. Extra packets on an already-up machine are a NIC
# no-op, so a stop signal that arrives late is harmless.
#
# One campaign at a time: concurrent /wol POSTs (PWA + AM5 script + home-watch
# auto-WoL within the same minute — observed) attach to the running campaign
# instead of arming a second one. A /wol against a fresh-UP home arms nothing.
WOL_CAMPAIGN_DELAYS_S = tuple(
    float(x) for x in os.environ.get("WOL_CAMPAIGN_DELAYS_S", "15,30,60,90").split(",")
)

# Push heartbeat home→VM (2026-07-17, KB ADR 2026-07-16, step 1). The home
# declares its own state (~15 s POSTs) instead of this relay guessing it
# through a WAN+TLS pull that fails on nearly every first attempt. When a
# heartbeat is FRESH it is the primary source of the /status verdict; when it
# is stale/absent, /status degrades to EXACTLY the pull behaviour below
# ("never worse than today"). A crashed home cannot post "I'm dead", so DOWN
# detection stays pull-based; the last-gasp POST (up=false at clean shutdown)
# closes the remaining ~TTL of false "up" on a scheduled power-off, and its
# ABSENCE becomes a crash signal the pull alone never offered.
#
# Auth: HEARTBEAT_TOKEN is DEDICATED (never the family WOL_TOKEN) — whoever
# holds it can mute the "home down" verdict for everyone. Unset = endpoint off
# (404-equivalent 503), the relay stays pull-only. TTL is computed on THIS
# VM's clock (age of receipt), never on a payload timestamp — no shared-clock
# assumption (DST, RTC drift). ~45 s = 3 missed beats.
HEARTBEAT_TOKEN = os.environ.get("HEARTBEAT_TOKEN", "")
HEARTBEAT_TTL_S = float(os.environ.get("HEARTBEAT_TTL_S", "45"))
# Rate limit sized for bursts (ADR blind spot 4): nominal is 4 POST/min, a
# post-outage catch-up must never get the home banned by its own relay.
HEARTBEAT_RATE_MAX_PER_MIN = int(os.environ.get("HEARTBEAT_RATE_MAX_PER_MIN", "40"))
_hb_last_at: float = 0.0        # monotonic receipt time of the last ACCEPTED beat
_hb_up: bool = False            # last declared state (True beat / False last-gasp)
_hb_degraded: bool = False      # home-measured (curl localhost), truer than our probe
_hb_times: deque = deque(maxlen=HEARTBEAT_RATE_MAX_PER_MIN)

# 2026-07-29 — the last-gasp SURVIVES the beat TTL. A declaration is not a
# measurement whose freshness decays: "I am shutting down" stays true until
# something contradicts it, and a powered-off home cannot un-say it.
#
# Before this, the TTL erased it after 45 s and the relay fell back to the pull
# for the rest of the night — re-deriving by silence a fact the home had stated.
# Measured (tests/test_heartbeat.py::test_declared_down_survives_the_beat_ttl):
# EVERY /status past the TTL blocked on a full relay→home poll of a machine
# known to be off — up to STATUS_POLL_FIRST + RETRY = 7 s, per family open, all
# night, on an e2-micro. It also dropped `source: heartbeat` from the body, so
# the PWA lost the instant-commit path and added its own orange re-check detour
# on top of the wait.
#
# Contradicted by exactly two things, both of which the relay can see:
#   - a fresh beat (the home is back, and it beats ~4×/min once up);
#   - a successful pull (see the revalidation below).
# The pull is kept precisely BECAUSE the heartbeat sender is a single point of
# failure: if it dies while the home is up, the sticky verdict would otherwise
# say "off" forever. But it is revalidated on a slow clock and NEVER blocks a
# family request — the correction arrives within a minute instead of costing 7 s
# to every reader.
_hb_declared_down: bool = False
_declared_revalidate_at: float = 0.0
# How often the sticky declared-down is second-guessed by a real pull. One poll
# a minute against a machine that is off (each costing a full 7 s timeout on a
# dead leg) instead of one per /status — while still catching the "home is up
# but its heartbeat sender is broken" case within one interval.
DECLARED_REVALIDATE_S = int(os.environ.get("DECLARED_REVALIDATE_S", "60"))

# 2026-07-30 — the residual false-green window. A CLEAN stop is covered by the
# last-gasp above: red the instant the home says so. A stop that says nothing
# (hard power cut, kernel panic, sender killed) leaves the last "up" beat
# standing, and /status stayed green for the rest of HEARTBEAT_TTL_S — up to
# 45 s of "allumé" on a machine that is off, which is exactly the wrong way for
# this verdict to be wrong: the family taps Plex instead of the wake button.
#
# Silence cannot be read as "down" (that is what the TTL is for), but it CAN be
# taken as a reason to go and MEASURE. Past one missed beat the relay starts a
# background pull, and a pull that comes back down — already gated by
# STATUS_DOWN_CONFIRM_POLLS, so never one flaky probe — is a live measurement
# that post-dates the beat. Two independent legs agreeing, not an inference.
# Nominal beat interval is 15 s (4/min), so this fires only on a real miss and a
# healthy home never pays a poll (pinned: test_a_fresh_beat_is_never_second_
# guessed). The mirror risk — trading a false green for a false red — is pinned
# by test_a_missed_beat_on_a_live_home_stays_green: the pull answering "up"
# keeps the card green.
HEARTBEAT_MISS_PROBE_S = float(os.environ.get("HEARTBEAT_MISS_PROBE_S", "20"))


def _hb_fresh() -> bool:
    return _hb_last_at > 0 and (time.monotonic() - _hb_last_at) <= HEARTBEAT_TTL_S

# Rate limit per source IP on /wol. Sliding window, in-memory: a leaked
# token can't be brute-bursted, and a scanner hitting /wol gets capped
# fast without ever reaching the token comparison. uvicorn runs as a
# single worker (see wol-relay.service), so a process-local dict is
# coherent; threading.Lock guards concurrent requests within that worker.
RATE_LIMIT_WINDOW_S = 60
RATE_LIMIT_MAX_REQ = 10
# Hard cap on tracked source IPs. With X-Real-IP (Caddy-set, unforgeable) the
# key space is bounded by real clients, but a one-shot visitor still leaves an
# entry that's never revisited (the per-call prune only fires when the SAME ip
# returns). Cap the dict and sweep fully-drained entries when exceeded so memory
# can't creep over a long uptime. Defense-in-depth tied to the XFF fix.
MAX_TRACKED_IPS = 4096
_rate_lock = threading.Lock()
_rate_state: dict[str, deque] = defaultdict(deque)

# Same treatment for /status, but on REJECTED attempts only (2026-08-23 audit).
# /status carries the same shared token as /wol and had no cap at all, so the
# asymmetry cut two ways: the token could be tried without limit, and every
# rejection wrote a warning line — an anonymous scanner could inflate the
# wol-relay journal, eroding the retention of the very journal used to diagnose
# this service (the 80:1 heartbeat noise measured 2026-08-16 is the same class
# of problem, one step upstream).
#
# ⚠️ The obvious fix — reuse the /wol limiter as-is — would break the family:
# a legitimate poll runs every ~8 s (~7.5/min PER DEVICE) and several devices
# share one NAT egress IP, so a 10/60 s cap on ALL /status calls would throttle
# real users. Authenticated polls are therefore never counted; only 401s are.
# Once over budget the response is 429 AND the log line is dropped — logging
# the flood we are capping would defeat half the purpose.
STATUS_AUTH_MAX_FAILS = int(os.environ.get("STATUS_AUTH_MAX_FAILS", "10"))
_status_auth_state: dict[str, deque] = defaultdict(deque)
# /heartbeat rejections, same budget (a legitimate home never sends a bad token).
_hb_auth_state: dict[str, deque] = defaultdict(deque)

# Wake-state shared between POST /wol (writer) and GET /status (reader).
# uvicorn runs a single worker (see wol-relay.service) so a module global is
# coherent without locking — a stale read at worst flips `waking` one poll late.
_last_wol_at: float = 0.0
# client-id -> monotonic ts of its last logged /status open (usage dedupe).
_usage_seen: dict[str, float] = {}

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
)
# httpx logs every request at INFO. That was tolerable when the home was only polled on
# client traffic; kept silenced even without the keepalive loop — polls still ride on
# every /status SWR refresh, lines of
# "HEAD … 405", drowning the few lines that actually mean something (a slow poll, a
# verdict flip, a /wol). Silence the routine chatter; a real transport problem still
# surfaces as a WARNING from httpx and, above all, through our own poll logging.
logging.getLogger("httpx").setLevel(logging.WARNING)
logger = logging.getLogger("wol-relay")

# CORS is handled exclusively at the Caddy layer (see Caddyfile). Caddy
# is the only public ingress, so injecting headers there covers both
# success responses and Caddy-generated errors (502 when this process
# is down). A redundant FastAPI CORSMiddleware was emitting duplicate
# Access-Control-Allow-Origin headers (RFC 6454 violation, tolerated by
# major browsers but ugly) — removed.
app = FastAPI(title="WoL Relay", docs_url=None, redoc_url=None, openapi_url=None)


class WolReq(BaseModel):
    mac: str = Field(..., pattern=r"^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$")


def magic_packet(mac: str) -> bytes:
    clean = mac.replace(":", "").replace("-", "")
    payload = bytes.fromhex(clean)
    return b"\xff" * 6 + payload * 16


def resolve_target() -> str | None:
    """TARGET_HOST → IP, falling back to the static TARGET_IP on DNS failure.

    Returns None only when the name does not resolve AND no static fallback is
    configured. Every packet-sending path goes through here, so a dynamic-DNS
    outage degrades to "wake still works" instead of "nobody can wake anything".
    Logged at WARNING when the fallback is exercised: it is a silent-by-default
    condition that would otherwise only be visible as wakes mysteriously working.
    """
    try:
        return socket.gethostbyname(TARGET_HOST)
    except socket.gaierror:
        if TARGET_IP:
            logger.warning("dns resolution of the target failed — using the static "
                           "TARGET_IP fallback (dynamic-DNS outage?)")
            return TARGET_IP
        return None


def client_ip(request: Request) -> str:
    # Caddy (the sole ingress, on localhost) strips any client-supplied
    # X-Forwarded-For and sets X-Real-IP to the real connecting peer it sees
    # ({remote_host} — see Caddyfile). That header is the only IP value an
    # external client cannot forge, so the rate limiter + audit log key on it.
    # NB: do NOT read X-Forwarded-For here — Caddy *appends* to it, so its
    # leftmost element is attacker-controlled (rate-limit bypass + log poison).
    real = request.headers.get("x-real-ip")
    if real:
        return real.strip()
    return request.client.host if request.client else "unknown"


_UA_RULES = (
    (("iphone", "ipad", "ipod"), "ios"),
    (("android",), "android"),
    (("windows",), "windows"),
    (("macintosh", "mac os"), "mac"),
    (("linux",), "linux"),
)


def device_class(ua: str | None) -> str:
    # Coarse device bucket from the User-Agent, for the usage / "who woke it"
    # audit log. Never parsed for any logic — purely an admin-facing hint.
    ua = (ua or "").lower()
    for needles, name in _UA_RULES:
        if any(n in ua for n in needles):
            return name
    return "other"


def clean_cid(raw: str | None) -> str:
    # The X-Client-Id is an opaque random UUID the PWA persists in localStorage.
    # Not a secret and carries no PII, but it IS client-controlled and lands in
    # logs, so constrain it to a safe charset + length (anti log-injection).
    return re.sub(r"[^A-Za-z0-9-]", "", (raw or "")[:36]) or "-"


def note_usage(cid: str, ua: str | None, ip: str) -> None:
    # Coarse usage telemetry: log a client's /status open at most once per
    # USAGE_LOG_DEDUPE_S so "PWA open" hours show in journalctl without a line
    # every 8 s. In-memory, bounded; only token-authenticated callers reach this
    # (the /status token check runs first), so the key space is the family's
    # devices, not the open internet.
    if cid == "-":
        return
    now = time.monotonic()
    if now - _usage_seen.get(cid, 0.0) < USAGE_LOG_DEDUPE_S:
        return
    _usage_seen[cid] = now
    if len(_usage_seen) > MAX_TRACKED_IPS:
        cutoff = now - USAGE_LOG_DEDUPE_S
        for k in [k for k, t in _usage_seen.items() if t < cutoff]:
            _usage_seen.pop(k, None)
    logger.info("open ip=%s device=%s cid=%s", ip, device_class(ua), cid)


def _sliding_window_limited(state: dict, ip: str, max_req: int) -> bool:
    """Shared sliding-window limiter. True => this call is OVER budget.

    One implementation, two budgets (see the two callers below): duplicating it
    per endpoint is how the two would drift apart, and the memory-bounding is
    the subtle half.
    """
    now = time.monotonic()
    cutoff = now - RATE_LIMIT_WINDOW_S
    with _rate_lock:
        dq = state[ip]
        while dq and dq[0] < cutoff:
            dq.popleft()
        if not dq:
            # Drop empty entries to bound dict growth on scan traffic.
            state.pop(ip, None)
            dq = state[ip]
        if len(dq) >= max_req:
            return True
        dq.append(now)
        if len(state) > MAX_TRACKED_IPS:
            # Bound memory: drop entries whose window has fully drained.
            stale = [k for k, d in state.items() if not d or d[-1] < cutoff]
            for k in stale:
                state.pop(k, None)
    return False


def rate_limited(ip: str) -> bool:
    # /wol: counts EVERY request, before the token comparison is reached.
    return _sliding_window_limited(_rate_state, ip, RATE_LIMIT_MAX_REQ)


# /wol 429 log throttle: last logged time per IP (monotonic) + lines dropped since.
_wol_429_logged: dict[str, float] = {}
_wol_429_suppressed: dict[str, int] = defaultdict(int)


def _note_429(ip: str) -> bool:
    """True => log this 429 (first for this IP in the current window)."""
    now = time.monotonic()
    with _rate_lock:
        last = _wol_429_logged.get(ip)
        if last is not None and now - last < RATE_LIMIT_WINDOW_S:
            _wol_429_suppressed[ip] += 1
            return False
        if len(_wol_429_logged) > MAX_TRACKED_IPS:
            for k in [k for k, t in _wol_429_logged.items() if now - t >= RATE_LIMIT_WINDOW_S]:
                _wol_429_logged.pop(k, None)
                _wol_429_suppressed.pop(k, None)
        _wol_429_logged[ip] = now
        return True


def status_auth_limited(ip: str) -> bool:
    # /status: counts REJECTED attempts only — an authenticated family device
    # polling every 8 s must never be throttled.
    return _sliding_window_limited(_status_auth_state, ip, STATUS_AUTH_MAX_FAILS)


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/health/deep")
def health_deep():
    # Verifies what the relay needs at runtime: for /wol, DNS resolution of
    # TARGET_HOST and a broadcast-capable UDP socket; for the /status oracle,
    # that STATUS_TARGET_URL is configured at all. The /wol path itself is
    # unauthenticated until the X-Token check, so we keep this endpoint
    # anonymous too — it never reveals MAC/token values, only ok/fail per check.
    checks = {"uvicorn": "ok"}
    overall = True

    # Whether the static fallback is ARMED — never its value (this endpoint is
    # anonymous). Without this an operator has no way to confirm a TARGET_IP
    # they just added actually took effect: the env file is unreadable from
    # anywhere but the VM, and the fallback is invisible while DNS works.
    # Reported as "ok" when armed and OMITTED when unset, deliberately: the PWA's
    # "Tester le relais" lists the non-"ok" checks as failures in its degraded
    # branch, so an optional feature must never appear there.
    if TARGET_IP:
        checks["target_ip_fallback"] = "ok"

    try:
        socket.gethostbyname(TARGET_HOST)
        checks["dns"] = "ok"
    except socket.gaierror:
        # "degraded, still able to wake" is a materially different state from
        # "cannot wake at all" — the settings screen's "Tester le relais" says
        # so rather than reporting a flat failure on a relay that works.
        checks["dns"] = "fallback_ip" if TARGET_IP else "fail"
        overall = False

    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        s.close()
        checks["udp"] = "ok"
    except OSError:
        checks["udp"] = "fail"
        overall = False

    # status_target is what the /status oracle needs, not /wol. Reporting it
    # here means "Tester le relais" (and a manual curl /health/deep) surfaces a
    # missing STATUS_TARGET_URL loudly, instead of /status silently returning
    # 503 — which the PWA reads as a degraded oracle and falls back on. Unset =>
    # degraded, so an accidental drop of the env var on redeploy is caught.
    if STATUS_TARGET_URL:
        checks["status_target"] = "ok"
    else:
        checks["status_target"] = "not_configured"
        overall = False

    return JSONResponse(
        content={"status": "ok" if overall else "degraded", "checks": checks},
        status_code=200 if overall else 503,
    )


# Persistent HTTP/2 client for /status polls. Keeping the same
# AsyncClient across requests preserves the TCP+TLS session, so a poll
# after a few minutes of idle still completes in ~50-100 ms (session
# resumption) instead of a full TLS handshake (1+ s from us-east1 to
# the home server).
_http_client: httpx.AsyncClient | None = None
_campaign_task: "asyncio.Task | None" = None
# True once the running campaign has fired all its bursts and is only sitting
# out the grace period before declaring the wake failed (see _arm_campaign).
_campaign_in_grace: bool = False
# Event loop captured at startup: /wol runs sync in a threadpool worker, so
# arming the campaign task requires call_soon_threadsafe onto this loop.
_loop: "asyncio.AbstractEventLoop | None" = None


@app.on_event("startup")
async def _status_startup() -> None:
    global _http_client, _loop
    _loop = asyncio.get_running_loop()
    # The retry timeout is the client default (warm-path budget); _poll_home()
    # overrides per call to give the first attempt the cold-handshake budget.
    _http_client = httpx.AsyncClient(http2=True, timeout=STATUS_POLL_RETRY_TIMEOUT_S)
    # Which code is running, without trusting a hand-bumped constant: the file's
    # own digest, comparable against `sha256sum relay/app.py` in the repo.
    try:
        with open(__file__, "rb") as f:
            digest = hashlib.sha256(f.read()).hexdigest()[:12]
        logger.info("wol-relay starting — app.py sha256 %s", digest)
    except OSError:
        pass


@app.on_event("shutdown")
async def _status_shutdown() -> None:
    global _http_client, _campaign_task
    if _campaign_task is not None:
        _campaign_task.cancel()
        try:
            await _campaign_task
        except (asyncio.CancelledError, Exception):
            pass
    _campaign_task = None
    if _http_client is not None:
        await _http_client.aclose()
        _http_client = None


@dataclass
class _StatusCache:
    last_state: bool | None = None
    # monotonic timestamp of the latest poll *attempt* (success or fail)
    last_poll_at: float = 0.0
    # monotonic timestamp of the latest *successful* poll. Tracked
    # separately so a streak of failures eventually expires the cached
    # "up" state past STATUS_CACHE_STALE_S.
    last_success_at: float = 0.0
    # Host reachable but STATUS_TARGET_URL answered 5xx: the box is awake and
    # its reverse proxy is serving, the probed app behind it is not. Orthogonal
    # to last_state — a degraded home is an UP home.
    last_degraded: bool = False


_status_cache = _StatusCache()
_status_poll_lock = asyncio.Lock()


async def _poll_home() -> tuple[bool, bool]:
    # HEAD + 1 retry. Returns (up, degraded).
    #
    # ANY HTTP response means the host is serving — it answered the TCP+TLS
    # handshake and spoke HTTP, which is the only thing WoL cares about. The
    # status code says nothing about the *host*, only about the app behind the
    # reverse proxy. A 5xx (typically SWAG's 502 while the probed container is
    # stopped or still booting) therefore means up=True, degraded=True: don't
    # send a magic packet to an awake machine, but don't pretend all is well.
    # Only a transport failure (timeout, DNS, refused) means the home is down.
    #
    # First attempt gets the cold-handshake budget; retry uses the warm
    # one (by then the TCP+TLS session is up even if the first response
    # was aborted — the handshake bytes hit the wire before the cancel).
    # Observability (2026-07-14), deliberately QUIET. A "down" verdict here paints the
    # home as off in EVERY PWA, so a wrong one (home up, probe merely slow) lies to the
    # whole family — and until now a timed-out poll logged NOTHING, which made a false
    # "éteint" impossible to attribute after the fact. Two lines only: a success that
    # burned more than half its budget (the early warning that the leg is going cold),
    # and the verdict FLIPS (logged by the caller). Steady state is silent.
    timeouts = (STATUS_POLL_FIRST_TIMEOUT_S, STATUS_POLL_RETRY_TIMEOUT_S)
    for attempt, timeout in enumerate(timeouts):
        started = time.monotonic()
        try:
            r = await _http_client.head(STATUS_TARGET_URL, timeout=timeout)
            elapsed = time.monotonic() - started
            if elapsed > timeout / 2:
                logger.warning(
                    "poll slow: attempt=%d answered %s in %.2fs of a %.1fs budget "
                    "(a cold TLS leg from this VM is what produces a false DOWN)",
                    attempt + 1, r.status_code, elapsed, timeout,
                )
            degraded = r.status_code >= 500
            if degraded:
                logger.warning(
                    "status target degraded: %s returned %s (host is up)",
                    STATUS_TARGET_URL, r.status_code,
                )
            return True, degraded
        except httpx.HTTPError:
            if attempt == len(timeouts) - 1:
                return False, False
    return False, False


def _current_eta_s() -> int:
    # Median of the observed boot durations, in seconds, for the shared wake
    # countdown. Empty ring (cold relay) → fallback. Mirrors the PWA's getEta().
    if not _boot_history:
        return ETA_FALLBACK_S
    s = sorted(_boot_history)
    n = len(s)
    mid = n // 2
    med = (s[mid - 1] + s[mid]) / 2 if n % 2 == 0 else s[mid]
    return max(1, round(med / 1000))


async def _poll_home_and_update() -> None:
    # Run one poll and fold the verdict into the cache. Shared by the blocking
    # path (cold/expired cache) and the background SWR refresh. Caller holds
    # _status_poll_lock.
    global _wake_pending, _consecutive_poll_failures, _hb_declared_down
    global _wake_failed_at
    prev_poll_at = _status_cache.last_poll_at
    prev_state = _status_cache.last_state
    ok, degraded = await _poll_home()
    polled_at = time.monotonic()
    _status_cache.last_poll_at = polled_at
    _status_cache.last_degraded = degraded
    if ok:
        _consecutive_poll_failures = 0
        _status_cache.last_state = True
        _status_cache.last_success_at = polled_at
        # The home answers: whatever it declared on its way out is now false.
        # This is the escape hatch that makes the sticky last-gasp safe — it is
        # what corrects a declared-down home whose heartbeat sender never came
        # back up with it.
        if _hb_declared_down:
            logger.info("declared-down cleared: the home answered a pull")
            _hb_declared_down = False
        # A home that answers settles the question of the last wake too.
        _wake_failed_at = 0.0
        # Shared-ETA measurement: a wake was pending and the home just answered →
        # record the boot duration (bounded like the PWA's own history; a wake
        # fired against an already-up server measures <BOOT_MIN_MS and is dropped).
        if _wake_pending and _last_wol_at:
            boot_ms = (polled_at - _last_wol_at) * 1000.0
            # Polls only happen on /status traffic (SWR, no periodic loop), so a
            # wake with no PWA open (e.g. home-watch auto-WoL) sees its up-flip
            # only at the NEXT poll, minutes later — that measures poll latency,
            # not the boot. Only record when the previous poll was recent enough
            # for the flip timestamp to be trustworthy; still consume the pending
            # wake either way so a later poll can't record an even worse sample.
            # Degraded up = host answers but the probed app (Seerr) is still
            # starting: NOT ready yet — keep the wake pending so a later
            # non-degraded poll records the true services-ready duration
            # (mirrors the heartbeat path; bounded by BOOT_MAX_MS below).
            tight_polling = (polled_at - prev_poll_at) <= BOOT_SAMPLE_MAX_POLL_GAP_S
            if boot_ms > BOOT_MAX_MS:
                _wake_pending = False
            elif degraded:
                pass
            elif tight_polling:
                if boot_ms >= BOOT_MIN_MS:
                    _boot_history.append(boot_ms)
                _wake_pending = False
            else:
                logger.info(
                    "boot sample dropped: poll gap %.0fs > %ss (no client polling during wake)",
                    polled_at - prev_poll_at, BOOT_SAMPLE_MAX_POLL_GAP_S,
                )
                _wake_pending = False
    else:
        _consecutive_poll_failures += 1
        if _status_cache.last_state is None:
            # First-ever poll failed → bootstrap with a real verdict so the cache isn't
            # stuck on "no opinion". (A cold-start poll is the least reliable one there
            # is, but with nothing to compare against we have no better answer.)
            _status_cache.last_state = False
            _status_cache.last_success_at = polled_at
        elif (_consecutive_poll_failures < STATUS_DOWN_CONFIRM_POLLS
              and (polled_at - _status_cache.last_success_at) <= STATUS_CACHE_STALE_S):
            # Confirm-before-DOWN: a SINGLE failed poll must not turn the home off for
            # the whole family. The relay→home leg is flaky by nature (attempt=1 fails on
            # nearly every poll — the pooled HTTP/2 connection dies between polls), so an
            # isolated failure carries no information. Keep serving the last known
            # verdict, and hold the freshness clock with it: otherwise last_success_at
            # ages past STATUS_CACHE_STALE_S and /status demotes to "down" anyway — the
            # staleness backstop would silently defeat the confirmation.
            #
            # The hold only applies while the held verdict is itself still within
            # STATUS_CACHE_STALE_S: it protects a *warm* leg against one flaky probe.
            # A verdict hours past the ceiling (first poll of the day — keepalive
            # paused overnight, heartbeat long stale) carries nothing worth
            # protecting, and refreshing ITS clock resurrects it as fresh — IRL
            # 2026-07-18 04:19 UTC: /status served yesterday's UP as green during a
            # wake, and _home_up_fresh() stopped the wake campaign at t+15 s.
            _status_cache.last_success_at = polled_at
            logger.info(
                "poll failed (%d/%d) — holding the last verdict (%s) rather than "
                "flipping the home off on one flaky probe",
                _consecutive_poll_failures, STATUS_DOWN_CONFIRM_POLLS,
                "UP" if _status_cache.last_state else "DOWN",
            )
        else:
            # Confirmed (consecutive failures agree), or the held verdict was
            # already past the stale ceiling. Now we believe it.
            _status_cache.last_state = False
    # Verdict flips only — the one line that matters, and the one that makes a false
    # negative self-evident afterwards ("home DOWN" while the box was demonstrably up)
    # instead of something to be reconstructed from silence. Logged on the COMMITTED
    # state (a held verdict is not a flip — the old placement logged the raw poll
    # result and lied "UP → DOWN" while still serving UP). Steady state logs nothing.
    if prev_state is not None and _status_cache.last_state != prev_state:
        logger.info("verdict flip: %s → %s", "UP" if prev_state else "DOWN",
                    "UP" if _status_cache.last_state else "DOWN")


def _in_uptime_window() -> bool:
    """True when the home is INSIDE its uptime window (local time at the home).

    ONE caller today: the wake campaign's stop condition ("window closed → no
    re-wake after a scheduled shutdown"). The docstring used to lead with the
    keepalive loop, removed in July 2026 — worth correcting rather than leaving,
    because it made the "no window configured → False" return below read as a
    poller safety-gate when what it actually does now is let a campaign armed
    outside any known window run to completion. That is the right behaviour (a
    manual wake must never be cancelled by a window we cannot parse), but for a
    different reason than the one that was written here.

    The safety rule the old comment carried is still worth keeping in view for
    any FUTURE periodic relay→home poller: the probe rides port 443, which the
    home's autoshutdown plugin counts as activity (`checksockets: true`,
    `nsocketnumbers: 2222,443,51820`), so an ungated 24/7 poller would keep the
    home awake forever (caught by Yann, 2026-07-14).

    The VM runs UTC; the window is expressed in the home's local time.
    """
    window = current_window()
    if not window:
        return False   # no window configured → never assume it is safe to poll forever
    try:
        # _WINDOW_RE accepts "13h50" as well as "13:50" — parse both.
        start_s, end_s = window.replace("h", ":").split("-", 1)
        sh, sm = (int(x) for x in start_s.split(":"))
        eh, em = (int(x) for x in end_s.split(":"))
        now = datetime.now(ZoneInfo(KEEPALIVE_TZ))
        cur = now.hour * 60 + now.minute
        start, end = sh * 60 + sm, eh * 60 + em
    except Exception:
        logger.warning("uptime window: cannot parse %r — treating as outside", window)
        return False
    # The window wraps midnight (e.g. 13:50-00:10).
    return start <= cur < end if start < end else (cur >= start or cur < end)


async def _background_refresh() -> None:
    # SWR refresh: poll under the lock, swallow everything (a failed poll is
    # already absorbed by _poll_home returning False; we never want a refresh
    # error to surface as an unhandled task exception).
    try:
        async with _status_poll_lock:
            if (time.monotonic() - _status_cache.last_poll_at) >= STATUS_CACHE_FRESH_S:
                await _poll_home_and_update()
    except Exception:
        logger.exception("status background refresh failed")


_bg_refresh_task: "asyncio.Task | None" = None


def _maybe_background_refresh() -> None:
    # Fire-and-forget a single background refresh. Holding the reference keeps
    # the task alive (an un-referenced task can be GC'd mid-flight) and the
    # done()/locked() guards stop a second one from stacking under load.
    global _bg_refresh_task
    if _bg_refresh_task is not None and not _bg_refresh_task.done():
        return
    if _status_poll_lock.locked():
        return
    _bg_refresh_task = asyncio.create_task(_background_refresh())


class HeartbeatReq(BaseModel):
    up: bool
    # Measured by the home itself (curl on localhost) — no TLS, no WAN, truer
    # than any probe from this VM.
    degraded: bool = False


def token_ok(given: str | None, expected: str) -> bool:
    # Compare BYTES: hmac.compare_digest(str, str) raises TypeError on any
    # non-ASCII character, so a crafted X-Token used to yield a 500 + traceback
    # (claude-security F7, 2026-09-27). Header values reach us latin-1 decoded;
    # utf-8 with surrogateescape encodes any str without raising.
    if given is None or not expected:
        return False
    return hmac.compare_digest(given.encode("utf-8", "surrogateescape"),
                               expected.encode("utf-8", "surrogateescape"))


@app.post("/heartbeat")
def heartbeat(req: HeartbeatReq, request: Request,
              x_token: str | None = Header(None)):
    global _hb_last_at, _hb_up, _hb_degraded, _wake_pending
    if not HEARTBEAT_TOKEN:
        raise HTTPException(status_code=503, detail="heartbeat not configured")
    if not token_ok(x_token, HEARTBEAT_TOKEN):
        # Same treatment as /status: this token mutes the "home down" verdict
        # for everyone, so it must not be guessable without limit, and an
        # anonymous flood must not write one journal line per attempt.
        ip = client_ip(request)
        if _sliding_window_limited(_hb_auth_state, ip, STATUS_AUTH_MAX_FAILS):
            raise HTTPException(status_code=429, detail="too many rejected attempts")
        logger.warning("heartbeat ip=%s status=401 reason=bad_token", ip)
        raise HTTPException(status_code=401, detail="bad token")
    now = time.monotonic()
    # Burst-tolerant global limiter (beats come from ONE home): reject with 429
    # but never punish beyond the window — a rejected beat simply doesn't
    # refresh the TTL, it can't make the verdict expire faster (ADR blind spot 4).
    while _hb_times and _hb_times[0] < now - 60:
        _hb_times.popleft()
    if len(_hb_times) >= HEARTBEAT_RATE_MAX_PER_MIN:
        raise HTTPException(status_code=429, detail="rate limited")
    _hb_times.append(now)
    was_fresh, was_up = _hb_fresh(), _hb_up
    # Transitions only (~5 760 beats/day must never reach the journal): first
    # beat after silence, up/down flip, or a last-gasp.
    if not was_fresh or was_up != req.up:
        logger.info("heartbeat: home declares %s%s (was %s)",
                    "UP" if req.up else "DOWN (clean shutdown)",
                    " degraded" if req.degraded else "",
                    ("UP" if was_up else "DOWN") if was_fresh else "silent")
    # Boot-ETA, measured to the second — to SERVICES-READY, not first HTTP
    # answer. The first post-WoL beat fires as soon as the home's network is up,
    # ~20 s before Seerr actually serves (IRL 2026-07-18: every shared countdown
    # ended early, then the tapped app 502'd). The beat carries `degraded`
    # measured by the home itself (curl on Seerr), so the first NON-degraded up
    # beat is the real "ready" instant: a degraded up beat keeps the wake
    # pending instead of consuming it, and the sample lands when the apps serve.
    if req.up and _wake_pending and _last_wol_at:
        boot_ms = (now - _last_wol_at) * 1000.0
        if boot_ms > BOOT_MAX_MS:
            # Services never came up within the sample ceiling — not a boot
            # measurement anymore. Drop it so a later beat can't record worse.
            _wake_pending = False
        elif not req.degraded:
            if boot_ms >= BOOT_MIN_MS:
                _boot_history.append(boot_ms)
            _wake_pending = False
    _hb_last_at, _hb_up, _hb_degraded = now, req.up, req.degraded
    # The home's own last words outlive the beat TTL (see _hb_declared_down): a
    # last-gasp arms them, any beat at all means it is back and clears them.
    global _hb_declared_down, _declared_revalidate_at, _wake_failed_at
    _hb_declared_down = not req.up
    if req.up:
        # The home is here. Whatever the last campaign concluded is moot.
        _wake_failed_at = 0.0
    _declared_revalidate_at = now + DECLARED_REVALIDATE_S
    return {"ok": True}


# What the relay actually ANSWERED, which until now it never logged: the only
# lines it emitted were its own internal transitions (a heartbeat arriving, a
# poll flipping). IRL 2026-07-30 — a PWA reported a green card while every logged
# state said "declared down 9 minutes ago"; with no record of the served bodies,
# the relay could neither confirm nor refute that it had served it, and the
# investigation had to proceed by elimination on the source.
#
# Logged on TRANSITION of the served verdict, not per request: a single open PWA
# polls every 8 s, so a line per request would bury the day in noise (and blow
# the journal budget `log-footprint` watches). A transition is exactly the event
# a flapping card is made of.
#
# …but a transition-only log has a blind spot that cost a second investigation
# (IRL 2026-08-03): the key below deliberately omits `age_s`, so two `(down,
# heartbeat)` answers 13 h apart are "the same verdict" and the later one is
# never written. A phone reported a false red carrying `age=21447s` — an integer
# that ALSO appeared, identical to the second, in two earlier paints, on a home
# that had been up for hours. `age_s` is recomputed per request, so the same
# value twice cannot come from two live calls; something replayed a stale body.
# The journal could not say what the relay answered at that moment, because it
# had answered "the same thing" and stayed silent.
#
# Hence a floor: an unchanged verdict still speaks once per SERVED_RELOG_S. That
# is the positive signal ("I am serving X, and here is its age NOW") which turns
# `age_s` into a SERIES — and a series is what makes a replay self-evident: a
# live age climbs, a replayed one repeats. Bounded by construction: at most one
# line per 5 min per unchanged state, ~288/day worst case, against the 182 MB /
# 25 GB free that `log-footprint` reports.
SERVED_RELOG_S = 300.0

_last_served: tuple[bool, str | None, bool, bool] | None = None
_last_served_at: float = 0.0


def _log_served(body: dict, cid: str | None) -> None:
    global _last_served, _last_served_at
    key = (bool(body.get("up")), body.get("source"),
           bool(body.get("waking")), bool(body.get("wake_failed")))
    now = time.monotonic()
    unchanged = key == _last_served
    if unchanged and (now - _last_served_at) < SERVED_RELOG_S:
        return
    _last_served, _last_served_at = key, now
    logger.info(
        "status served up=%s source=%s age=%s%s%s cid=%s%s",
        body.get("up"), body.get("source") or "pull", body.get("age_s"),
        " waking" if body.get("waking") else "",
        " wake_failed" if body.get("wake_failed") else "",
        cid or "-",
        " (unchanged)" if unchanged else "",
    )


@app.get("/status")
async def status(request: Request, x_token: str | None = Header(None)):
    # Same shared token as /wol (the PWA already holds it). Closes the
    # anonymous "is the home up?" info disclosure: before this, anyone who
    # knew the relay domain could read the home's up/down state. Checked
    # BEFORE the config-state branch so an unauthenticated caller learns
    # nothing (not even whether STATUS_TARGET_URL is configured). A client
    # without a valid token gets an "answered" rejection on the PWA side (relay
    # alive, oracle denied): since v8.65 the card shows "Statut inconnu" — the
    # former direct-home fallback no longer produces a verdict.
    if not token_ok(x_token, SHARED_TOKEN):
        ip = client_ip(request)
        # Over budget => 429 and NO log line (2026-08-23 audit). The PWA treats
        # any non-ok status the same way (`answered('HTTP '+r.status)` → unknown
        # card since v8.65), so a family device left on a stale token degrades
        # exactly as it did on 401.
        if status_auth_limited(ip):
            raise HTTPException(status_code=429, detail="too many rejected attempts")
        logger.warning("status ip=%s device=%s cid=%s status=401 reason=bad_token", ip,
                       device_class(request.headers.get("user-agent")),
                       clean_cid(request.headers.get("x-client-id")))
        raise HTTPException(status_code=401, detail="bad token")
    if not STATUS_TARGET_URL:
        # Config-missing → degraded mode, surface as 503. Since v8.65 the PWA
        # shows "Statut inconnu" on it (no direct-home fallback any more).
        raise HTTPException(status_code=503, detail="status target not configured")

    now = time.monotonic()
    if _hb_fresh():
        # PRIMARY source (KB ADR 2026-07-16): the home's own declaration.
        # Instant (no TLS handshake at the moment a PWA opens), and honest —
        # a last-gasp (up=false) turns the verdict red immediately instead of
        # lying "up" for a TTL after every scheduled shutdown. The pull below
        # is not consulted at all while a beat is fresh; it takes over the
        # instant the heartbeat goes stale ("never worse than today").
        body = {"up": _hb_up, "stale": False,
                "age_s": int(now - _hb_last_at), "source": "heartbeat"}
        if _hb_up and _hb_degraded:
            body["degraded"] = True
        # …with one exception, and only one: a beat that has been MISSED while
        # claiming "up" (see HEARTBEAT_MISS_PROBE_S). Measure in the background,
        # and hand over to the pull only if it has since come back DOWN — a
        # verdict that is both confirm-gated and newer than the beat it
        # contradicts. A pull saying "up", or no fresh pull at all, changes
        # nothing: the beat keeps the floor.
        if _hb_up and (now - _hb_last_at) > HEARTBEAT_MISS_PROBE_S:
            _maybe_background_refresh()
            # `_consecutive_poll_failures` is the actual confirmation: the
            # cache can hold False after ONE failure (bootstrap of a cold
            # cache, or a last success already past the stale ceiling — the
            # normal case here, since pulls are rare while beats are fresh).
            if (_status_cache.last_state is False
                    and _consecutive_poll_failures >= STATUS_DOWN_CONFIRM_POLLS
                    and _status_cache.last_poll_at > _hb_last_at
                    and (now - _status_cache.last_poll_at) <= STATUS_CACHE_STALE_S):
                logger.info(
                    "stale-beat demotion: beat %.0fs old says UP, a confirmed pull "
                    "%.0fs ago says DOWN — serving DOWN",
                    now - _hb_last_at, now - _status_cache.last_poll_at)
                # `confirmed` tells the PWA this down already survived
                # STATUS_DOWN_CONFIRM_POLLS, so it may commit red without its own
                # orange re-check detour — the same shortcut `source: heartbeat`
                # earns, on the same grounds: this is not one flaky probe.
                body = {"up": False, "stale": False, "confirmed": True,
                        "age_s": int(now - _status_cache.last_poll_at),
                        "source": "pull"}
    elif _hb_declared_down:
        # The home's own last words, still standing (see _hb_declared_down). No
        # blocking poll: a machine that announced its shutdown is not going to
        # answer one, and making every family reader wait 7 s to re-learn it was
        # the whole defect. `source: heartbeat` is kept — this verdict IS the
        # home's declaration, just no longer a fresh one, and the PWA reads it to
        # commit the down without its own re-check detour.
        body = {"up": False, "stale": False,
                "age_s": int(now - _hb_last_at), "source": "heartbeat"}
        # Second-guess it on a slow clock, in the background. This is the branch
        # that catches "the home is actually up, its heartbeat sender is not".
        global _declared_revalidate_at
        if now >= _declared_revalidate_at:
            _declared_revalidate_at = now + DECLARED_REVALIDATE_S
            _maybe_background_refresh()
    else:
        have_value = _status_cache.last_state is not None
        success_age = (now - _status_cache.last_success_at) if have_value else None
        # "Usable" = a value we can serve without lying: present and not past the
        # stale ceiling. Past STATUS_CACHE_STALE_S we have no trustworthy value.
        usable = have_value and success_age is not None and success_age <= STATUS_CACHE_STALE_S

        if (now - _status_cache.last_poll_at) >= STATUS_CACHE_FRESH_S:
            if usable:
                # Stale-while-revalidate: serve the (slightly stale) cached verdict
                # NOW and refresh in the background. The PWA never waits behind the
                # home poll — which on a cold relay→home leg can take up to
                # STATUS_POLL_FIRST_TIMEOUT_S + RETRY (~4.5 s) and push the PWA's own
                # 5 s fetch into a false-negative timeout (red flash on a server
                # that's actually up). See ADR 2026-05-27 addendum (2026-05-31).
                _maybe_background_refresh()
            else:
                # Nothing trustworthy to serve (cold start, or contact lost past the
                # stale ceiling) → block on a fresh poll, coalesced under the lock.
                async with _status_poll_lock:
                    if (time.monotonic() - _status_cache.last_poll_at) >= STATUS_CACHE_FRESH_S:
                        await _poll_home_and_update()

        if _status_cache.last_state is None:
            body = {"up": False, "stale": False, "age_s": None}
        else:
            success_age = time.monotonic() - _status_cache.last_success_at
            if success_age > STATUS_CACHE_STALE_S:
                # Lost contact for too long — the cached "up" can't be trusted.
                body = {"up": False, "stale": False, "age_s": None}
            else:
                body = {
                    "up": _status_cache.last_state,
                    "stale": success_age > STATUS_CACHE_FRESH_S,
                    "age_s": int(success_age),
                }
                # Only meaningful alongside up=True: the box answers, the probed
                # app doesn't. The PWA stays green (no pointless WoL) and warns.
                if _status_cache.last_state and _status_cache.last_degraded:
                    body["degraded"] = True
    # Wake-in-progress: advertise a recently-fired /wol so every open PWA can
    # show the boot countdown, not just the device that initiated it. Only while
    # still down — once up, the green verdict drives the UI and the signal is moot.
    # The FAILED signal is tested first, and that order is load-bearing. Both
    # describe the same wake, so at most one may be served — and a recorded
    # failure is always about the most recent attempt (any new /wol clears it,
    # as does the home coming up). Testing `waking` first instead made the
    # failure invisible whenever _last_wol_at was still inside WAKE_SIGNAL_TTL_S,
    # i.e. it silently coupled the two to WAKE_FAIL_GRACE_S == WAKE_SIGNAL_TTL_S
    # holding. Caught by test_status_advertises_the_failure_and_a_new_wol_
    # retracts_it, which runs a compressed grace and so broke that coupling.
    if (not body["up"] and _wake_failed_at
            and (time.monotonic() - _wake_failed_at) < WAKE_FAIL_SIGNAL_TTL_S):
        body["wake_failed"] = True
    elif not body["up"] and _last_wol_at:
        wake_age = time.monotonic() - _last_wol_at
        # Timed on the anchor, OR as long as a campaign still runs: a /wol in
        # the grace re-arms a fresh campaign but keeps the anchor (it dates the
        # boot, hence the shared ETA), so the anchor alone expired `waking` up
        # to a TTL before that campaign ended — every PWA saw "down, nothing in
        # progress" mid-wake (2026-10-06 review). A campaign stopped by the
        # window or by exhaustion is done(), so this adds nothing there.
        campaign_running = _campaign_task is not None and not _campaign_task.done()
        if wake_age < WAKE_SIGNAL_TTL_S or campaign_running:
            body["waking"] = True
            # Sub-second precision matters here: int() truncation alone put up
            # to ~1 s of the observed ~3 s cross-device countdown offset (the
            # adopting device back-dates its anchor by this value).
            body["wake_age_s"] = round(wake_age, 3)
    # WHEN this body was built, on the wall clock (epoch seconds, UTC). The one
    # question neither `age_s` nor the client-side `rt` can answer, and the one
    # that closes a three-occurrence blind spot:
    #
    #   2026-07-31  age=578s then age=6s one second apart — impossible from two
    #               live answers of a single-worker relay. `rt` was added to tell
    #               a thawed probe from a real answer.
    #   2026-08-03  a phone painted a false red carrying age=21447s, an integer
    #               built at 07:01 and delivered at 20:23 — with rt=805ms, i.e.
    #               a FAST transport. So: old body, live round-trip. `rt` had
    #               already cleared the documented suspect (a frozen promise
    #               would have shown rt in the hours), and every other layer is
    #               excluded by construction — HTTP cache (`no-store`), the
    #               service worker (cross-origin passthrough), the localStorage
    #               pre-paint cache (it stores no age at all).
    #
    # `age_s` is a DURATION, so a replayed body carries a plausible-looking one
    # forever. A timestamp is an ABSOLUTE, so the same replay is self-evident:
    # served_at far in the past next to a small rt names the defect without
    # having to guess which layer held the body. Sent in the JSON rather than
    # read from the `Date` header because `Date` is not CORS-safelisted — using
    # it would mean widening Access-Control-Expose-Headers in the Caddyfile.
    body["served_at"] = int(time.time())
    window = current_window()
    if window:
        body["window"] = window
    # Canonical shared boot ETA — served on every /status (cheap) so every open
    # PWA seeds its wake countdown from the same value, synced across devices.
    body["eta_s"] = _current_eta_s()
    note_usage(clean_cid(request.headers.get("x-client-id")),
               request.headers.get("user-agent"), client_ip(request))
    _log_served(body, clean_cid(request.headers.get("x-client-id")))
    return JSONResponse(
        content=body,
        # `private`: this response is gated on the shared X-Token and describes
        # the home's state, so it must never be held by a shared cache and
        # replayed to another client. The PWA fetches with cache:'no-store'
        # anyway, so `public` was buying nothing and risking that.
        headers={"Cache-Control": "private, max-age=5"},
    )


def _send_packets(target_ip: str, pkt: bytes) -> None:
    # Blocking (PACKET_GAP_S sleeps) — call from a thread, never the event loop.
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    try:
        for i in range(PACKET_REPEATS):
            s.sendto(pkt, (target_ip, TARGET_PORT))
            if i < PACKET_REPEATS - 1:
                time.sleep(PACKET_GAP_S)
    finally:
        s.close()


def _resolve_and_send() -> bool:
    # DNS re-resolved on every burst: a campaign outlives a single request, and
    # a transient DNS failure must not kill the remaining bursts.
    target_ip = resolve_target()
    if target_ip is None:
        return False
    _send_packets(target_ip, magic_packet(ALLOWED_MAC))
    return True


def _home_up_fresh() -> bool:
    # A verdict worth trusting: UP and within the stale ceiling. Mirrors what
    # /status itself is willing to serve as green. A fresh heartbeat is the
    # strongest form — the first post-WoL beat ends a wake campaign to the
    # second, no poll needed.
    if _hb_fresh():
        return _hb_up
    return (_status_cache.last_state is True
            and (time.monotonic() - _status_cache.last_success_at) <= STATUS_CACHE_STALE_S)


async def _wake_campaign() -> None:
    armed_at = time.monotonic()
    armed_in_window = _in_uptime_window()
    for delay in WOL_CAMPAIGN_DELAYS_S:
        await asyncio.sleep(max(0.0, delay - (time.monotonic() - armed_at)))
        t = int(time.monotonic() - armed_at)
        if _home_up_fresh():
            logger.info("wake campaign: home answered — stopping (t+%ds)", t)
            return
        if armed_in_window and not _in_uptime_window():
            logger.info("wake campaign: uptime window closed — stopping (t+%ds), "
                        "no re-wake after a scheduled shutdown", t)
            return
        if await asyncio.to_thread(_resolve_and_send):
            logger.info("wake campaign: re-sent magic packets (t+%ds)", t)
        else:
            logger.warning("wake campaign: dns resolution failed (t+%ds) — burst skipped", t)
    logger.info("wake campaign: exhausted after %d bursts, home still not seen up",
                len(WOL_CAMPAIGN_DELAYS_S))
    global _campaign_in_grace
    _campaign_in_grace = True
    # Exhausting the bursts is NOT yet a failure: the last one fires at +90 s and
    # a J5005 takes ~80 s to serve, so the home may well answer just after. Give
    # it until the wake signal itself expires before saying the wake failed —
    # (WAKE_FAIL_GRACE_S, = the wake-signal TTL) before saying the wake failed.
    global _wake_failed_at
    deadline = armed_at + WAKE_FAIL_GRACE_S
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            break
        await asyncio.sleep(min(5.0, left))
        if _home_up_fresh():
            logger.info("wake campaign: home answered during the grace period "
                        "(t+%ds)", int(time.monotonic() - armed_at))
            return
    if _home_up_fresh():
        return
    # The one signal every open PWA needs and none of them could compute: the
    # device that tapped only learns this from its own 5-min client timeout, and
    # the others never learned it at all (two phones in the same room, one red
    # one blue). Served by /status so they agree, and so the family is told at
    # t+150 s instead of t+300 s.
    _wake_failed_at = time.monotonic()
    logger.warning("wake campaign: FAILED — home never came up (t+%ds)",
                   int(_wake_failed_at - armed_at))


def _arm_campaign() -> None:
    # Runs on the event loop (via call_soon_threadsafe from the /wol thread).
    global _campaign_task, _campaign_in_grace
    if _campaign_task is not None and not _campaign_task.done():
        if not _campaign_in_grace:
            return  # single campaign — concurrent triggers attach to it
        # The running campaign has no bursts left and is only waiting to call
        # the wake failed. Attaching a NEW tap to it would give that tap no
        # re-sends at all, and let the old deadline re-raise wake_failed a few
        # seconds after /wol retracted it. Replace it with a fresh campaign.
        _campaign_task.cancel()
    _campaign_in_grace = False
    if _home_up_fresh():
        return  # waking an up home arms nothing (packets already sent are a no-op)
    _campaign_task = asyncio.create_task(_wake_campaign())
    logger.info("wake campaign: armed (bursts at +%s s)",
                "/".join(str(int(d)) for d in WOL_CAMPAIGN_DELAYS_S))


@app.post("/wol")
def wol(req: WolReq, request: Request, x_token: str = Header(...)):
    ip = client_ip(request)
    if rate_limited(ip):
        # One line per IP and window, not per request: a flood we are capping
        # must not fill the journal it is capped to protect (same reasoning as
        # /status, 2026-08-23). The count of dropped lines rides on the next one.
        if _note_429(ip):
            logger.warning("wol ip=%s status=429 reason=rate_limit suppressed=%d",
                           ip, _wol_429_suppressed.pop(ip, 0))
        raise HTTPException(status_code=429, detail="rate limited")
    # Constant-time comparison defeats timing-based brute-force on the
    # token (a regular `!=` short-circuits on the first byte mismatch
    # and leaks length / prefix information through response timing).
    if not token_ok(x_token, SHARED_TOKEN):
        logger.warning("wol ip=%s device=%s cid=%s status=401 reason=bad_token", ip,
                       device_class(request.headers.get("user-agent")),
                       clean_cid(request.headers.get("x-client-id")))
        raise HTTPException(status_code=401, detail="bad token")
    if req.mac.lower() != ALLOWED_MAC:
        logger.warning("wol ip=%s status=403 reason=mac_not_allowed", ip)
        raise HTTPException(status_code=403, detail="mac not allowed")
    target_ip = resolve_target()
    if target_ip is None:
        logger.error("wol ip=%s status=502 reason=dns_resolution_failed", ip)
        raise HTTPException(status_code=502, detail="dns resolution failed")
    _send_packets(target_ip, magic_packet(req.mac))
    if _loop is not None:
        _loop.call_soon_threadsafe(_arm_campaign)
    global _last_wol_at, _wake_pending
    # Anchor the boot-time measurement to the FIRST POST of a wake cycle. The
    # PWA no longer retries (v8.47: the campaign re-sends server-side), but
    # several POSTs still land in one cycle — other family devices, the AM5
    # logon task. If each reset the anchor, boot_ms (_poll_home_and_update)
    # would measure only the last-POST->up gap instead of the true ~75 s boot,
    # dragging the shared eta_s far below reality. Reset only for a genuinely new cycle:
    # none pending, or the pending one is older than the wake-signal TTL (a
    # stale/failed wake). Also keeps wake_age_s anchored for cross-device adopt.
    now = time.monotonic()
    if not _wake_pending or (now - _last_wol_at) > WAKE_SIGNAL_TTL_S:
        _last_wol_at = now
    _wake_pending = True
    # A fresh attempt retracts the previous verdict: no PWA may paint this new
    # wake red on the strength of the last one. Cleared here rather than in
    # _arm_campaign, which returns early when a campaign is already running.
    global _wake_failed_at
    _wake_failed_at = 0.0
    logger.info("wol ip=%s device=%s cid=%s status=200", ip,
                device_class(request.headers.get("user-agent")),
                clean_cid(request.headers.get("x-client-id")))
    # No "to": the resolved target is the home's public IP. No client reads it,
    # and a reply to a family PWA (or a leaked token) has no reason to carry it
    # (2026-10-06 review).
    return {"sent": True, "port": TARGET_PORT, "repeats": PACKET_REPEATS}
