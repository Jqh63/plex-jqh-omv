#!/usr/bin/env bash
# bootstrap-wol-relay.sh — one-shot initialisation of the GitOps deploy
# channel on the relay VM.
#
# Run ONCE on the VM after the initial system setup (cf. relay/README.md
# § *Initial deployment*) — installs the `deploy` user, its
# authorized_keys with forced-command, the minimal sudoers, dispatch.sh,
# the Caddy systemd drop-in, and (optionally) seeds the two env file
# templates. Idempotent: re-runnable without breaking existing state.
#
# Optional reverse-SSH fallback endpoint: pass a SECOND argument (path to
# the OMV tunnel public key) to also provision the `omvtunnel` user. That
# user's REVERSE forward is pinned to the VM loopback (127.0.0.1:2222 via
# permitlisten); no shell, no PTY. ⚠️ LOCAL forwards (-L/-D) are NOT blocked:
# `restrict`/no-port-forwarding would also kill the -R (see section 8), and
# permitlisten only bounds -R. So the key can reach VM-loopback services
# (relay :8000, Caddy admin :2019). Accepted risk, 2026-09-28: the private
# key is root-only on the home server, whose root already controls every
# credential this could reach. Revisit if that key ever lives elsewhere.
# It is the VM-side endpoint of the out-of-band SSH fallback
# (admin → VM via IAP → tunnel → OMV sshd) decided in knowledge-base ADR
# 2026-06-05-fallback-ssh-out-of-band-reverse-autossh. Omit the 2nd arg to
# skip it entirely (backward compatible with the deploy-only bootstrap).
#
# Optional "jobs" key (3rd argument, knowledge-base BACKLOG finding F7,
# 2026-10-02): the home server's ROOT backup jobs get their own key, whose
# forced command is `dispatch.sh jobs` — only pock-dump, pat-receive and
# secrets-receive. It shares the `deploy` user (same blob directories, so the
# restore routes keep working) but not the key: the deploy key also lives in
# the less trusted code-server sandbox, which must not be able to overwrite
# the off-site backups. Omitted on a re-run, an already installed jobs key is
# KEPT (re-read from authorized_keys), never silently dropped.
#
# Remote rerun (`--keep-keys` instead of the key paths): used by
# bootstrap-pull.sh, which reruns this script from an approved commit of main.
# The deploy key is re-read from the installed authorized_keys (like the jobs
# key), the omvtunnel endpoint is left as it is. When a jobs key is known, the
# same key is also authorised on a dedicated `relayboot` account whose ONLY
# command is that script — root-owned authorized_keys, own sudoers file, so the
# `deploy` user gains nothing (see bootstrap-pull.sh header).
#
# Prerequisites: this script and the following files must live in the
# SAME directory when invoked (the helper resolves them relative to
# itself):
#   - dispatch.sh
#   - sudoers.deploy
#   - ../systemd/caddy.service.d/wol-relay.conf  (Caddy drop-in)
#   - ../wol-relay.service, ../systemd/{home,copronome}-watch.{service,timer}  (units)
#   - ../caddy.env.example                       (Caddy vars template)
#   - ../wol-relay.env.example                   (FastAPI vars template)
#
# A typical bootstrap sequence is: scp the whole relay/ subtree to
# /tmp/relay-bootstrap/ on the VM, then
#   sudo bash /tmp/relay-bootstrap/scripts/bootstrap-wol-relay.sh \
#        /tmp/wol-relay-deploy.pub
#
# Effects:
#   - Creates user `deploy` (login shell /bin/bash, home /home/deploy)
#   - Installs /etc/sudoers.d/deploy (mode 0440, validated by visudo)
#   - Installs /opt/wol-relay/scripts/dispatch.sh (mode 0755, owner root)
#   - Installs env-escrow.sh + age (routes env-manifest / env-dump); the
#     recipients file /etc/env-escrow.recipients stays an admin gesture
#   - Installs venv-run.sh + the initial venv locks (root-owned; routes venv-*,
#     later locks arrive through push-lock-* / apply-locks)
#   - Installs ~deploy/.ssh/authorized_keys with forced-command pointing
#     to dispatch.sh + hardening flags (no-pty, no-X11-forwarding,
#     no-agent-forwarding, no-port-forwarding)
#   - Installs /etc/systemd/system/caddy.service.d/wol-relay.conf
#     (drop-in for the Caddy unit's EnvironmentFile)
#   - Installs the wol-relay and home-watch systemd units — the ONLY path
#     for them: a unit is root-equivalent, so the deploy key cannot push one
#     (scan finding F8, 2026-09-27). Changed units are try-restarted.
#   - Seeds /etc/caddy/wol-relay.env.example and /etc/wol-relay.env.example
#     IF the runtime files don't exist yet (does NOT overwrite)
#   - Creates /tmp/wol-relay-staging/ (also created by dispatch.sh on
#     each push, but pre-created here for clarity)
#   - (IF a 2nd arg is given) Creates user `omvtunnel` (nologin shell, no
#     sudo) and ~omvtunnel/.ssh/authorized_keys restricted to the single
#     reverse-listener 127.0.0.1:2222 (explicit no-* flags, permitlisten,
#     nologin — NOT `restrict`, see section 8)
#
# Reload note: this script does `systemctl daemon-reload` so the Caddy
# drop-in takes effect. It does NOT restart caddy itself — the operator
# must edit /etc/caddy/wol-relay.env with real values, then
# `systemctl restart caddy`, BEFORE the first deploy.sh run.

set -euo pipefail

# --- authorized_keys rendering (pure functions: sourced by the test bench) ---
DEPLOY_OPTS='no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty'
DEPLOY_CMD='/opt/wol-relay/scripts/dispatch.sh'

# Prints the single ed25519 key of a .pub file, or fails. A file holding zero
# keys (empty extraction) or several (a grep over a multi-line authorized_keys)
# would otherwise end up in an options line with no key, or two keys glued
# together — locking the channel out on the VM that must stay reachable.
read_one_pubkey() { # <path>
  local keys n
  keys="$(grep -oE '^(ssh-ed25519|ecdsa-sha2-nistp256|ssh-rsa) [A-Za-z0-9+/=]+' "$1" || true)"
  n="$(printf '%s' "$keys" | awk 'NF' | wc -l)"
  if [[ "$n" -ne 1 ]]; then
    echo "ERR: $1 must hold exactly one public key, found $n" >&2
    return 1
  fi
  printf '%s\n' "$keys"
}

# True when <authorized_keys> holds exactly <line> and nothing else. Matching
# on the bare key (the former test) kept a stale line forever: a bootstrap
# that tightens the options (permitlisten, no-user-rc…) never rewrote it
# (2026-10-06 review).
auth_file_is() { # <authorized_keys> <expected line>
  [[ -f "$1" ]] && [[ "$(cat "$1")" == "$2" ]]
}

# Prints the jobs key already installed in <authorized_keys>, if any.
existing_jobs_key() { # <authorized_keys>
  [[ -f "$1" ]] || return 0
  awk -v c="command=\"$DEPLOY_CMD jobs\"," 'index($0, c) == 1' "$1" \
    | grep -oE '(ssh-ed25519|ecdsa-sha2-nistp256|ssh-rsa) [A-Za-z0-9+/=]+' || true
}

# Prints the deploy key already installed in <authorized_keys>, if any: the
# line whose forced command is dispatch.sh WITHOUT a role.
existing_deploy_key() { # <authorized_keys>
  [[ -f "$1" ]] || return 0
  awk -v c="command=\"$DEPLOY_CMD\"," 'index($0, c) == 1' "$1" \
    | grep -oE '(ssh-ed25519|ecdsa-sha2-nistp256|ssh-rsa) [A-Za-z0-9+/=]+' || true
}

# Prints the desired ~relayboot/.ssh/authorized_keys. `restrict` = no pty, no
# forwarding of any kind, no user rc; the client's command is ignored.
RELAYBOOT_CMD='sudo -n /opt/wol-relay/scripts/bootstrap-pull.sh'
render_relayboot_auth() { # <jobs key>
  [[ -n "$1" ]] || { echo "ERR: empty jobs key" >&2; return 1; }
  printf 'command="%s",restrict %s\n' "$RELAYBOOT_CMD" "$1"
}

# Prints the desired ~deploy/.ssh/authorized_keys: the deploy line (full
# dispatch), then the jobs line when a jobs key is known.
render_deploy_auth() { # <deploy key> <jobs key or empty>
  [[ -n "$1" ]] || { echo "ERR: empty deploy key" >&2; return 1; }
  [[ "$1" != "$2" ]] || { echo "ERR: deploy and jobs keys are identical" >&2; return 1; }
  printf 'command="%s",%s %s\n' "$DEPLOY_CMD" "$DEPLOY_OPTS" "$1"
  [[ -z "$2" ]] || printf 'command="%s jobs",%s %s\n' "$DEPLOY_CMD" "$DEPLOY_OPTS" "$2"
}

[[ -z "${BOOTSTRAP_LIB_ONLY:-}" ]] || return 0 2>/dev/null || exit 0

if [[ $EUID -ne 0 ]]; then
  echo "ERR: this script must run as root (sudo bash ...)." >&2
  exit 1
fi

if [[ $# -lt 1 ]]; then
  echo "Usage: sudo bash $0 <path-to-deploy-public-key> [<path-to-omvtunnel-public-key> [<path-to-jobs-public-key>]]" >&2
  echo "       sudo bash $0 --keep-keys   (rerun on a provisioned VM: installed keys are kept)" >&2
  echo "       (pass '' as the 2nd argument to set a jobs key without an omvtunnel endpoint)" >&2
  exit 64
fi

KEEP_KEYS=0
if [[ "$1" == "--keep-keys" ]]; then
  [[ $# -eq 1 ]] || { echo "ERR: --keep-keys takes no other argument" >&2; exit 64; }
  KEEP_KEYS=1
  set -- ""
fi
PUBKEY_PATH="$1"
# Optional 2nd arg: enables the reverse-SSH fallback endpoint (omvtunnel user).
OMVTUNNEL_PUBKEY_PATH="${2:-}"
# Optional 3rd arg: the home server's root-jobs key (F7, see header).
JOBS_PUBKEY_PATH="${3:-}"

# Reverse-tunnel listener exposed on the VM loopback ONLY (jamais 0.0.0.0).
# Must match the OMV-side `ssh -R 127.0.0.1:2222:127.0.0.1:2222` and the OMV
# sshd port (2222). The bind-localhost is the central guard rail of the ADR:
# the OMV sshd is NOT reachable from the VM public IP — one must first be
# logged ON the VM (via IAP) to reach the tunnel socket.
TUNNEL_LISTEN="127.0.0.1:2222"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELAY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DISPATCH_SRC="$SCRIPT_DIR/dispatch.sh"
SUDOERS_SRC="$SCRIPT_DIR/sudoers.deploy"
CADDY_DROPIN_SRC="$RELAY_DIR/systemd/caddy.service.d/wol-relay.conf"
UNIT_SRCS=("$RELAY_DIR/wol-relay.service" "$RELAY_DIR/systemd/home-watch.service" "$RELAY_DIR/systemd/home-watch.timer"
           "$RELAY_DIR/systemd/copronome-watch.service" "$RELAY_DIR/systemd/copronome-watch.timer")
CADDY_ENV_SRC="$RELAY_DIR/caddy.env.example"
WOL_ENV_SRC="$RELAY_DIR/wol-relay.env.example"

[[ "$KEEP_KEYS" -eq 1 || -f "$PUBKEY_PATH" ]] || { echo "ERR: required file missing: $PUBKEY_PATH" >&2; exit 1; }
for f in "$DISPATCH_SRC" "$SUDOERS_SRC" "$CADDY_DROPIN_SRC" "$CADDY_ENV_SRC" "$WOL_ENV_SRC" "${UNIT_SRCS[@]}"; do
  [[ -f "$f" ]] || { echo "ERR: required file missing: $f" >&2; exit 1; }
done

# The omvtunnel pubkey is optional, but if a path is given it must exist.
if [[ -n "$OMVTUNNEL_PUBKEY_PATH" && ! -f "$OMVTUNNEL_PUBKEY_PATH" ]]; then
  echo "ERR: omvtunnel pubkey path given but not found: $OMVTUNNEL_PUBKEY_PATH" >&2
  exit 1
fi

if [[ -n "$JOBS_PUBKEY_PATH" && ! -f "$JOBS_PUBKEY_PATH" ]]; then
  echo "ERR: jobs pubkey path given but not found: $JOBS_PUBKEY_PATH" >&2
  exit 1
fi

# Validate every key BEFORE touching the system: a bad key file must abort
# the run, not leave half a bootstrap behind.
if [[ "$KEEP_KEYS" -eq 1 ]]; then
  PUBKEY="$(existing_deploy_key /home/deploy/.ssh/authorized_keys)"
  [[ "$(printf '%s' "$PUBKEY" | awk 'NF' | wc -l)" -eq 1 ]] \
    || { echo "ERR: --keep-keys needs exactly one installed deploy key — first provisioning takes the key paths" >&2; exit 1; }
else
  PUBKEY="$(read_one_pubkey "$PUBKEY_PATH")"
fi
JOBS_PUBKEY=""
[[ -z "$JOBS_PUBKEY_PATH" ]] || JOBS_PUBKEY="$(read_one_pubkey "$JOBS_PUBKEY_PATH")"

# --- 1. deploy user --------------------------------------------------------
if ! id -u deploy >/dev/null 2>&1; then
  useradd -m -s /bin/bash deploy
  echo "[bootstrap] user 'deploy' created"
else
  echo "[bootstrap] user 'deploy' already present (skip)"
fi

# --- 2. sudoers ------------------------------------------------------------
install -m 0440 -o root -g root "$SUDOERS_SRC" /etc/sudoers.d/deploy.tmp
if visudo -c -f /etc/sudoers.d/deploy.tmp >/dev/null; then
  mv /etc/sudoers.d/deploy.tmp /etc/sudoers.d/deploy
  echo "[bootstrap] /etc/sudoers.d/deploy installed (visudo OK)"
else
  rm -f /etc/sudoers.d/deploy.tmp
  echo "ERR: visudo rejected the sudoers file, aborting." >&2
  exit 1
fi

# --- 3. dispatch.sh --------------------------------------------------------
# /opt/wol-relay is the parent of scripts/, which root executes. Owned by `wol`
# (README step 4 until 2026-12-07), it let `wol` rename scripts/ away and plant
# its own: code as wol (e.g. a lock pushed by the deploy key, pip runs as wol
# outside the unit's sandbox) became root. Root owns it; wol keeps venv/ and
# the files root installs for it (app.py, window).
chown root:root /opt/wol-relay
chmod 0755 /opt/wol-relay
install -d -m 0755 -o root -g root /opt/wol-relay/scripts
install -m 0755 -o root -g root "$DISPATCH_SRC" /opt/wol-relay/scripts/dispatch.sh
echo "[bootstrap] /opt/wol-relay/scripts/dispatch.sh installed"
# upgrade-watch.sh is exec'd by the `upgrade-watch` route. It needs NO sudoers
# entry: `apt-get -s` simulates as a plain user.
install -m 0755 -o root -g root "$SCRIPT_DIR/upgrade-watch.sh" /opt/wol-relay/scripts/upgrade-watch.sh
echo "[bootstrap] /opt/wol-relay/scripts/upgrade-watch.sh installed"
# upgrade-run.sh backs the `upgrade` route; its only privilege is the pinned
# OS_UPGRADE alias in sudoers.deploy.
install -m 0755 -o root -g root "$SCRIPT_DIR/upgrade-run.sh" /opt/wol-relay/scripts/upgrade-run.sh
echo "[bootstrap] /opt/wol-relay/scripts/upgrade-run.sh installed"
# port-audit.sh backs the `port-audit` route: connect() probes as `deploy`,
# no sudoers entry, nothing to install (bash /dev/tcp + coreutils timeout).
install -m 0755 -o root -g root "$SCRIPT_DIR/port-audit.sh" /opt/wol-relay/scripts/port-audit.sh
echo "[bootstrap] /opt/wol-relay/scripts/port-audit.sh installed"

# venv-run.sh backs venv-versions/venv-upgrade (pinned VENV_RUN alias). The
# hashed locks it installs are data, not code (grammar-checked, fed to pip as
# the service user): seeded here, then updated by deploy.sh via push-lock-*.
install -m 0755 -o root -g root "$SCRIPT_DIR/venv-run.sh" /opt/wol-relay/scripts/venv-run.sh
install -d -m 0755 -o root -g root /opt/wol-relay/locks
for v in wol-relay pock-sync; do
  # Seed only: never roll back a newer lock that deploy.sh already installed.
  [ -s "/opt/wol-relay/locks/requirements-$v.lock" ] \
    || install -m 0644 -o root -g root "$SCRIPT_DIR/requirements-$v.lock" "/opt/wol-relay/locks/requirements-$v.lock"
done
# Unpinned inputs of the pre-lock model (until 2026-11-01): nothing reads them.
rm -f /opt/wol-relay/scripts/requirements-wol-relay.txt /opt/wol-relay/scripts/requirements-pock-sync.txt
install -d -m 0755 -o root -g root /var/log/venv-run
install -d -m 0700 -o root -g root /var/lib/venv-run
echo "[bootstrap] /opt/wol-relay/scripts/venv-run.sh + locks installed"

# env-escrow.sh backs env-manifest/env-dump (pinned ENV_ESCROW alias). It needs
# `age` and a recipients file this script does NOT write: which key may read
# the VM's secrets is an admin decision, posed by hand.
install -m 0755 -o root -g root "$SCRIPT_DIR/env-escrow.sh" /opt/wol-relay/scripts/env-escrow.sh
if command -v age &>/dev/null; then
  echo "[bootstrap] env-escrow.sh installed, age already present"
else
  DEBIAN_FRONTEND=noninteractive apt-get install -y age \
    && echo "[bootstrap] env-escrow.sh installed, age installed" \
    || echo "[bootstrap] WARN: age install failed — env-dump will refuse until it is installed"
fi
if [[ -s /etc/env-escrow.recipients ]]; then
  echo "[bootstrap] /etc/env-escrow.recipients present (skip)"
else
  echo "[bootstrap] TODO: write the age PUBLIC key(s) to /etc/env-escrow.recipients (root, 0644) — env-dump refuses without it"
fi

# --- 4. ~deploy/.ssh/authorized_keys --------------------------------------
install -d -m 0700 -o deploy -g deploy /home/deploy/.ssh
AUTH_FILE=/home/deploy/.ssh/authorized_keys

# A jobs key not passed on this run but already installed is kept: dropping it
# would silently stop every off-site backup of the home server.
if [[ -z "$JOBS_PUBKEY" ]]; then
  JOBS_PUBKEY="$(existing_jobs_key "$AUTH_FILE")"
  [[ -z "$JOBS_PUBKEY" ]] || echo "[bootstrap] jobs key not given — keeping the installed one"
fi
AUTH_WANT="$(render_deploy_auth "$PUBKEY" "$JOBS_PUBKEY")"

# Idempotence on the WHOLE content (keys AND options): a changed forced
# command or a new jobs line is rewritten, an identical file is left alone.
if [[ -f "$AUTH_FILE" ]] && [[ "$(cat "$AUTH_FILE")" == "$AUTH_WANT" ]]; then
  echo "[bootstrap] authorized_keys already up to date (skip)"
else
  printf '%s\n' "$AUTH_WANT" > "$AUTH_FILE.tmp"
  chmod 0600 "$AUTH_FILE.tmp"
  chown deploy:deploy "$AUTH_FILE.tmp"
  mv "$AUTH_FILE.tmp" "$AUTH_FILE"
  echo "[bootstrap] authorized_keys installed ($(wc -l < "$AUTH_FILE") key(s), forced-command)"
fi

# --- 4bis. relayboot: remote rerun of this bootstrap ------------------------
# Script and sudoers first, account last: the account is useless without them.
install -m 0755 -o root -g root "$SCRIPT_DIR/bootstrap-pull.sh" /opt/wol-relay/scripts/bootstrap-pull.sh
install -d -m 0755 -o root -g root /var/lib/relay-bootstrap
install -d -m 0755 -o root -g root /var/log/relay-bootstrap
install -m 0440 -o root -g root "$SCRIPT_DIR/sudoers.relayboot" /etc/sudoers.d/relayboot.tmp
if visudo -c -f /etc/sudoers.d/relayboot.tmp >/dev/null; then
  mv /etc/sudoers.d/relayboot.tmp /etc/sudoers.d/relayboot
else
  rm -f /etc/sudoers.d/relayboot.tmp
  echo "ERR: visudo rejected sudoers.relayboot, aborting." >&2
  exit 1
fi
if ! command -v git >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y git \
    || echo "[bootstrap] WARN git not installed — bootstrap-pull will refuse until it is" >&2
fi
if [[ -n "$JOBS_PUBKEY" ]]; then
  # Shell must be a real one (the forced command runs through it); the
  # account has no password and its authorized_keys is ROOT-owned, so it can
  # neither log in another way nor rewrite its own access.
  id -u relayboot >/dev/null 2>&1 || useradd -m -s /bin/sh relayboot
  install -d -m 0755 -o root -g root /home/relayboot /home/relayboot/.ssh
  RB_AUTH=/home/relayboot/.ssh/authorized_keys
  RB_WANT="$(render_relayboot_auth "$JOBS_PUBKEY")"
  if auth_file_is "$RB_AUTH" "$RB_WANT"; then
    echo "[bootstrap] relayboot authorized_keys already up to date (skip)"
  else
    printf '%s\n' "$RB_WANT" > "$RB_AUTH.tmp"
    chmod 0644 "$RB_AUTH.tmp"
    chown root:root "$RB_AUTH.tmp"
    mv "$RB_AUTH.tmp" "$RB_AUTH"
    echo "[bootstrap] relayboot authorized_keys installed (forced command, restrict, root-owned)"
  fi
else
  echo "[bootstrap] no jobs key known — relayboot account skipped (remote rerun unavailable)"
fi
echo "[bootstrap] bootstrap-pull.sh + sudoers.relayboot installed"

# --- 5. Caddy systemd drop-in + relay units --------------------------------
install -d -m 0755 -o root -g root /etc/systemd/system/caddy.service.d
install -m 0644 -o root -g root "$CADDY_DROPIN_SRC" /etc/systemd/system/caddy.service.d/wol-relay.conf
echo "[bootstrap] caddy.service.d/wol-relay.conf installed"
# Units live here, not in the deploy channel: whoever writes a unit runs
# anything as root (ExecStart, User=, ExecStartPre=+…). Only a unit whose
# content changed is rewritten and try-restarted, so a rerun is a no-op.
# (pock-sync.service is installed by the pock repo's bootstrap-pock-sync.sh.)
CHANGED_UNITS=()
for src in "${UNIT_SRCS[@]}"; do
  unit="$(basename "$src")"
  if cmp -s "$src" "/etc/systemd/system/$unit"; then
    echo "[bootstrap] $unit unchanged (skip)"
  else
    install -m 0644 -o root -g root "$src" "/etc/systemd/system/$unit"
    CHANGED_UNITS+=("$unit")
    echo "[bootstrap] $unit installed"
  fi
done
systemctl daemon-reload
echo "[bootstrap] daemon-reload done"
# try-restart = only if already running: a first provisioning starts nothing
# before its env files are filled in.
for unit in "${CHANGED_UNITS[@]}"; do
  systemctl try-restart "$unit" && echo "[bootstrap] $unit try-restarted" \
    || echo "[bootstrap] WARN try-restart $unit failed — check: systemctl status $unit" >&2
done

# --- 6. Env file templates (seed only if runtime file is missing) ---------
# FRESH_ENV / FRESH_TUNNEL decide whether the one-shot "Next steps" are printed
# at the end: they are useful on the FIRST run only. Reprinted on every rerun
# they became noise that hides the one line that matters (asked by the admin,
# 2026-09-19 — "an info that is useful on a first run is noise afterwards").
FRESH_ENV=0; FRESH_TUNNEL=0
if [[ ! -f /etc/caddy/wol-relay.env ]]; then
  install -d -m 0755 -o root -g root /etc/caddy
  install -m 0640 -o root -g caddy "$CADDY_ENV_SRC" /etc/caddy/wol-relay.env
  echo "[bootstrap] /etc/caddy/wol-relay.env seeded from template — EDIT IT before restarting caddy"
  FRESH_ENV=1
else
  echo "[bootstrap] /etc/caddy/wol-relay.env already present (skip)"
fi

if [[ ! -f /etc/wol-relay.env ]]; then
  install -m 0640 -o root -g wol "$WOL_ENV_SRC" /etc/wol-relay.env
  echo "[bootstrap] /etc/wol-relay.env seeded from template — EDIT IT before starting wol-relay"
  FRESH_ENV=1
else
  echo "[bootstrap] /etc/wol-relay.env already present (skip)"
fi

# --- 7. Staging dir --------------------------------------------------------
install -d -m 0755 -o deploy -g deploy /tmp/wol-relay-staging
echo "[bootstrap] /tmp/wol-relay-staging ready"

# --- 8. omvtunnel reverse-SSH fallback endpoint (optional) ----------------
# Provisioned only when a 2nd arg (omvtunnel pubkey path) is supplied.
# Cf. knowledge-base ADR 2026-06-05-fallback-ssh-out-of-band-reverse-autossh.
# This user CANNOT run anything: command=nologin neutralises any session, no-pty
# + no-agent/X11/user-rc strip the rest, and permitlisten restricts the -R
# forward to the single loopback listener. That is precisely why it needs no
# forced-command à la dispatch.sh — it has zero command capability to begin with.
#
# NOTE — pas de `restrict` : constaté au runtime 2026-06-05 (OpenSSH 9.2 /
# Debian 12), `restrict` désactive le port-forwarding ET `permitlisten` ne le
# ré-active PAS (contrairement au man) → `remote port forwarding failed for
# listen port 2222`. On liste donc les no-* explicitement SAUF no-port-
# forwarding, en gardant permitlisten pour borner le -R. Sécurité équivalente.
if [[ -n "$OMVTUNNEL_PUBKEY_PATH" ]]; then
  if ! id -u omvtunnel >/dev/null 2>&1; then
    useradd -m -s /usr/sbin/nologin omvtunnel
    echo "[bootstrap] user 'omvtunnel' created (nologin shell, no sudo)"
    FRESH_TUNNEL=1
  else
    echo "[bootstrap] user 'omvtunnel' already present (skip)"
  fi

  install -d -m 0700 -o omvtunnel -g omvtunnel /home/omvtunnel/.ssh
  OMVTUNNEL_PUBKEY="$(read_one_pubkey "$OMVTUNNEL_PUBKEY_PATH")"
  OMVTUNNEL_LINE='command="/usr/sbin/nologin",no-pty,no-agent-forwarding,no-x11-forwarding,no-user-rc,permitlisten="'"$TUNNEL_LISTEN"'" '"$OMVTUNNEL_PUBKEY"
  OMVTUNNEL_AUTH=/home/omvtunnel/.ssh/authorized_keys

  if auth_file_is "$OMVTUNNEL_AUTH" "$OMVTUNNEL_LINE"; then
    echo "[bootstrap] omvtunnel authorized_keys already up to date (skip)"
  else
    # Temp file then mv, like the deploy keys: never a half-written or
    # wrongly-moded authorized_keys in place.
    echo "$OMVTUNNEL_LINE" > "$OMVTUNNEL_AUTH.tmp"
    chmod 0600 "$OMVTUNNEL_AUTH.tmp"
    chown omvtunnel:omvtunnel "$OMVTUNNEL_AUTH.tmp"
    mv "$OMVTUNNEL_AUTH.tmp" "$OMVTUNNEL_AUTH"
    echo "[bootstrap] omvtunnel authorized_keys installed (no-* flags + permitlisten=$TUNNEL_LISTEN)"
  fi

  # --- 8b. sshd keepalive: reap a tunnel whose far end vanished -----------
  # Without this, an abrupt reboot of the home server leaves its session
  # registered here: sshd keeps the loopback listener bound until the kernel
  # TCP keepalive expires (~2 h), and EVERY reconnect from the home server
  # fails with "remote port forwarding failed for listen port 2222". Observed
  # 2026-08-18 — the out-of-band fallback, whose single purpose is to exist
  # while everything else is down, was itself down for 20 min and nothing
  # said so. ClientAlive* makes sshd notice a dead peer in ~90 s and release
  # the listener on its own. Same fix the home server applied to its own sshd
  # (knowledge-base runbook omv/runbooks/sshd-match-address.md, 2026-07-25).
  #
  # Global, NOT a `Match User omvtunnel` block: Debian Includes this drop-in
  # dir at the TOP of sshd_config, so a Match here would swallow every global
  # directive that follows in the main file. A liveness probe is harmless for
  # the admin's own IAP sessions — it only drops them once the network is
  # genuinely gone.
  SSHD_DROPIN=/etc/ssh/sshd_config.d/10-tunnel-keepalive.conf
  if [[ -d /etc/ssh/sshd_config.d ]]; then
    SSHD_DROPIN_OLD=""
    [[ -f "$SSHD_DROPIN" ]] && SSHD_DROPIN_OLD="$(cat "$SSHD_DROPIN")"
    cat > "$SSHD_DROPIN" <<'EOF'
# Managed by relay/scripts/bootstrap-wol-relay.sh — do not edit by hand.
# Reap sessions whose peer vanished (see section 8b of that script).
ClientAliveInterval 30
ClientAliveCountMax 3
EOF
    chmod 0644 "$SSHD_DROPIN"
    # Validate BEFORE reloading: a bad sshd config plus a reload is how one
    # loses the only way back into a remote VM. `reload` (not restart) also
    # leaves the admin's current session alive.
    if ! /usr/sbin/sshd -t; then
      # Back to what was there: a drop-in that was healthy before this run
      # must not be lost because sshd -t fails for another reason.
      if [[ -n "$SSHD_DROPIN_OLD" ]]; then printf '%s\n' "$SSHD_DROPIN_OLD" > "$SSHD_DROPIN"
      else rm -f "$SSHD_DROPIN"; fi
      echo "[bootstrap] ERR sshd -t rejected the keepalive drop-in — reverted, sshd untouched" >&2
      # Deliberately NOT a hard exit: this hardening sits in the middle of an
      # idempotent bootstrap, and aborting here would silently skip every
      # later section (home-watch prerequisites, pock-sync…) on a re-run. The
      # drop-in is already reverted, so continuing leaves sshd exactly as it
      # was — the failure is loud, not fatal.
    else
      systemctl reload ssh 2>/dev/null || systemctl reload sshd
      # Verify the RESULT, not the write. `sshd_config` only picks this file up
      # if it Includes sshd_config.d/*.conf — true on stock Debian, NOT a
      # property this script controls (a cloud image may ship its own config).
      # Without this read-back the script would report success while changing
      # nothing at all, which is the exact failure mode it exists to prevent:
      # a fallback that everyone believes is protected and isn't.
      # NO `grep -q` here. This script runs under `set -o pipefail`, and -q
      # closes the pipe on the first match: sshd then dies of SIGPIPE and the
      # pipeline reports 141 — a MATCH turned into a failure. Observed live on
      # 2026-08-18: the drop-in was correctly applied and this very check
      # printed the warning saying it was not. Capturing the output makes grep
      # drain its input, so no signal is ever sent upstream.
      eff_keepalive="$(/usr/sbin/sshd -T 2>/dev/null | grep -i '^clientaliveinterval' || true)"
      if [[ "$eff_keepalive" == *" 30" ]]; then
        echo "[bootstrap] sshd keepalive active (verified via sshd -T): $SSHD_DROPIN"
      else
        echo "[bootstrap] WARN drop-in written but NOT in the effective config —" >&2
        echo "[bootstrap]      check that /etc/ssh/sshd_config has: Include /etc/ssh/sshd_config.d/*.conf" >&2
      fi
    fi
  else
    echo "[bootstrap] WARN /etc/ssh/sshd_config.d absent — keepalive drop-in skipped" >&2
  fi
else
  echo "[bootstrap] no omvtunnel pubkey (2nd arg) — reverse-SSH endpoint skipped"
fi

# --- 9. home-watch external monitor prerequisites -------------------------
# External homelab monitor (script deployed via the dispatch.sh channel from
# the private knowledge-base repo; its units are installed in section 5).
# This only provisions the runtime context; the script + the two secret files
# (/etc/msmtprc, /etc/home-watch.env) are pushed/edited separately. Idempotent.
if ! id -u homewatch &>/dev/null; then
  useradd -r -s /usr/sbin/nologin homewatch
  echo "[bootstrap] user 'homewatch' created (system, nologin)"
else
  echo "[bootstrap] user 'homewatch' already present (skip)"
fi
# Root's, like /opt/wol-relay: root installs into it, homewatch only reads and
# runs the scripts. A rerun also hands over a directory created before
# 2026-12-23. What the probes write goes to their state dirs below.
install -d -m 0755 -o root -g root /opt/home-watch
install -d -m 0750 -o homewatch -g homewatch /var/lib/home-watch
# copronome-watch (24/7 Copronome probe) runs as homewatch too, own state dir.
install -d -m 0750 -o homewatch -g homewatch /var/lib/copronome-watch
echo "[bootstrap] /opt/home-watch ($(stat -c '%U:%G %a' /opt/home-watch)) + /var/lib/{home,copronome}-watch ready"
# Dependencies: dig (targeted public-resolver queries, bypasses /etc/hosts) +
# msmtp (mail egress). curl is already present on the VM (used by wol-relay).
HW_PKGS=""
command -v dig   &>/dev/null || HW_PKGS="$HW_PKGS bind9-dnsutils"
command -v msmtp &>/dev/null || HW_PKGS="$HW_PKGS msmtp msmtp-mta"
command -v openssl &>/dev/null || HW_PKGS="$HW_PKGS openssl"   # copronome-watch cert check
if [[ -n "$HW_PKGS" ]]; then
  echo "[bootstrap] installing home-watch deps:$HW_PKGS ..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y $HW_PKGS \
    && echo "[bootstrap] home-watch deps installed" \
    || echo "[bootstrap] WARN: dep install failed — install$HW_PKGS manually before deploying home-watch"
else
  echo "[bootstrap] home-watch deps (dig, msmtp) already present (skip)"
fi

# --- 10. unattended-upgrades (security only) ------------------------------
# Until 2026-09-17 nothing on this VM installed security updates on its own —
# on the most exposed machine of the ecosystem (public IP, Caddy, FastAPI).
# The home server has had this for months; this closes the asymmetry.
#
# Scope is deliberately SECURITY ONLY. A full auto-upgrade could restart Caddy
# or pull a Python minor under the relay, and nobody is watching at 06:00;
# a security-only origin set is the smallest thing that still protects.
# Non-security updates stay a manual gesture, and `ssh wol-relay-deploy
# upgrade-watch` is what says so out loud.
if ! dpkg -s unattended-upgrades &>/dev/null; then
  echo "[bootstrap] installing unattended-upgrades ..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y unattended-upgrades \
    || echo "[bootstrap] WARN: unattended-upgrades install failed — the VM has NO automatic security updates" >&2
else
  echo "[bootstrap] unattended-upgrades already installed (skip)"
fi
if dpkg -s unattended-upgrades &>/dev/null; then
  # Written every run (idempotent), which also re-asserts the setting if a
  # package upgrade reseeds the defaults — the exact failure mode that kept
  # apticron alive on the home server for months.
  install -m 0644 -o root -g root /dev/stdin /etc/apt/apt.conf.d/20auto-upgrades <<'AUTOCONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
AUTOCONF
  install -m 0644 -o root -g root /dev/stdin /etc/apt/apt.conf.d/52relay-unattended <<'UUCONF'
// Managed by relay/scripts/bootstrap-wol-relay.sh — security origins only.
// Mail is deliberately OFF here: this VM already mails through home-watch's
// msmtp, and a second, unformatted emitter is exactly the noise the
// knowledge-base mail doctrine forbids. Visibility is the `upgrade-watch`
// route, which reports what is pending AND who will install it.
//
// ⚠️ `#clear` is load-bearing: apt MERGES list options across files, so
// without it Debian's own 50unattended-upgrades keeps adding
// `label=Debian` (the whole stable archive) and this VM auto-installed
// point-release updates while claiming "security only" — confirmed on the
// live VM on 2026-09-19 by `unattended-upgrade --dry-run -d`.
#clear Unattended-Upgrade::Origins-Pattern;
#clear Unattended-Upgrade::Allowed-Origins;
Unattended-Upgrade::Origins-Pattern {
        "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
};
Unattended-Upgrade::Automatic-Reboot "false";
UUCONF
  echo "[bootstrap] unattended-upgrades configured (security origins, no mail, no auto-reboot)"
fi

if [[ "$FRESH_ENV" -eq 0 && "$FRESH_TUNNEL" -eq 0 ]]; then
  echo
  echo "[bootstrap] DONE — rerun on an already provisioned VM, nothing manual to do."
  echo "            Verify from the deploy host: ssh wol-relay-deploy health ; ssh wol-relay-deploy upgrade-watch"
  exit 0
fi

cat <<EOF

[bootstrap] DONE — first provisioning: manual steps below.

Next steps (manual, ONE-SHOT):
  1. Edit /etc/caddy/wol-relay.env with real LE_EMAIL / RELAY_DOMAIN / CORS_ORIGIN
  2. Edit /etc/wol-relay.env with real ALLOWED_MAC / WOL_TOKEN / TARGET_HOST / TARGET_PORT
  3. sudo systemctl restart caddy wol-relay
  4. Test from your deploy host:
       ssh wol-relay-deploy status
       ssh wol-relay-deploy health
  5. (home-watch monitor) post two secret files (0600, owner homewatch),
     then deploy from the private knowledge-base sandbox:
       /etc/msmtprc          (dedicated Gmail app-password)
       /etc/home-watch.env   (HW_MAIL_TO=...)
       bash wol-relay/scripts/deploy-home-watch.sh   # (knowledge-base repo)
EOF

if [[ "$FRESH_TUNNEL" -eq 1 ]]; then
  cat <<EOF
  6. Reverse-SSH fallback endpoint provisioned (omvtunnel). Remaining,
     ONE-SHOT, host-side (NOT done by this script):
       - VM SSH must be key-only (PasswordAuthentication no) + reachable
         via IAP only (no 0.0.0.0/0 on tcp:22) — cf. relay/README.md
         § Hardening notes.
       - Start the OMV-side tunnel unit (knowledge-base bootstrap-host.sh).
       - Validate from 4G/WG with WireGuard cut server-side:
           gcloud compute ssh <vm> --tunnel-through-iap
           ssh -p 2222 <omv-user>@127.0.0.1     # → OMV sshd through the tunnel
EOF
fi
