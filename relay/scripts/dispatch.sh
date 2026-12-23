#!/usr/bin/env bash
# dispatch.sh — router for SSH GitOps commands on the relay VM.
#
# Installed as a forced-command in ~deploy/.ssh/authorized_keys, reads
# $SSH_ORIGINAL_COMMAND (set by sshd) and routes it to a STATIC
# whitelist of subcommands. No free-form parsing, no user-supplied
# arguments.
#
# Usage from the deploying host (via SSH alias `wol-relay-deploy`):
#   ssh wol-relay-deploy push-app          # stdin → /tmp/wol-relay-staging/app.py
#   ssh wol-relay-deploy push-caddyfile    # stdin → /tmp/wol-relay-staging/Caddyfile
#   ssh wol-relay-deploy apply             # install app.py + Caddyfile, restart wol-relay, reload caddy
#   ssh wol-relay-deploy push-window       # stdin (1 line HH:MM-HH:MM) → staging
#   ssh wol-relay-deploy apply-window      # install /opt/wol-relay/window (hot, no restart)
#   ssh wol-relay-deploy status            # systemctl is-active wol-relay caddy + boot_id, up since, reboot required
#   ssh wol-relay-deploy reboot            # WRITE: reboot the VM in 15 s, detached; refused while `upgrade` runs
#   ssh wol-relay-deploy scripts-manifest  # sha256 of the root-installed scripts (bootstrap done? see scripts-drift.sh)
#   ssh wol-relay-deploy bootstrap-log     # newest remote bootstrap run + installed commit (read-only;
#                                          #   the run itself is NOT a route here: see bootstrap-pull.sh)
#   ssh wol-relay-deploy health            # curl http://127.0.0.1:8000/health
#   ssh wol-relay-deploy logs-wol-relay [500|3000]  # journalctl tail, read-only
#                                          #   (defaut 100 lignes ~= 5 jours)
#   ssh wol-relay-deploy logs-caddy [500|3000]      # journalctl tail, read-only
#                                          #   (defaut 100 lignes ~= 70 min)
#   ssh wol-relay-deploy log-footprint     # journald size + log dirs + df (read-only)
#   ssh wol-relay-deploy upgrade-watch     # pending OS updates + who installs them (read-only)
#   ssh wol-relay-deploy upgrade           # WRITE: apt update + dist-upgrade, detached, no reboot
#   ssh wol-relay-deploy upgrade-log       # newest upgrade run log + running/finished (read-only)
#   ssh wol-relay-deploy push-lock-wol-relay  # stdin (hashed lock) → staging, grammar-checked
#   ssh wol-relay-deploy push-lock-pock-sync  # idem for the pock-sync venv
#   ssh wol-relay-deploy apply-locks       # install the staged lock(s) to /opt/wol-relay/locks
#   ssh wol-relay-deploy venv-versions     # Python venvs vs their lock: drift (read-only)
#   ssh wol-relay-deploy venv-upgrade      # WRITE: sync both venvs to their lock, health check, rollback; detached
#   ssh wol-relay-deploy venv-upgrade-log  # newest venv upgrade log + running/finished (read-only)
#   ssh wol-relay-deploy port-audit <host>.duckdns.org  # TCP ports of the home seen from the Internet (read-only)
#
# home-watch (external homelab monitor, content pushed in from the private
# knowledge-base repo — never stored here):
#   ssh wol-relay-deploy push-home-watch   # stdin → staging (the script only)
#   ssh wol-relay-deploy apply-home-watch  # install the script + enable home-watch.timer
#   ssh wol-relay-deploy home-watch-status # timer active + next run (read-only)
#   ssh wol-relay-deploy logs-home-watch   # journalctl -u home-watch -n 100 (read-only)
#   ssh wol-relay-deploy push-copronome-watch   # idem for the 24/7 Copronome probe
#   ssh wol-relay-deploy apply-copronome-watch  # install + enable copronome-watch.timer
#   ssh wol-relay-deploy copronome-watch-status # timer active + next run + last result (read-only)
#   ssh wol-relay-deploy logs-copronome-watch   # journalctl -u copronome-watch -n 100 (read-only)
#
# pock-sync (per-app JSON blob store, code in the public repo Jqh63/pock
# under sync/ — deployed by that repo's sync/deploy.sh):
#   ssh wol-relay-deploy push-pock-sync-app      # stdin → staging app.py
#   ssh wol-relay-deploy apply-pock-sync         # install + restart pock-sync
#   ssh wol-relay-deploy pock-sync-status        # is-active + /pock/health (read-only)
#   ssh wol-relay-deploy logs-pock-sync          # journalctl -u pock-sync -n 100 (read-only)
#   ssh wol-relay-deploy pock-dump               # tar of /var/lib/pock-sync → stdout (read-only,
#                                                #   pulled daily by the home server for backup)
#
# pat-offsite (encrypted patrimoine backup pushed by the home server —
# knowledge-base ADR 2026-06-12, blobs opaque to this VM by construction):
#   ssh wol-relay-deploy pat-receive daily       # stdin (age blob) → ~deploy/pat-offsite, keep 7
#   ssh wol-relay-deploy pat-receive weekly      # idem, keep 4
#   ssh wol-relay-deploy pat-list                # list stored blobs (read-only)
#   ssh wol-relay-deploy pat-dump-latest         # newest blob → stdout (restore path, read-only)
#
# secrets-offsite (encrypted escrow of the home server's UNVERSIONED secret
# files — knowledge-base BACKLOG "Gestion des mots de passe et des secrets",
# volet 3. Deliberately NOT folded into pat-offsite: separate age recipient,
# separate rotation, and a name that says what it holds — `pat-` was read as
# "Personal Access Token" once, and discoverability IS an escrow's job):
#   ssh wol-relay-deploy secrets-receive daily   # stdin (age blob) → ~deploy/secrets-offsite, keep 7
#   ssh wol-relay-deploy secrets-receive weekly  # idem, keep 4
#   ssh wol-relay-deploy secrets-list            # list stored blobs (read-only)
#   ssh wol-relay-deploy secrets-dump-latest     # newest blob → stdout (restore path, read-only)
#
# env-escrow (the secret files placed BY HAND on this VM — the escrow in the
# other direction, VM → home; script and rationale in env-escrow.sh):
#   ssh wol-relay-deploy env-manifest            # names + sizes + mtimes, never a value (read-only)
#   ssh wol-relay-deploy env-dump                # jobs key only: tar | age → stdout (read-only)
#
# reverse-SSH out-of-band fallback (knowledge-base ADR 2026-06-05 — the
# endpoint the admin uses when the home server's WireGuard container is down):
#   ssh wol-relay-deploy tunnel-status           # listener + omvtunnel sessions (read-only)
#   ssh wol-relay-deploy tunnel-reap             # drop stale sessions holding the listener
#
# Standard usage pattern: `relay/scripts/deploy.sh` on the deploying host
# pipes the 3 push commands from the local repo, then triggers apply.
# home-watch is deployed analogously by knowledge-base's deploy-home-watch.sh.
#
# systemd units are NOT deployable here (scan finding F8, 2026-09-27): a unit
# is root-equivalent, so wol-relay.service and home-watch.{service,timer} are
# installed by bootstrap-wol-relay.sh, pock-sync.service by the pock repo's
# bootstrap-pock-sync.sh. The former push-*-service routes are kept as no-ops
# that drain stdin, so a client not yet updated keeps deploying its code.
#
# Key roles (knowledge-base BACKLOG finding F7, 2026-10-02). The forced
# command in authorized_keys passes the role as $1, never the client:
#   (none)  the deploy key — every route below EXCEPT pock-dump, pat-receive,
#           secrets-receive (refused since step 3, 2026-10-02) and env-dump.
#   jobs    the home server's ROOT backup jobs — only pock-dump, pat-receive,
#           secrets-receive, env-dump and env-manifest. Same unix user, distinct key: the deploy key
#           also sits in the home server's code-server sandbox, which must not
#           be able to push fake blobs and rotate the real backups away.
#
# Security by construction:
#   - Static enum whitelist (no regex, no glob, no free args).
#   - To extend, edit this file in a reviewed PR.
#   - Push commands accept stdin but write to /tmp/wol-relay-staging/
#     (fixed path, outside any sensitive directory).
#   - apply delegates to sudo with a minimal sudoers file — exact verbs,
#     and nothing received on stdin ever runs as root (see sudoers.deploy).

set -euo pipefail

# Role gate — runs before anything else, staging dir included.
case "${1:-}" in
  "")
    # Step 3 of F7: the backup verbs belong to the jobs key alone. The restore
    # verbs (*-dump-latest, *-list) stay here: they only read.
    case "${SSH_ORIGINAL_COMMAND:-}" in
      pock-dump|"pat-receive "*|"secrets-receive "*|env-dump)
        echo "dispatch.sh: '${SSH_ORIGINAL_COMMAND}' is reserved to the jobs key" >&2
        exit 64
        ;;
    esac
    ;;
  jobs)
    case "${SSH_ORIGINAL_COMMAND:-}" in
      pock-dump|"pat-receive daily"|"pat-receive weekly"|"secrets-receive daily"|"secrets-receive weekly"|env-dump|env-manifest) ;;
      *)
        echo "dispatch.sh[jobs]: command not allowed for this key: '${SSH_ORIGINAL_COMMAND:-}'" >&2
        echo "Expected: pock-dump, pat-receive {daily,weekly}, secrets-receive {daily,weekly}, env-dump, env-manifest." >&2
        exit 64
        ;;
    esac
    ;;
  *)
    echo "dispatch.sh: unknown key role '$1'" >&2
    exit 64
    ;;
esac

STAGING_DIR="/tmp/wol-relay-staging"
CADDYFILE_LIVE="/etc/caddy/Caddyfile"
SCRIPTS_DIR="/opt/wol-relay/scripts"
mkdir -p "$STAGING_DIR"
# /tmp is shared: root installs whatever sits here (sudoers pins the paths), so
# a directory squatted by another local user would let them swap the files
# between push and apply. Refuse unless it is ours and not a symlink.
if [[ -L "$STAGING_DIR" || ! -O "$STAGING_DIR" ]]; then
  echo "dispatch.sh: $STAGING_DIR is not a directory owned by $(id -un) — refusing" >&2
  exit 70
fi

# This VM runs on UTC; the home server it watches — and the admin reading
# these logs — live in Europe/Paris. journalctl stamps lines in the VM's
# zone, and its arg vector is pinned in sudoers, so the timestamps cannot
# be re-zoned here. Print the live offset instead, ahead of every tail.
# Not cosmetic: reading a UTC tail as local time once inverted a whole
# diagnosis (2026-07-26 — a clean auto-shutdown read as a 2 h overshoot,
# because the relay's "home DOWN" line sat 2 h off the server's own log).
journal_banner() { # <unit> [line count, default 100]
  printf '=== journalctl -u %s (last %s) — VM clock %s | Europe/Paris %s ===\n' \
    "$1" "${2:-100}" "$(date '+%H:%M %Z')" "$(TZ=Europe/Paris date '+%H:%M %Z')"
}

# An apply-* route empties what it consumed, WHATEVER its outcome: a staged
# file left behind would be installed by a later bare `apply` — stale, or
# truncated by a push whose connection dropped (the remote `cat` sees a plain
# end of file either way). No fresh push ⇒ "missing", never a silent leftover.
purge_staged_on_exit() { # <file>...
  local f; PURGE=()
  for f in "$@"; do PURGE+=("$STAGING_DIR/$f"); done
  trap 'rm -f -- "${PURGE[@]}"' EXIT
}

case "${SSH_ORIGINAL_COMMAND:-}" in
  push-app)
    cat > "$STAGING_DIR/app.py"
    echo "[push-app] OK ($(wc -c < "$STAGING_DIR/app.py") bytes)"
    ;;
  push-caddyfile)
    cat > "$STAGING_DIR/Caddyfile"
    echo "[push-caddyfile] OK ($(wc -c < "$STAGING_DIR/Caddyfile") bytes)"
    ;;
  push-service|push-home-watch-service|push-home-watch-timer|push-pock-sync-service)
    # Retired (F8): a unit pushed here ran as root. Drain stdin so the old
    # client's pipe closes cleanly, stage nothing, and say where units live now.
    cat > /dev/null
    echo "[${SSH_ORIGINAL_COMMAND}] IGNORED — systemd units are installed by the bootstrap scripts, not the deploy channel. Update the calling deploy script."
    ;;
  push-home-watch)
    cat > "$STAGING_DIR/home-watch.sh"
    echo "[push-home-watch] OK ($(wc -c < "$STAGING_DIR/home-watch.sh") bytes)"
    ;;
  push-copronome-watch)
    cat > "$STAGING_DIR/copronome-watch.sh"
    echo "[push-copronome-watch] OK ($(wc -c < "$STAGING_DIR/copronome-watch.sh") bytes)"
    ;;
  push-window)
    # Scheduled-uptime window, single line on stdin ("HH:MM-HH:MM" or
    # "HHhMM-HHhMM"). Strictly validated BEFORE staging: the only free-form
    # input this route accepts is a value matching the time-window shape,
    # so the static-enum property of the whitelist is preserved in spirit.
    IFS= read -r line || true
    if ! [[ "$line" =~ ^([01]?[0-9]|2[0-3])[h:][0-5][0-9]-([01]?[0-9]|2[0-3])[h:][0-5][0-9]$ ]]; then
      echo "[push-window] FAIL — want HH:MM-HH:MM or HHhMM-HHhMM, got: '$line'" >&2
      exit 65
    fi
    printf '%s\n' "$line" > "$STAGING_DIR/window"
    echo "[push-window] OK ($line)"
    ;;
  apply-window)
    # Installs the staged window for app.py's current_window() — picked up
    # on the next /status poll (mtime re-read), no service restart needed.
    if [[ ! -s "$STAGING_DIR/window" ]]; then
      echo "[apply-window] FAIL — $STAGING_DIR/window missing or empty. Run push-window first." >&2
      exit 1
    fi
    sudo /usr/bin/install -o wol -g wol -m 0644 "$STAGING_DIR/window" /opt/wol-relay/window
    echo "[apply-window] OK — live on next /status poll ($(cat "$STAGING_DIR/window"))"
    ;;
  apply)
    # Pre-condition: the 2 staged files must exist. The unit is not part of
    # the deploy channel (F8) — bootstrap-wol-relay.sh installs it.
    for f in app.py Caddyfile; do
      if [[ ! -s "$STAGING_DIR/$f" ]]; then
        echo "[apply] FAIL — $STAGING_DIR/$f missing or empty. Run push-* first." >&2
        exit 1
      fi
    done
    purge_staged_on_exit app.py Caddyfile Caddyfile.prev
    # Keep the live Caddyfile: a reload that refuses the new one leaves Caddy
    # running on the old config, but the bad file would sit in /etc/caddy and
    # take the site down at the next restart. Put the previous one back through
    # the same pinned install (no new sudoers entry).
    cp "$CADDYFILE_LIVE" "$STAGING_DIR/Caddyfile.prev" 2>/dev/null || rm -f "$STAGING_DIR/Caddyfile.prev"
    sudo /usr/bin/install -o wol -g wol -m 0644 "$STAGING_DIR/app.py" /opt/wol-relay/app.py
    sudo /usr/bin/install -m 0644 "$STAGING_DIR/Caddyfile" /etc/caddy/Caddyfile
    sudo /bin/systemctl restart wol-relay
    if ! sudo /bin/systemctl reload caddy; then
      if [[ -s "$STAGING_DIR/Caddyfile.prev" ]]; then
        mv "$STAGING_DIR/Caddyfile.prev" "$STAGING_DIR/Caddyfile"
        sudo /usr/bin/install -m 0644 "$STAGING_DIR/Caddyfile" /etc/caddy/Caddyfile
        echo "[apply] FAIL — caddy refused the new Caddyfile: previous one rolled back, caddy still on the old config (wol-relay WAS restarted on the new app.py). See: logs-caddy" >&2
      else
        echo "[apply] FAIL — caddy refused the new Caddyfile and no previous one could be read: /etc/caddy/Caddyfile is the refused file. See: logs-caddy" >&2
      fi
      exit 1
    fi
    echo "[apply] OK — wol-relay restarted, caddy reloaded"
    ;;
  status)
    # Read-only, no sudo. boot_id changes at every boot: compare it across a
    # `reboot` to prove the VM really came back (a green `health` taken before
    # the shutdown proves nothing). reboot-required is written by apt hooks.
    rc=0; /bin/systemctl is-active wol-relay caddy || rc=$?
    echo "boot_id: $(cat /proc/sys/kernel/random/boot_id)"
    echo "up since: $(uptime -s)"
    if [ -e /var/run/reboot-required ]; then echo "reboot required: YES"; else echo "reboot required: no"; fi
    exit "$rc"
    ;;
  reboot)
    # WRITE: reboot the VM. Detached on purpose: a transient timer fires in
    # 15 s, so this SSH session returns cleanly before the shutdown. Refused
    # while upgrade-run.sh holds its lock (a reboot inside dpkg breaks the
    # system). Prove the return: `status` again (boot_id must differ) + `health`.
    if [ -d /home/deploy/upgrade-logs ] && ! flock -n /home/deploy/upgrade-logs/.lock true 2>/dev/null; then
      echo "[reboot] REFUSED: an OS upgrade is running — wait for 'state: finished' in upgrade-log" >&2
      exit 75
    fi
    echo "[reboot] boot_id before: $(cat /proc/sys/kernel/random/boot_id)"
    # Path pinned HERE on purpose: this argv must match sudoers verbatim.
    sudo /usr/bin/systemd-run --on-active=15 --unit=relay-reboot /bin/systemctl reboot
    echo "[reboot] scheduled in 15 s. Prove the return: ssh wol-relay-deploy status (boot_id must differ) + health"
    ;;
  scripts-manifest)
    # READ: sha256 of the root-installed scripts. Merging a change to one of
    # them changes nothing here until bootstrap-wol-relay.sh is rerun on the
    # VM; relay/scripts/scripts-drift.sh compares this list to origin/main.
    # sudoers.deploy is not listed: /etc/sudoers.d is root-only by design.
    cd "$SCRIPTS_DIR" && sha256sum -- *.sh
    ;;
  bootstrap-log)
    # Read-only: outcome of the newest bootstrap-pull.sh run. That script is
    # reached through the `relayboot` account only — never from this file.
    echo "[bootstrap-log] installed: $(head -c 64 /var/lib/relay-bootstrap/installed-sha 2>/dev/null | tr -cd '0-9a-f' || true)"
    latest="$(ls -1t /var/log/relay-bootstrap/*.log 2>/dev/null | head -1 || true)"
    if [ -z "$latest" ]; then echo "[bootstrap-log] no remote bootstrap run recorded yet"; exit 0; fi
    echo "[bootstrap-log] $latest"
    tail -n 60 "$latest"
    ;;
  health)
    /usr/bin/curl -fsS http://127.0.0.1:8000/health
    ;;
  logs-wol-relay|"logs-wol-relay 500"|"logs-wol-relay 3000")
    # Read-only journal tail. journalctl needs sudo because the `deploy`
    # user isn't in the systemd-journal group; the sudoers entry pins
    # the exact arg vector (no user-controlled flags, fixed -n 100).
    # Optional wider window. Deliberately NOT a parsed argument: each depth is
    # a LITERAL case pattern, like `pat-receive daily|weekly`, so the static-enum
    # property holds (no free args reaching sudo) and every resulting argv is
    # pinned verbatim in sudoers — no glob, per this file's isolation model.
    #
    # No filtering here on purpose. A `grep device=` view was proposed (PR #96,
    # closed): measured on the real journal, it removed 58 lines out of 100 —
    # including the `home declares UP/DOWN` heartbeats and the wake campaigns,
    # i.e. exactly the lines needed to reconstruct an auto-shutdown timeline
    # (2026-07-26). THIS unit's journal carries no access-log noise to filter
    # out — the access log added in 2026-08 lives on the `caddy` unit and skips
    # /heartbeat, which is what keeps both journals' retention intact.
    n="${SSH_ORIGINAL_COMMAND#logs-wol-relay}"; n="${n# }"; n="${n:-100}"
    journal_banner wol-relay "$n"
    sudo /usr/bin/journalctl -u wol-relay -n "$n" --no-pager
    ;;
  logs-caddy|"logs-caddy 500"|"logs-caddy 3000")
    # Same literal-enum shape as logs-wol-relay above: each depth is its own
    # case pattern and its own pinned argv in sudoers — no parsed argument ever
    # reaches sudo, so the static-enum property of this forced command holds.
    #
    # Why depth exists here (2026-08-21): the PWA's paint journal showed two
    # /status probes dying at ~8 s on a cold 4G handshake at 09:21 CEST, and the
    # question "did they reach Caddy at all, or die in TLS?" could only be
    # answered on THIS unit — the wol-relay unit sees nothing that Caddy didn't
    # pass on. Read at 16:11, the fixed 100 lines reached back only to ~15:00:
    # the evidence had scrolled off while the route that needed it (logs-wol-relay)
    # had 3000 all along. Measured on the real journal, 100 lines ≈ 70 min, so
    # 3000 ≈ 35 h — comfortably past a full uptime window.
    n="${SSH_ORIGINAL_COMMAND#logs-caddy}"; n="${n# }"; n="${n:-100}"
    journal_banner caddy "$n"
    sudo /usr/bin/journalctl -u caddy -n "$n" --no-pager
    ;;
  upgrade-watch)
    # What OS updates are pending on this VM, and who will install them.
    # Counterpart of the home server's `host-upgrade-watch`: until 2026-09-17
    # this VM — the most exposed machine of the ecosystem — had no update
    # visibility at all short of an IAP SSH session.
    #
    # No sudo: `apt-get -s dist-upgrade` simulates as a plain user, so this
    # route adds ZERO privileged surface. Exit 0 compliant / 2 manual gesture
    # pending / 3 could not measure — an unmeasured VM is never a green light.
    exec /opt/wol-relay/scripts/upgrade-watch.sh
    ;;
  upgrade)
    # WRITE: install pending OS updates (apt update + dist-upgrade, options
    # pinned in sudoers), then health-check the relay. Detached so an SSH drop
    # never interrupts dpkg; never reboots, never restarts a service. Meant to
    # be run with somebody watching — read the outcome with `upgrade-log`.
    setsid nohup /opt/wol-relay/scripts/upgrade-run.sh </dev/null >/dev/null 2>&1 &
    echo "[upgrade] started detached (pid=$!). Read the outcome: ssh wol-relay-deploy upgrade-log"
    ;;
  upgrade-log)
    # Read-only: the newest upgrade run log (running or finished), or says none.
    latest="$(ls -1t /home/deploy/upgrade-logs/*.log 2>/dev/null | head -1 || true)"
    if [ -z "$latest" ]; then echo "[upgrade-log] no upgrade run recorded yet"; exit 0; fi
    echo "[upgrade-log] $latest"
    if flock -n /home/deploy/upgrade-logs/.lock true 2>/dev/null; then
      echo "[upgrade-log] state: finished"
    else
      echo "[upgrade-log] state: RUNNING"
    fi
    tail -n 60 "$latest"
    ;;
  push-lock-wol-relay|push-lock-pock-sync)
    # Hashed lock of a venv (relay/scripts/requirements-<venv>.lock). Checked
    # against the grammar venv-run.sh enforces BEFORE staging — pins + sha256
    # hashes only, no pip option — and checked again by root before pip reads
    # it. Not root-equivalent: pip installs it as the venv's service user.
    v="${SSH_ORIGINAL_COMMAND#push-lock-}"
    cat > "$STAGING_DIR/requirements-$v.lock.new"
    if ! bash /opt/wol-relay/scripts/venv-run.sh lint "$STAGING_DIR/requirements-$v.lock.new" >&2; then
      rm -f "$STAGING_DIR/requirements-$v.lock.new"
      echo "[push-lock-$v] FAIL — not a hashed lock (see lines above), nothing staged" >&2
      exit 65
    fi
    mv "$STAGING_DIR/requirements-$v.lock.new" "$STAGING_DIR/requirements-$v.lock"
    echo "[push-lock-$v] OK ($(grep -cE '^[A-Za-z0-9].*==' "$STAGING_DIR/requirements-$v.lock") pins)"
    ;;
  apply-locks)
    # Installs whatever lock is staged (one or both). The venvs only move on
    # venv-upgrade: deploy.sh chains it when venv-versions reports a drift.
    n=0
    if [[ -s "$STAGING_DIR/requirements-wol-relay.lock" ]]; then
      sudo /usr/bin/install -m 0644 "$STAGING_DIR/requirements-wol-relay.lock" /opt/wol-relay/locks/requirements-wol-relay.lock
      n=$((n + 1))
    fi
    if [[ -s "$STAGING_DIR/requirements-pock-sync.lock" ]]; then
      sudo /usr/bin/install -m 0644 "$STAGING_DIR/requirements-pock-sync.lock" /opt/wol-relay/locks/requirements-pock-sync.lock
      n=$((n + 1))
    fi
    if [ "$n" -eq 0 ]; then echo "[apply-locks] FAIL — no staged lock. Run push-lock-* first." >&2; exit 1; fi
    echo "[apply-locks] OK — $n lock(s) installed; venvs move on venv-upgrade"
    ;;
  venv-versions)
    # Read-only: installed packages of the two Python venvs (wol-relay,
    # pock-sync) against their lock. Root script pinned in sudoers, pip itself
    # runs as the service user. Exit 0 in sync / 2 drift / 3 unmeasured.
    exec sudo /opt/wol-relay/scripts/venv-run.sh report
    ;;
  venv-upgrade)
    # WRITE: sync both venvs to their lock (hashes required, no resolution),
    # restart each service, health check, roll back to the previous freeze on KO. Detached so an SSH
    # drop never leaves a venv half-installed. Read: venv-upgrade-log.
    setsid nohup sudo -n /opt/wol-relay/scripts/venv-run.sh upgrade </dev/null >/dev/null 2>&1 &
    echo "[venv-upgrade] started detached (pid=$!). Read the outcome: ssh wol-relay-deploy venv-upgrade-log"
    ;;
  venv-upgrade-log)
    # Read-only: newest venv upgrade log (root-owned dir, world-readable).
    latest="$(ls -1t /var/log/venv-run/*.log 2>/dev/null | head -1 || true)"
    if [ -z "$latest" ]; then echo "[venv-upgrade-log] no venv upgrade recorded yet"; exit 0; fi
    echo "[venv-upgrade-log] $latest"
    if grep -q '^VERDICT:' "$latest"; then echo "[venv-upgrade-log] state: finished"; else echo "[venv-upgrade-log] state: RUNNING (or interrupted)"; fi
    tail -n 80 "$latest"
    ;;
  "port-audit "*)
    # External port inventory of the home server (knowledge-base BACKLOG
    # "Test de pénétration", network side): this VM is the only observation
    # point outside the home NAT. The target is the caller's argument because
    # the home domain never lives in this public repo — so it is validated
    # HERE, shape-only like push-window: a duckdns.org name made of lowercase
    # labels, nothing else (no IP, no option, no shell metacharacter can pass).
    # No sudo: plain connect() probes, see port-audit.sh.
    target="${SSH_ORIGINAL_COMMAND#port-audit }"
    if ! [[ "$target" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*\.duckdns\.org$ ]]; then
      echo "[port-audit] FAIL — want <name>.duckdns.org, got: '$target'" >&2
      exit 65
    fi
    exec /opt/wol-relay/scripts/port-audit.sh "$target"
    ;;
  log-footprint)
    # Janitorial measurement (read-only): journald size + pinned log dirs +
    # disk headroom. Decides whether the e2-micro needs a journald cap
    # (knowledge-base ADR 2026-07-07-housekeeping-janitorial-autonome §6).
    echo "=== JOURNALD ==="
    sudo /usr/bin/journalctl --disk-usage
    echo "=== LOG DIRS (du -shx) ==="
    sudo /usr/bin/du -shx /var/log /var/lib/caddy
    echo "=== DISK ==="
    /bin/df -h /
    ;;
  apply-home-watch)
    # home-watch = external homelab monitor (private content pushed via stdin
    # from the knowledge-base repo). Pre-condition: the staged script exists;
    # its units come from bootstrap-wol-relay.sh (relay/systemd/home-watch.*).
    if [[ ! -s "$STAGING_DIR/home-watch.sh" ]]; then
      echo "[apply-home-watch] FAIL — $STAGING_DIR/home-watch.sh missing or empty. Run push-home-watch first." >&2
      exit 1
    fi
    purge_staged_on_exit home-watch.sh
    sudo /usr/bin/install -T -o homewatch -g homewatch -m 0755 "$STAGING_DIR/home-watch.sh" /opt/home-watch/home-watch.sh
    sudo /bin/systemctl enable --now home-watch.timer
    echo "[apply-home-watch] OK — home-watch.timer enabled"
    ;;
  home-watch-status)
    /bin/systemctl is-active home-watch.timer
    /bin/systemctl list-timers home-watch.timer --no-pager
    ;;
  logs-home-watch)
    journal_banner home-watch
    sudo /usr/bin/journalctl -u home-watch -n 100 --no-pager
    ;;
  apply-copronome-watch)
    # 24/7 probe of the Copronome instance: same model as apply-home-watch
    # (private script via stdin, unit from bootstrap-wol-relay.sh).
    if [[ ! -s "$STAGING_DIR/copronome-watch.sh" ]]; then
      echo "[apply-copronome-watch] FAIL — $STAGING_DIR/copronome-watch.sh missing or empty. Run push-copronome-watch first." >&2
      exit 1
    fi
    purge_staged_on_exit copronome-watch.sh
    sudo /usr/bin/install -T -o homewatch -g homewatch -m 0755 "$STAGING_DIR/copronome-watch.sh" /opt/home-watch/copronome-watch.sh
    sudo /bin/systemctl enable --now copronome-watch.timer
    echo "[apply-copronome-watch] OK — copronome-watch.timer enabled"
    ;;
  copronome-watch-status)
    # Alive at the check level: the last run's result and exit time, not just
    # "the timer exists" (the state file is homewatch-only, 0750).
    /bin/systemctl is-active copronome-watch.timer
    /bin/systemctl list-timers copronome-watch.timer --no-pager
    /bin/systemctl show copronome-watch.service -p Result -p ExecMainStatus -p ExecMainExitTimestamp --no-pager
    ;;
  logs-copronome-watch)
    journal_banner copronome-watch
    sudo /usr/bin/journalctl -u copronome-watch -n 100 --no-pager
    ;;
  push-pock-sync-app)
    cat > "$STAGING_DIR/pock-sync-app.py"
    echo "[push-pock-sync-app] OK ($(wc -c < "$STAGING_DIR/pock-sync-app.py") bytes)"
    ;;
  apply-pock-sync)
    # pock-sync = per-app JSON blob store (code from the public Jqh63/pock
    # repo, pushed via stdin). Pre-condition: the staged app exists; the unit
    # comes from the pock repo's sync/bootstrap-pock-sync.sh.
    if [[ ! -s "$STAGING_DIR/pock-sync-app.py" ]]; then
      echo "[apply-pock-sync] FAIL — $STAGING_DIR/pock-sync-app.py missing or empty. Run push-pock-sync-app first." >&2
      exit 1
    fi
    purge_staged_on_exit pock-sync-app.py
    sudo /usr/bin/install -o pock -g pock -m 0644 "$STAGING_DIR/pock-sync-app.py" /opt/pock-sync/app.py
    sudo /bin/systemctl restart pock-sync
    echo "[apply-pock-sync] OK — pock-sync restarted"
    ;;
  pock-sync-status)
    /bin/systemctl is-active pock-sync
    /usr/bin/curl -fsS http://127.0.0.1:8001/pock/health
    ;;
  logs-pock-sync)
    journal_banner pock-sync
    sudo /usr/bin/journalctl -u pock-sync -n 100 --no-pager
    ;;
  pock-dump)
    # Read-only dump of the blob dir (700 pock:pock, hence sudo with a
    # pinned arg vector). Tar to stdout — the home server pulls this daily
    # and feeds it to its regular backup. Never prints the token.
    sudo /usr/bin/tar -C /var/lib/pock-sync -cf - .
    ;;
  env-manifest)
    # Read-only: which hand-placed secret files exist on this VM (names, sizes,
    # mtimes — never a value), plus every other non-world-readable file, so an
    # unlisted secret shows up. Root script pinned in sudoers.
    sudo /opt/wol-relay/scripts/env-escrow.sh manifest
    ;;
  env-dump)
    # Read-only, jobs key only: the hand-placed secret files, tarred and
    # age-encrypted ON THIS VM for a key that lives off it. The home server
    # pulls it into its regular backup; the channel never carries plaintext.
    sudo /opt/wol-relay/scripts/env-escrow.sh dump
    ;;
  "pat-receive daily"|"pat-receive weekly")
    # Off-site patrimoine backup: the home server PUSHES an age-encrypted
    # blob on stdin. Public-key encryption — the private key never leaves
    # home, so this VM stores ciphertext it cannot read. Two literal case
    # patterns: the static-enum property is preserved (no free args).
    # Stored under ~deploy (no sudo involved), rotation per class.
    class="${SSH_ORIGINAL_COMMAND#pat-receive }"
    dir="$HOME/pat-offsite"
    mkdir -p "$dir" && chmod 700 "$dir"
    f="$dir/pat-$class-$(date -u +%Y%m%dT%H%M%SZ).age"
    cat > "$f.tmp"
    sz=$(wc -c < "$f.tmp")
    # A bare age header is ~200 bytes — anything at or below is a broken pipe.
    if [ "$sz" -le 200 ]; then
      rm -f "$f.tmp"
      echo "ERR payload too small ($sz bytes) — refusing to store" >&2
      exit 65
    fi
    mv "$f.tmp" "$f"
    keep=7; [ "$class" = "weekly" ] && keep=4
    ls -1t "$dir"/pat-"$class"-*.age 2>/dev/null | tail -n +$((keep + 1)) | xargs -r rm -f
    echo "OK $sz bytes -> $(basename "$f")"
    ;;
  pat-list)
    ls -lh "$HOME/pat-offsite" 2>/dev/null || echo "(no backups yet)"
    ;;
  pat-dump-latest)
    # Restore path: newest blob (any class) to stdout. Decryption happens
    # at home with the age private key — the VM never sees cleartext.
    f=$(ls -1t "$HOME/pat-offsite"/pat-*.age 2>/dev/null | head -1 || true)
    [ -n "$f" ] || { echo "ERR no backup stored" >&2; exit 66; }
    cat "$f"
    ;;
  "secrets-receive daily"|"secrets-receive weekly")
    # Off-site escrow of the home server's secret FILES (per-stack .env,
    # /etc/msmtprc, host tokens). Same shape as pat-receive above — two
    # literal case patterns, so the static-enum property holds — but a
    # DISTINCT directory, rotation and age recipient: losing one key must
    # not lose both escrows, and the sender rotates them independently.
    #
    # This VM stores ciphertext it cannot read (public-key age, private key
    # never leaves home). It also cannot check WHAT is inside — so the
    # "expected files are present" control lives at the sending end, which
    # is the only place cleartext exists. All this end can do is refuse a
    # payload too small to be a real archive, which is the failure mode a
    # broken pipe actually produces.
    class="${SSH_ORIGINAL_COMMAND#secrets-receive }"
    dir="$HOME/secrets-offsite"
    mkdir -p "$dir" && chmod 700 "$dir"
    f="$dir/secrets-$class-$(date -u +%Y%m%dT%H%M%SZ).age"
    cat > "$f.tmp"
    sz=$(wc -c < "$f.tmp")
    # A bare age header is ~200 bytes; the real payload is a gzipped tar of
    # ~20 small files, i.e. kilobytes. 500 keeps the floor above the header
    # without pinning a size that legitimate shrinkage could cross.
    if [ "$sz" -le 500 ]; then
      rm -f "$f.tmp"
      echo "ERR payload too small ($sz bytes) — refusing to store" >&2
      exit 65
    fi
    mv "$f.tmp" "$f"
    chmod 600 "$f"
    keep=7; [ "$class" = "weekly" ] && keep=4
    ls -1t "$dir"/secrets-"$class"-*.age 2>/dev/null | tail -n +$((keep + 1)) | xargs -r rm -f
    echo "OK $sz bytes -> $(basename "$f")"
    ;;
  secrets-list)
    ls -lh "$HOME/secrets-offsite" 2>/dev/null || echo "(no escrow stored yet)"
    ;;
  secrets-dump-latest)
    # Restore path: newest blob (any class) to stdout. Decryption happens at
    # home with the secrets age private key — the VM never sees cleartext.
    f=$(ls -1t "$HOME/secrets-offsite"/secrets-*.age 2>/dev/null | head -1 || true)
    [ -n "$f" ] || { echo "ERR no escrow stored" >&2; exit 66; }
    cat "$f"
    ;;
  tunnel-status)
    # Reverse-SSH out-of-band fallback endpoint (knowledge-base ADR
    # 2026-06-05): is the home server's tunnel actually terminated here?
    # Read-only, no sudo — the loopback listener shows up in `ss -lnt` and
    # the session processes in `pgrep -u omvtunnel`. BOTH views on purpose:
    # a listener whose session is gone is precisely the stale state that
    # makes every reconnect fail with "remote port forwarding failed".
    # `ss`/`pgrep` resolved through PATH, not pinned: no sudo is involved
    # here, so nothing depends on the literal path (unlike the sudoers-pinned
    # pkill of tunnel-reap), and a hardcoded /usr/bin would silently turn this
    # read-only view into "(unavailable)" on a differently laid-out image.
    echo "=== loopback listener (want 127.0.0.1:2222) ==="
    ss -lnt 'src 127.0.0.1:2222' || echo "(ss unavailable)"
    echo "=== omvtunnel sessions (sshd) ==="
    pgrep -a -u omvtunnel -f sshd || echo "(none)"
    ;;
  tunnel-reap)
    # Drop every sshd session owned by omvtunnel, freeing the loopback
    # listener. Bounded and recoverable by construction: that user can hold
    # nothing but this tunnel (nologin + permitlisten), and the home server's
    # reverse-ssh-tunnel.service reconnects within its RestartSec.
    #
    # Why this exists: after an abrupt reboot of the home server, its old
    # session survives here until the TCP keepalive expires (~2 h), holding
    # the listener — so the fallback channel, whose only job is to exist
    # during an outage, stays down exactly when it is needed. The keepalive
    # drop-in installed by bootstrap-wol-relay.sh makes that self-healing in
    # ~90 s; this verb is the manual override when it must be immediate.
    # Compter les sshd, PAS tous les process du user : la sortie réelle du
    # 2026-08-18 montre un `systemd --user` + `(sd-pam)` qui survivent à la
    # session. Sans le -f, un reap sans session à tuer verrait before=2,
    # after=2 et rapporterait FAILED alors qu'il n'y avait rien à faire.
    before=$(pgrep -c -u omvtunnel -f sshd || true)
    # Path pinned HERE on purpose: this argv must match sudoers verbatim.
    sudo /usr/bin/pkill -u omvtunnel -f sshd || true
    sleep 2
    after=$(pgrep -c -u omvtunnel -f sshd || true)
    echo "[tunnel-reap] omvtunnel processes: ${before:-0} -> ${after:-0}"
    # Report the RESULT, never a reassuring constant. `pkill` exits 1 both when
    # nothing matched and when sudo refused it, so the process count is the only
    # honest witness: a verb that prints "done" while a missing sudoers entry
    # silently blocked it would be worse than no verb at all.
    if [ "${before:-0}" -eq 0 ]; then
      echo "[tunnel-reap] nothing to reap — no omvtunnel session was registered here"
    elif [ "${after:-0}" -lt "${before:-0}" ]; then
      echo "[tunnel-reap] listener released — the home server reconnects on its own restart timer"
    else
      echo "[tunnel-reap] FAILED: sessions still present. sudoers entry missing or pkill blocked?" >&2
      exit 1
    fi
    ;;
  *)
    echo "dispatch.sh: unknown command '${SSH_ORIGINAL_COMMAND:-}'" >&2
    echo "Expected: push-app, push-caddyfile, apply, push-window, apply-window, status, reboot, scripts-manifest, bootstrap-log, health, logs-wol-relay [500|3000], logs-caddy [500|3000], log-footprint, upgrade-watch, upgrade, upgrade-log, port-audit <host>.duckdns.org," >&2
    echo "          push-home-watch, apply-home-watch, home-watch-status, logs-home-watch," >&2
    echo "          push-copronome-watch, apply-copronome-watch, copronome-watch-status, logs-copronome-watch," >&2
    echo "          push-pock-sync-app, apply-pock-sync, pock-sync-status, logs-pock-sync, pock-dump," >&2
    echo "          pat-receive {daily,weekly}, pat-list, pat-dump-latest," >&2
    echo "          secrets-receive {daily,weekly}, secrets-list, secrets-dump-latest," >&2
    echo "          push-lock-wol-relay, push-lock-pock-sync, apply-locks, venv-versions, venv-upgrade, venv-upgrade-log," >&2
    echo "          env-manifest, env-dump (jobs key)," >&2
    echo "          tunnel-status, tunnel-reap." >&2
    exit 64
    ;;
esac
