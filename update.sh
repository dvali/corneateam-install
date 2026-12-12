#!/usr/bin/env bash
#
# The updater of a clinic's own server (13 Nov 2026). It never installs anything by
# itself: a clinic is busy at hours nobody here knows, so the owner chooses the minute.
#
#   update.sh check     what corneateam-update.timer runs every ten minutes: download
#                       the newest image of this server's channel in the background
#                       and tell the app (updates/available.json). Nothing restarts.
#   update.sh request   what corneateam-update.path runs when the app leaves
#                       updates/request.json — the owner pressed Update (or Check now)
#                       on Admin → Data & updates → Updates.
#   update.sh apply     the same install by hand, for the maintainer.
#   update.sh restore <backup>
#                       put a backup back (14 Nov 2026) — what the owner's Restore on
#                       Admin → Backups asks for, or the maintainer by hand. Checks the
#                       zip, backs up what is there now (before-restore/), stops the
#                       app, puts the backup's files in place from a one-off container
#                       of the same image, starts it, and puts the before-restore copy
#                       back if it does not answer. `update.sh restore` alone lists them.
#   update.sh units     (re)write the systemd units above; install.sh runs it.
#
# Installing:
#   1. a backup — the app's own snapshot of every database, into the backups
#      volume's before-update/ folder (python -m app.backup before-update). No
#      backup, no update.
#   2. switch to the downloaded version and check it answers
#   3. if it does not within three minutes: back to the version before, and that
#      version is remembered as bad, so it is not offered again
#
# A rollback restores the program, not the data. A new version that changed a
# database and then failed its check leaves the old program on the changed database;
# the backup from step 1 is the way back from that, by hand, and the log says which.
#
# The channel is CORNEATEAM_CHANNEL in .env: `stable` (every clinic) unless it says
# `early` (app.drdinu.ro, offered each push that passed — see deploy/build-early).
# Since 30 Nov 2026 the owner switches it on the Updates card (a `channel` request).
# A channel's newest may be older than what runs — stable after early — and an older
# version is never offered or installed: its program would run on databases the newer
# one already changed. The server waits until that channel passes what runs.
#
# The app and this script talk only through /opt/corneateam/updates (app/updates.py
# has the other side). The app gives no command and names no image: this installs
# only what it downloaded itself.
#
# Everything goes to /opt/corneateam/update.log and the journal.
set -euo pipefail
cd /opt/corneateam

mode=${1:-check}
channel=$(sed -n 's/^CORNEATEAM_CHANNEL=//p' .env 2>/dev/null | tail -1)
IMAGE=${CORNEATEAM_IMAGE:-ghcr.io/dvali/corneateamapp:${channel:-stable}}
LOCAL=corneateam-app:current
PREVIOUS=corneateam-app:previous
UPD=updates

exec 9>/run/corneateam-update.lock
flock -w 600 9 || { echo "another update is still running"; exit 0; }

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a update.log; }
now() { date -u +%FT%TZ; }
label() { docker image inspect -f "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null | sed 's/^<no value>$//'; }
# An image's commit, from the label the build puts on it; its id when it has none.
rev() { local r; r=$(label "$1" org.opencontainers.image.revision); if [ -n "$r" ]; then echo "${r:0:7}"; else echo "${1#sha256:}" | cut -c1-12; fi; }

# For the app to read: written whole, then renamed, so it never reads half a file.
put() {
  local name=$1; shift
  python3 - "$UPD/$name" "$@" <<'PY'
import json, os, sys
path, pairs = sys.argv[1], sys.argv[2:]
data = {}
for pair in pairs:
    k, _, v = pair.partition("=")
    if k.endswith(":json"):
        k = k[:-5]
        try:
            v = json.loads(v) if v else None
        except ValueError:
            v = None
    data[k] = v
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(data, f)
os.chmod(tmp, 0o644)
os.replace(tmp, path)
PY
}
state() { put state.json "state=$1" "message=${2:-}" "at=$(now)"; }

# The app's own folder for downloads, owned by the container's user (uid 10001), who has
# no account on the host. Newer Ubuntu's install (the Rust coreutils) refuses a numeric
# owner that has no account, so this sets it with Python, which only needs the number.
updates_dir() {
  mkdir -p "$UPD" && chmod 755 "$UPD"
  python3 -c 'import os,sys; os.chown(sys.argv[1], 10001, 10001)' "$UPD"
}

# The systemd units that run this, written by this — install.sh and the cutover call
# it, so there is one copy of them.
if [ "$mode" = units ]; then
  updates_dir
  cat >/etc/systemd/system/corneateam-update.service <<EOF
[Unit]
Description=CorneaTeam: look for a new version (downloads it; installs nothing)
After=docker.service

[Service]
Type=oneshot
ExecStart=/opt/corneateam/update.sh check
EOF
  cat >/etc/systemd/system/corneateam-update.timer <<'EOF'
[Unit]
Description=CorneaTeam: look for a new version every ten minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=10min
RandomizedDelaySec=60

[Install]
WantedBy=timers.target
EOF
  cat >/etc/systemd/system/corneateam-update-request.service <<EOF
[Unit]
Description=CorneaTeam: what the owner asked for on Admin (update, or look now)
After=docker.service

[Service]
Type=oneshot
ExecStart=/opt/corneateam/update.sh request
EOF
  cat >/etc/systemd/system/corneateam-update-request.path <<'EOF'
[Unit]
Description=CorneaTeam: watch for the owner's update request

[Path]
PathExists=/opt/corneateam/updates/request.json
Unit=corneateam-update-request.service

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now corneateam-update.timer corneateam-update-request.path >/dev/null 2>&1
  echo "update units installed"
  exit 0
fi

[ -f .installed ] || { echo "not installed yet; nothing to update"; exit 0; }
updates_dir

healthy() {
  local end=$((SECONDS + ${1:-180}))
  while [ $SECONDS -lt $end ]; do
    if curl -fsS --max-time 5 http://127.0.0.1:8000/api/setup 2>/dev/null | grep -q '"active"'; then
      return 0
    fi
    sleep 5
  done
  return 1
}

running() {
  local r
  r=$(docker inspect -f '{{.Image}}' "$(docker compose ps -q app)" 2>/dev/null || true)
  [ -n "$r" ] || r=$(docker image inspect -f '{{.Id}}' "$LOCAL")
  echo "$r"
}

# Whether image $1 is older than image $2 (30 Nov 2026): its commit is in $2's history
# (the changes label), or it was built before it. Never offered, never installed.
older_than() {
  local nr rr
  nr=$(label "$1" org.opencontainers.image.revision)
  rr=$(label "$2" org.opencontainers.image.revision)
  [ -n "$nr" ] && [ "$nr" = "$rr" ] && return 1
  if [ -n "$nr" ] && label "$2" corneateam.changes | grep -q "\"$nr\""; then
    return 0
  fi
  local nb rb
  nb=$(label "$1" org.opencontainers.image.created)
  rb=$(label "$2" org.opencontainers.image.created)
  [ -n "$nb" ] && [ -n "$rb" ] && [[ "$nb" < "$rb" ]]
}

# The owner's choice of channel (30 Nov 2026), written to .env where every run reads it.
set_channel() {
  local want=$1 by=${2:-the owner}
  touch .env
  if grep -q '^CORNEATEAM_CHANNEL=' .env; then
    sed -i "s/^CORNEATEAM_CHANNEL=.*/CORNEATEAM_CHANNEL=$want/" .env
  else
    printf 'CORNEATEAM_CHANNEL=%s\n' "$want" >> .env
  fi
  log "channel set to $want by $by (was ${channel:-stable})"
  channel=$want
  IMAGE=${CORNEATEAM_IMAGE:-ghcr.io/dvali/corneateamapp:$channel}
}

# ── the HTTPS proxy's rules ──────────────────────────────────────────────────
# The Caddyfile travels with the app too (15 Nov 2026): the copy the running version
# carries replaces caddy/Caddyfile, as update.sh replaces itself. Until then it
# reached a server only at install, so a fix to it — reading the visitor's address
# behind Cloudflare, the first — never reached a clinic already running.
#
# Only a file nobody edited: caddy/Caddyfile is replaced only while it is still the
# Caddyfile.app beside it, the one the install (or the last of these) put there. A
# maintainer's hand edit is left alone, and the version's file is put beside it as
# caddy/Caddyfile.offered to compare. The new file is checked by the running Caddy
# before it goes in, the change is a `caddy reload` (open connections are kept),
# and a reload that fails puts the old file back. Run after an update and by every
# check, so the first update to carry this still brings its Caddyfile: the old
# updater installs the new one, whose next check does it.
caddy_sync() {
  local cur=caddy/Caddyfile ship=Caddyfile.app new=caddy/Caddyfile.new
  [ -f "$cur" ] && [ -f "$ship" ] || return 0
  if ! docker run --rm --entrypoint cat "$LOCAL" /app/web/install/Caddyfile.app >"$new" 2>/dev/null \
      || [ ! -s "$new" ]; then
    rm -f "$new"
    return 0
  fi
  if cmp -s "$new" "$ship"; then
    rm -f "$new"
    return 0
  fi
  if ! cmp -s "$cur" "$ship"; then
    if ! cmp -s "$new" caddy/Caddyfile.offered 2>/dev/null; then
      mv "$new" caddy/Caddyfile.offered
      log "caddy/Caddyfile was edited by hand, so it is left as it is; this version's is caddy/Caddyfile.offered"
    fi
    rm -f "$new"
    return 0
  fi
  chmod 644 "$new"
  if ! docker compose exec -T caddy caddy validate --config /etc/caddy/Caddyfile.new \
      --adapter caddyfile >/dev/null 2>>update.log; then
    log "this version's Caddyfile did not pass Caddy's check; the one in place stays"
    rm -f "$new"
    return 1
  fi
  cp -p "$cur" caddy/Caddyfile.before-update
  mv "$new" "$cur"
  if docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile \
      --adapter caddyfile >/dev/null 2>>update.log; then
    cp -p "$cur" "$ship"
    rm -f caddy/Caddyfile.offered
    log "the Caddyfile was updated (the one before is caddy/Caddyfile.before-update)"
    return 0
  fi
  mv caddy/Caddyfile.before-update "$cur"
  docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile \
    --adapter caddyfile >/dev/null 2>>update.log || true
  log "Caddy would not reload with this version's Caddyfile; the one before is back"
  return 1
}

# ── look ─────────────────────────────────────────────────────────────────────
check() {
  caddy_sync || true
  local new bad=false
  if ! docker pull -q "$IMAGE" >/dev/null 2>&1; then
    echo "could not download $IMAGE"
    return 1
  fi
  new=$(docker image inspect -f '{{.Id}}' "$IMAGE")
  [ "$new" = "$(cat bad-image 2>/dev/null || true)" ] && bad=true
  local older=false
  [ "$new" != "$(running)" ] && older_than "$new" "$(running)" && older=true
  put available.json \
    "revision=$(label "$new" org.opencontainers.image.revision)" \
    "builtAt=$(label "$new" org.opencontainers.image.created)" \
    "changes:json=$(label "$new" corneateam.changes)" \
    "bad:json=$bad" "older:json=$older" "channel=${channel:-stable}" "checkedAt=$(now)" \
    'features:json=["restore","channel"]'
  if [ "$new" != "$(running)" ] && [ "$bad" = false ] && [ "$older" = false ]; then
    echo "$(rev "$new") is downloaded and offered on Admin"
  else
    echo "nothing new ($(rev "$(running)") runs)"
  fi
}

# ── install ──────────────────────────────────────────────────────────────────
apply() {
  local old new
  old=$(running)
  new=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true)
  if [ -z "$new" ] || [ "$new" = "$old" ]; then
    state idle "Already on the newest version."
    return 0
  fi
  if [ "$new" = "$(cat bad-image 2>/dev/null || true)" ]; then
    state failed "That version failed here before; it is not installed again."
    return 0
  fi
  if older_than "$new" "$old"; then
    state idle "The ${channel:-stable} channel's version is older than the one running; it is not installed."
    return 0
  fi

  state updating "Taking a backup"
  log "updating $(rev "$old") -> $(rev "$new")"
  if ! docker compose exec -T app python -m app.backup before-update >>update.log 2>&1; then
    log "the backup before the update failed; not updating"
    state failed "The backup before the update failed, so nothing was changed."
    return 1
  fi
  log "backup taken"

  # From here the app is restarting; it reads this file again when it is back.
  state updating "Restarting with the new version"
  docker tag "$old" "$PREVIOUS"
  docker tag "$new" "$LOCAL"
  docker compose up -d app

  if healthy 180; then
    log "now on $(rev "$new")"
    state done "Updated to $(rev "$new")."
    rm -f bad-image
    # The updater travels with the app: the next run uses the copy this version carries.
    if docker run --rm --entrypoint cat "$LOCAL" /app/web/install/update.sh >update.sh.new 2>/dev/null \
        && [ -s update.sh.new ] && bash -n update.sh.new; then
      if ! cmp -s update.sh.new update.sh; then
        chmod 755 update.sh.new && mv update.sh.new update.sh
        log "the updater itself was updated"
      fi
    fi
    rm -f update.sh.new
    caddy_sync || true
    docker image prune -f >/dev/null
    check >/dev/null || true
    return 0
  fi

  log "$(rev "$new") did not answer within three minutes; going back to $(rev "$old")"
  docker compose logs --no-color --tail 80 app >>update.log 2>&1 || true
  printf '%s\n' "$new" > bad-image
  docker tag "$old" "$LOCAL"
  docker compose up -d app
  if healthy 180; then
    log "rolled back to $(rev "$old")"
    state failed "The new version did not start, so the app went back to $(rev "$old"). Nothing else changed."
  else
    log "ROLLED BACK BUT NOT ANSWERING: the backup above is the way back; needs the maintainer"
    state failed "The update failed and the app is not answering. Ask the maintainer."
  fi
  check >/dev/null || true
  return 1
}

# ── put a backup back ────────────────────────────────────────────────────────
# The app stays up while the zip is checked and the current data backed up, and is
# stopped only for the swap: `python -m app.restore apply` runs in a one-off container
# with the app's volumes, so no open connection is left holding the old files.
rstate() { put restore.json "state=$1" "message=${2:-}" "name=${rname:-}" "at=$(now)"; }

put_back() {   # $1 the zip's name, $2 who; the app must be stopped
  docker compose run --rm --no-deps -T app python -m app.restore apply "$1" --by "$2" >>update.log 2>&1
}

restore() {
  rname=$1
  local by=${2:-the maintainer} before
  if ! [[ $rname =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\.zip$ ]]; then
    rstate failed "No such backup."
    echo "not a backup's name: $rname" >&2
    return 1
  fi
  log "restore of $rname asked for by $by"
  rstate restoring "Checking the backup"
  if ! docker compose exec -T app python -m app.restore check "$rname" >>update.log 2>&1; then
    log "$rname did not pass its check; nothing changed"
    rstate failed "That backup did not pass its check, so nothing was changed."
    return 1
  fi
  rstate restoring "Saving a copy of the data as it is now"
  if ! before=$(docker compose exec -T app python -m app.backup before-restore 2>>update.log | tr -d '\r' | tail -1) \
      || [ -z "$before" ]; then
    log "the backup before the restore failed; not restoring"
    rstate failed "The copy of the current data could not be taken, so nothing was changed."
    return 1
  fi
  log "the data as it was is kept as before-restore/$before"

  rstate restoring "Restoring — the app is restarting"
  docker compose stop app >>update.log 2>&1
  if put_back "$rname" "$by"; then
    docker compose up -d app >>update.log 2>&1
    if healthy 180; then
      log "restored $rname"
      rstate done "Restored. The data as it was before is kept as $before."
      return 0
    fi
    log "the app did not answer on $rname; putting $before back"
    docker compose logs --no-color --tail 80 app >>update.log 2>&1 || true
    docker compose stop app >>update.log 2>&1
  else
    log "putting $rname in place failed; putting $before back"
  fi
  if put_back "$before" "rollback"; then
    docker compose up -d app >>update.log 2>&1
    if healthy 180; then
      rstate failed "The restore did not work, so the data was put back as it was. Nothing is lost."
      return 1
    fi
  else
    docker compose up -d app >>update.log 2>&1
  fi
  log "RESTORE FAILED AND THE APP IS NOT ANSWERING: needs the maintainer ($before holds the data as it was)"
  rstate failed "The restore failed and the app is not answering. Ask the maintainer."
  return 1
}

case "$mode" in
  restore)
    if [ -z "${2:-}" ]; then
      docker compose exec -T app python -m app.restore list
    else
      restore "$2" "${3:-the maintainer}"
    fi ;;
  check)
    check ;;
  apply)
    check >/dev/null || true
    apply ;;
  request)
    [ -f "$UPD/request.json" ] || exit 0
    action=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("action",""))' \
             "$UPD/request.json" 2>/dev/null || true)
    by=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("by",""))' \
         "$UPD/request.json" 2>/dev/null || true)
    name=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("name",""))' \
           "$UPD/request.json" 2>/dev/null || true)
    want=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("channel",""))' \
           "$UPD/request.json" 2>/dev/null || true)
    rm -f "$UPD/request.json"
    case "$action" in
      check)
        state checking "Looking for a new version"
        if check >/dev/null; then state idle ""; else state idle "Could not reach the download just now."; fi ;;
      channel)
        case "$want" in
          early|stable) ;;
          *) echo "ignoring a channel request naming no known channel"; exit 0 ;;
        esac
        set_channel "$want" "$by"
        state checking "Looking for the newest $want version"
        if check >/dev/null; then state idle ""; else state idle "Could not reach the download just now."; fi ;;
      apply)
        log "update asked for by ${by:-the owner}"
        apply ;;
      restore)
        restore "$name" "${by:-the owner}" ;;
      *) echo "ignoring a request with no known action" ;;
    esac ;;
  *)
    echo "usage: update.sh check | apply | request | restore [<backup>] | units" >&2
    exit 2 ;;
esac
