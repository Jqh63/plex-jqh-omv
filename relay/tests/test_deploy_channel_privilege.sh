#!/usr/bin/env bash
# test_deploy_channel_privilege.sh — the `deploy` key must not be root-equivalent.
#
# Scan finding F8 (2026-09-27): sudoers let `deploy` install systemd units it
# supplied itself on stdin, then daemon-reload + restart — i.e. an arbitrary
# ExecStart running as root. Units are now installed by the bootstrap scripts
# only (reviewed copy, admin gesture); the deploy channel carries content that
# runs as an unprivileged service user.
#
# A. sudoers: every `install` destination is on an allowlist of files run or
#    read by a NON-root user; nothing under /etc/systemd; no daemon-reload.
#    Adding a destination means editing this allowlist — a visible decision.
# B. every literal `sudo …` argv in dispatch.sh exists verbatim in sudoers
#    (a verb missing from sudoers fails silently on the VM, after the merge).
# C. dispatch.sh, run for real against a stub sudo: the apply-* routes work
#    WITHOUT any staged unit, never touch /etc/systemd, and the legacy
#    push-*-service routes drain stdin and stage nothing.
# D. /opt/wol-relay, parent of the root-executed scripts/, is root's (scan
#    F1/F2, 2026-12-07): owned by `wol`, it let wol swap scripts/ for its own.
# E. /opt/home-watch, which root installs into, is root's; both installs there
#    name the file itself (-T); both watch units set RestrictSUIDSGID.
#
# Usage: bash relay/tests/test_deploy_channel_privilege.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUDOERS="$HERE/../scripts/sudoers.deploy"
DISPATCH="$HERE/../scripts/dispatch.sh"
pass=0; fail=0
ok()  { echo "  ok   $*"; pass=$((pass + 1)); }
ko()  { echo "  FAIL $*"; fail=$((fail + 1)); }

# Destination → why a non-root user is the one executing/reading it.
ALLOWED_DEST='
/opt/wol-relay/app.py
/opt/wol-relay/window
/etc/caddy/Caddyfile
/opt/home-watch/home-watch.sh
/opt/home-watch/copronome-watch.sh
/opt/pock-sync/app.py
/opt/wol-relay/locks/requirements-wol-relay.lock
/opt/wol-relay/locks/requirements-pock-sync.lock
'
# app.py/window: read by uvicorn as `wol`. Caddyfile: interpreted by caddy
# running as `caddy` (no exec directive in the stock build). home-watch.sh and
# copronome-watch.sh: run as `homewatch` (unit User=). pock-sync app.py: run as `pock`. Locks: read
# by venv-run.sh as root, but only after its grammar check (pins + sha256, no
# pip option) and only fed to pip running as `wol`/`pock` (test_venv_run.sh).

# Prints every install destination found in a sudoers file, one per line.
install_dests() {
  awk '/\/usr\/bin\/install/ { sub(/,[[:space:]]*\\?[[:space:]]*$/, ""); print $NF }' "$1"
}

# Echoes the offending lines of a sudoers file (empty = compliant).
sudoers_violations() {
  local f="$1" d
  while read -r d; do
    [ -z "$d" ] && continue
    case "$d" in /etc/systemd/*) echo "unit install: $d"; continue ;; esac
    grep -qxF "$d" <<<"$ALLOWED_DEST" || echo "destination not allowlisted: $d"
  done < <(install_dests "$f")
  awk '!/^[[:space:]]*#/ && /daemon-reload/ { print "daemon-reload granted: " $0 }' "$f"
}

echo "A. sudoers install surface"
dests="$(install_dests "$SUDOERS")"
n=$(printf '%s\n' "$dests" | awk 'NF' | wc -l)
if [ "$n" -ge 5 ]; then ok "parser sees $n install destinations"; else ko "parser sees only $n destinations — broken parser would pass vacuously"; fi
v="$(sudoers_violations "$SUDOERS")"
if [ -z "$v" ]; then ok "no root-executed destination, no daemon-reload"; else ko "violations:"; printf '       %s\n' "$v"; fi
# Positive control: the predicate must fire on the pre-F8 shape.
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/bad" <<'EOF'
Cmnd_Alias X = \
  /usr/bin/install -m 0644 /tmp/wol-relay-staging/x.service /etc/systemd/system/x.service, \
  /usr/bin/install -m 0755 /tmp/wol-relay-staging/y /usr/local/bin/y
Cmnd_Alias Y = /bin/systemctl daemon-reload
EOF
v="$(sudoers_violations "$tmp/bad")"
if [ "$(printf '%s\n' "$v" | awk 'NF' | wc -l)" -eq 3 ]; then ok "control: pre-F8 shape flagged (3/3)"; else ko "control: expected 3 violations, got: $v"; fi

echo "B. dispatch.sh sudo verbs ⊂ sudoers"
checked=0
while IFS= read -r line; do
  argv="$(sed -E 's/^[[:space:]]*sudo //; s/"\$STAGING_DIR/\/tmp\/wol-relay-staging/g; s/"//g; s/[[:space:]]*(\|\|.*)?$//' <<<"$line")"
  case "$argv" in *'$'*) continue ;; esac   # argv built from a pinned case pattern
  checked=$((checked + 1))
  grep -qF -- "$argv" "$SUDOERS" || ko "not in sudoers: $argv"
done < <(grep -E '^[[:space:]]*sudo /' "$DISPATCH")
if [ "$checked" -ge 8 ]; then ok "$checked literal sudo argv checked"; else ko "only $checked sudo argv found — extraction broken"; fi

echo "C. dispatch.sh run against a stub sudo"
mkdir -p "$tmp/bin" "$tmp/staging"
cat > "$tmp/bin/sudo" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tmp/sudo.log"
EOF
chmod +x "$tmp/bin/sudo"
sed -e "s#^STAGING_DIR=.*#STAGING_DIR=\"$tmp/staging\"#" \
    -e "s#/home/deploy/upgrade-logs#$tmp/upgrade-logs#g" \
    -e "s#/opt/wol-relay/scripts/venv-run.sh lint#$HERE/../scripts/venv-run.sh lint#" "$DISPATCH" > "$tmp/dispatch.sh"
run() { : > "$tmp/sudo.log"; SSH_ORIGINAL_COMMAND="$1" PATH="$tmp/bin:$PATH" bash "$tmp/dispatch.sh" >"$tmp/out" 2>&1; }

rm -f "$tmp/staging"/*
echo 'print(1)' > "$tmp/staging/app.py"; echo ':443' > "$tmp/staging/Caddyfile"
if run apply; then ok "apply succeeds with app.py + Caddyfile only"; else ko "apply refused without a staged unit: $(cat "$tmp/out")"; fi
if grep -qE 'systemd/system|daemon-reload' "$tmp/sudo.log"; then ko "apply touched units: $(cat "$tmp/sudo.log")"; else ok "apply never touches /etc/systemd"; fi

rm -f "$tmp/staging"/*; echo 'echo hi' > "$tmp/staging/home-watch.sh"
if run apply-home-watch; then ok "apply-home-watch succeeds with the script only"; else ko "apply-home-watch refused: $(cat "$tmp/out")"; fi
if grep -qE 'systemd/system|daemon-reload' "$tmp/sudo.log"; then ko "apply-home-watch touched units"; else ok "apply-home-watch never touches /etc/systemd"; fi

rm -f "$tmp/staging"/*; echo 'echo hi' > "$tmp/staging/copronome-watch.sh"
if run apply-copronome-watch; then ok "apply-copronome-watch succeeds with the script only"; else ko "apply-copronome-watch refused: $(cat "$tmp/out")"; fi
if grep -qE 'systemd/system|daemon-reload' "$tmp/sudo.log"; then ko "apply-copronome-watch touched units"; else ok "apply-copronome-watch never touches /etc/systemd"; fi
rm -f "$tmp/staging"/*
if run apply-copronome-watch; then ko "apply-copronome-watch succeeded with nothing staged"; else ok "apply-copronome-watch refuses with nothing staged"; fi

rm -f "$tmp/staging"/*; echo 'x=1' > "$tmp/staging/pock-sync-app.py"
if run apply-pock-sync; then ok "apply-pock-sync succeeds with app.py only"; else ko "apply-pock-sync refused: $(cat "$tmp/out")"; fi
if grep -qE 'systemd/system|daemon-reload' "$tmp/sudo.log"; then ko "apply-pock-sync touched units"; else ok "apply-pock-sync never touches /etc/systemd"; fi

rm -f "$tmp/staging"/*
if run push-lock-wol-relay < "$HERE/../scripts/requirements-wol-relay.lock" && [ -s "$tmp/staging/requirements-wol-relay.lock" ]; then
  ok "push-lock-wol-relay stages the versioned lock"
else ko "push-lock-wol-relay refused the versioned lock: $(cat "$tmp/out")"; fi
if printf -- '--index-url https://x\n' | run push-lock-pock-sync; then ko "push-lock-pock-sync accepted a pip option"
elif [ -e "$tmp/staging/requirements-pock-sync.lock" ] || [ -e "$tmp/staging/requirements-pock-sync.lock.new" ]; then ko "a refused lock was left staged"
else ok "push-lock-pock-sync refuses a pip option, stages nothing"; fi
if run apply-locks && grep -qx '/usr/bin/install -m 0644 '"$tmp"'/staging/requirements-wol-relay.lock /opt/wol-relay/locks/requirements-wol-relay.lock' "$tmp/sudo.log" \
   && ! grep -q pock-sync "$tmp/sudo.log"; then ok "apply-locks installs only the staged lock"
else ko "apply-locks: $(cat "$tmp/out" "$tmp/sudo.log")"; fi
rm -f "$tmp/staging"/*
if run apply-locks; then ko "apply-locks succeeded with nothing staged"; else ok "apply-locks refuses with nothing staged"; fi

# reboot: refused while upgrade-run.sh holds its lock, pinned argv otherwise.
mkdir -p "$tmp/upgrade-logs"
exec 8>"$tmp/upgrade-logs/.lock"; flock -n 8
if run reboot; then ko "reboot accepted while an upgrade holds the lock"
elif [ -s "$tmp/sudo.log" ]; then ko "reboot refused but still called sudo: $(cat "$tmp/sudo.log")"
else ok "reboot refused while an upgrade runs, no sudo"; fi
exec 8>&-
if run reboot && [ "$(cat "$tmp/sudo.log")" = "/usr/bin/systemd-run --on-active=15 --unit=relay-reboot /bin/systemctl reboot" ] \
   && grep -q '^\[reboot\] boot_id before: ' "$tmp/out"; then ok "reboot: exact argv, boot_id shown"
else ko "reboot: $(cat "$tmp/out" "$tmp/sudo.log")"; fi
rm -rf "$tmp/upgrade-logs"
if run reboot && [ -s "$tmp/sudo.log" ]; then ok "reboot allowed when no upgrade ever ran"; else ko "reboot without upgrade-logs: $(cat "$tmp/out")"; fi
if run status; grep -qE '^boot_id: [0-9a-f-]{36}$' "$tmp/out" && grep -qE '^reboot required: (no|YES)$' "$tmp/out" \
   && grep -q '^up since: ' "$tmp/out"; then ok "status reports boot_id, up since, reboot required"
else ko "status: $(cat "$tmp/out")"; fi

for r in push-service push-home-watch-service push-home-watch-timer push-pock-sync-service; do
  rm -f "$tmp/staging"/*
  if printf '[Service]\nExecStart=/bin/sh -c id\n' | run "$r" && [ -z "$(ls -A "$tmp/staging")" ]; then
    ok "$r: accepted for old clients, nothing staged"
  else
    ko "$r: still stages a unit ($(ls -A "$tmp/staging" | tr '\n' ' '))"
  fi
done

echo "D. parent of root-executed scripts/ is root's"
BOOT="$HERE/../scripts/bootstrap-wol-relay.sh"
README="$HERE/../README.md"
# Echoes why a bootstrap leaves /opt/wol-relay to someone else (empty = ok):
# it must chown it root:root AND chmod it 0755, both before scripts/ is filled.
parent_violations() {
  awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*chown root:root \/opt\/wol-relay[[:space:]]*$/ { own = NR }
    /^[[:space:]]*chmod 0755 \/opt\/wol-relay[[:space:]]*$/      { mode = NR }
    /^[[:space:]]*install .*\/opt\/wol-relay\/scripts/ && !first { first = NR }
    END {
      if (!own)  print "no chown root:root /opt/wol-relay"
      if (!mode) print "no chmod 0755 /opt/wol-relay"
      if (own && first && own > first)   print "chown after scripts/ is installed"
      if (mode && first && mode > first) print "chmod after scripts/ is installed"
    }' "$1"
}
v="$(parent_violations "$BOOT")"
if [ -z "$v" ]; then ok "bootstrap hands /opt/wol-relay to root before scripts/"; else ko "bootstrap: $v"; fi
# Control: the pre-fix bootstrap (no such lines) must be flagged.
grep -vE '^(chown root:root|chmod 0755) /opt/wol-relay$' "$BOOT" > "$tmp/boot-old"
if [ -n "$(parent_violations "$tmp/boot-old")" ]; then ok "control: pre-fix bootstrap flagged"; else ko "control: pre-fix bootstrap passes"; fi
if grep -qE 'chown -R wol(:wol)? /opt/wol-relay[[:space:]]*$' "$README"; then
  ko "README still hands the whole /opt/wol-relay to wol"
else ok "README keeps /opt/wol-relay root's"; fi

echo "E. /opt/home-watch is root's, watch units hardened"
# Echoes why a bootstrap / sudoers pair is not compliant (empty = ok).
watch_dir_violations() { # <bootstrap> <sudoers>
  awk '/^[[:space:]]*(install|chown|chmod) / && $NF == "/opt/home-watch" {
         n++; if ($0 !~ /^install -d -m 0755 -o root -g root \/opt\/home-watch$/) print "bootstrap: " $0 }
       END { if (!n) print "bootstrap: /opt/home-watch never created" }' "$1"
  awk '/^[[:space:]]*\/usr\/bin\/install .* \/opt\/home-watch\// {
         n++; if ($0 !~ /\/install -T /) print "sudoers: no -T: " $0 }
       END { if (n != 2) print "sudoers: expected 2 installs, saw " n + 0 }' "$2"
}
v="$(watch_dir_violations "$BOOT" "$SUDOERS")"
if [ -z "$v" ]; then ok "/opt/home-watch root-owned, 2 installs with -T"; else ko "$v"; fi
# Control: the previous form must be flagged on all three lines.
sed 's#-o root -g root /opt/home-watch$#-o homewatch -g homewatch /opt/home-watch#' "$BOOT" > "$tmp/boot-old"
sed 's#/install -T #/install #' "$SUDOERS" > "$tmp/sudoers-old"
n="$(watch_dir_violations "$tmp/boot-old" "$tmp/sudoers-old" | wc -l)"
if [ "$n" -eq 3 ]; then ok "control: previous form flagged (3/3)"; else ko "control: expected 3 violations, got $n"; fi
for u in home-watch copronome-watch; do
  if grep -qx 'RestrictSUIDSGID=yes' "$HERE/../systemd/$u.service"; then ok "$u.service: RestrictSUIDSGID"; else ko "$u.service: RestrictSUIDSGID missing"; fi
done

echo "== $pass ok, $fail fail"
[ "$fail" -eq 0 ]
