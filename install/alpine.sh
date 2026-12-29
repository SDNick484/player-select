#!/bin/sh
# install/alpine.sh - install Player Select on Alpine Linux (OpenRC + BusyBox crond).
#
# Run as root from a checkout of this repository:
#   apk add git
#   git clone https://github.com/SDNick484/player-select.git
#   cd player-select && sh install/alpine.sh
#
# Optional settings, passed as environment variables:
#   PORT             catalog port (default 8486)
#   BACKUP_SCHEDULE  cron schedule for the nightly database backup (default "30 3 * * *": 03:30 daily)
#   NAV              header link to another page, LABEL=URL with no spaces,
#                    e.g. NAV=Steam=http://steam-host:8484/
#   TZ_NAME          set the system time zone, e.g. America/New_York (default: leave as is)
#
# Safe to re-run: code is updated, your data and persons.json are kept, and the options above are remembered.
# The service's settings are in /etc/conf.d/player-select: a re-run adds what is missing there and changes only
# PORT and NAV, and only when they are given. Set NAV= (empty) to remove a link.
#
# A new install runs as the player-select user with its data in /var/lib/player-select. An install made before
# that was the layout keeps its user (games) and its data (/home/games): nothing is moved.
#
# On a host where ha-deploy's release mode deploys the app (/opt/player-select/current exists) it changes nothing.
set -eu

SRC=$(cd "$(dirname "$0")/.." && pwd)
PREFIX=/opt/player-select
STATE=/var/lib/player-select
CONF=/etc/conf.d/player-select
INIT=/etc/init.d/player-select
OLD_HOME=/home/games   # where installs kept everything before $STATE

say() { printf '\n==> %s\n' "$*"; }
[ "$(id -u)" = 0 ] || { echo "Run as root."; exit 1; }
[ -f /etc/alpine-release ] || { echo "This installer is for Alpine Linux. See the README for other systems."; exit 1; }
if [ -e "$PREFIX/current" ] || [ -L "$PREFIX/current" ]; then
  echo "$PREFIX/current exists: Player Select is deployed by ha-deploy here, so nothing was changed."
  echo "Upgrades come from merges to main. For settings: vim $CONF, then rc-service player-select restart."
  exit 1
fi

# ---- settings: the command line, then $CONF, then the options an older installer saved, then the default
conf_has() { [ -f "$CONF" ] && grep -q "^$1=" "$CONF"; }
conf_get() { # conf_get KEY: its value in $CONF, read the way OpenRC does; empty when absent
  if conf_has "$1"; then
    (set +eu; unset "$1"; . "$CONF" >/dev/null 2>&1; eval "printf '%s' \"\$$1\"")
  fi
}
SAVED=/etc/player-select.conf
SAVED_PORT=""; SAVED_NAV=""; SAVED_TZ_NAME=""; SAVED_BACKUP_SCHEDULE=""
[ -f "$SAVED" ] && . "$SAVED"
GIVEN_PORT="${PORT:-}"
GIVEN_NAV="${NAV+yes}"
PORT="${GIVEN_PORT:-$(conf_get PORT)}"
PORT="${PORT:-${SAVED_PORT:-8486}}"
if [ -z "$GIVEN_NAV" ]; then
  if conf_has NAV; then NAV=$(conf_get NAV); else NAV=$SAVED_NAV; fi
fi
BACKUP_SCHEDULE="${BACKUP_SCHEDULE:-${SAVED_BACKUP_SCHEDULE:-30 3 * * *}}"
TZ_NAME="${TZ_NAME:-${SAVED_TZ_NAME:-}}"

# Which layout: what $CONF says. Where it says nothing, an install from before $STATE keeps what it has. Its init
# script names the paths itself; without one, its saved options or its database give it away.
LAYOUT=new
if grep -qs -- "--data $OLD_HOME/data " "$INIT"; then
  LAYOUT=old
elif [ ! -f "$CONF" ] && [ ! -d "$STATE/data" ] && { [ -f "$SAVED" ] || [ -f "$OLD_HOME/data/player_select.db" ]; }; then
  LAYOUT=old
fi
RUN_USER=$(conf_get RUN_USER); DATA_DIR=$(conf_get DATA_DIR)
PERSONS_FILE=$(conf_get PERSONS_FILE); LOG_DIR=$(conf_get LOG_DIR)
if [ "$LAYOUT" = old ]; then
  RUN_USER="${RUN_USER:-games}"
  DATA_DIR="${DATA_DIR:-$OLD_HOME/data}"
  PERSONS_FILE="${PERSONS_FILE:-$OLD_HOME/persons.json}"
  LOG_DIR="${LOG_DIR:-$OLD_HOME/logs}"
else # the defaults in deploy/player-select.initd
  RUN_USER="${RUN_USER:-player-select}"
  DATA_DIR="${DATA_DIR:-$STATE/data}"
  PERSONS_FILE="${PERSONS_FILE:-$STATE/persons.json}"
  LOG_DIR="${LOG_DIR:-/var/log/player-select}"
fi

case "$PORT" in *[!0-9]*) echo "PORT must be a number."; exit 1;; esac
case "$NAV" in *[[:space:]\'\"]*) echo "NAV must not contain spaces or quotes."; exit 1;; esac
bad_tz() { echo "TZ_NAME=$TZ_NAME: no such time zone (no /usr/share/zoneinfo/$TZ_NAME). $1"; exit 1; }
# Checked before anything changes. Without tzdata yet (a minimal image) it is checked again once apk has installed
# it, still before /etc/localtime is touched.
if [ -n "$TZ_NAME" ] && [ -d /usr/share/zoneinfo ] && [ ! -f "/usr/share/zoneinfo/$TZ_NAME" ]; then
  bad_tz "Nothing was changed."
fi

say "Installing packages"
apk add --no-cache python3 tzdata ca-certificates sqlite >/dev/null </dev/null

if [ -n "$TZ_NAME" ]; then
  [ -f "/usr/share/zoneinfo/$TZ_NAME" ] || bad_tz "Only the packages were installed."
  say "Setting time zone to $TZ_NAME"
  rm -f /etc/localtime   # it may be a symlink into zoneinfo: cp would write through it
  cp "/usr/share/zoneinfo/$TZ_NAME" /etc/localtime
  echo "$TZ_NAME" > /etc/timezone
fi

say "Creating the unprivileged '$RUN_USER' user"
# An account that exists is reused as it is, never modified (stock Alpine already has 'games', which the old layout
# runs as), so nothing here relies on its home directory or login shell: every path is explicit.
if id "$RUN_USER" >/dev/null 2>&1; then
  echo "Existing '$RUN_USER' account reused as is (not modified)."
else
  grep -q "^$RUN_USER:" /etc/group || addgroup -S "$RUN_USER"
  adduser -S -D -H -h "$STATE" -s /sbin/nologin -G "$RUN_USER" "$RUN_USER"
fi
case "$DATA_DIR/" in
  "$STATE"/*) # as ha-deploy would create it
    [ -d "$STATE" ] || { mkdir -p "$STATE"; chmod 0750 "$STATE"; }
    chown "$RUN_USER:$RUN_USER" "$STATE";;
esac
[ -d "$LOG_DIR" ] || { mkdir -p "$LOG_DIR"; chmod 0750 "$LOG_DIR"; }
mkdir -p "$DATA_DIR/imports" "$DATA_DIR/backups"
chmod 0700 "$DATA_DIR" "$DATA_DIR/imports" "$DATA_DIR/backups"   # the database and its backups are personal data

say "Installing to $PREFIX"
# deploy/build.sh is the one list of what ships. Each entry is replaced wholesale, so files removed from the
# repository do not linger in its directories.
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
HADEPLOY_OUT="$STAGE" sh "$SRC/deploy/build.sh"
install -d -m 0755 "$PREFIX"
for p in "$STAGE"/*; do
  rm -rf "${PREFIX:?}/${p##*/}"
  cp -pR "$p" "$PREFIX/"
done

# COMMIT is what /healthz reports, in the format ha-deploy writes into a release: the commit, then owner/name (empty
# without a GitHub origin). Only a clean checkout is a commit; otherwise there is no file rather than a wrong one.
rm -f "$PREFIX/COMMIT"
repo_git() { git --no-optional-locks -c "safe.directory=$SRC" -C "$SRC" "$@" 2>/dev/null; }
if [ -e "$SRC/.git" ] && SHA=$(repo_git rev-parse --verify -q 'HEAD^{commit}') &&
   DIRTY=$(repo_git status --porcelain --untracked-files=no) && [ -z "$DIRTY" ]; then
  REPO=$(repo_git config --get remote.origin.url |
    sed -n 's#^.*github\.com[:/]\([A-Za-z0-9-]*/[A-Za-z0-9._-]*\)$#\1#p' | sed 's/\.git$//' || true)
  printf '%s\n%s\n' "$SHA" "$REPO" > "$PREFIX/COMMIT"
  chmod 0644 "$PREFIX/COMMIT"
  echo "Commit $SHA"
else
  echo "Not a clean git checkout (or git is not installed): /healthz will not name a commit."
fi

# The person seed. Written once and never overwritten; the owner edits it (names and colors are personal data).
# The server follows the file on every start, so replacing the placeholder name removes "Player 1" from the picker.
if [ ! -f "$PERSONS_FILE" ]; then
  umask 077
  printf '[{"name": "Player 1", "color": "#4c78a8"}]\n' > "$PERSONS_FILE"
  umask 022
  echo "Wrote $PERSONS_FILE with a placeholder person (replace it with your names, then: rc-service player-select restart)"
fi
touch "$LOG_DIR/server.log"
chown -R "$RUN_USER:$RUN_USER" "$DATA_DIR" "$PERSONS_FILE" "$LOG_DIR"
chown -R root:root "$PREFIX"

say "Writing settings to $CONF"
conf_set() { # conf_set KEY VALUE: replace the line, keeping everything else in the file
  LINE="$1='$2'" awk -v key="$1=" 'index($0, key) == 1 { print ENVIRON["LINE"]; next } { print }' "$CONF" > "$STAGE/conf"
  cat "$STAGE/conf" > "$CONF"
}
conf_add() { # conf_add KEY VALUE COMMENT: only when the file does not set it
  conf_has "$1" || printf "# %s\n%s='%s'\n" "$3" "$1" "$2" >> "$CONF"
}
mkdir -p /etc/conf.d
if [ ! -f "$CONF" ]; then
  echo "# Settings of the player-select service (/etc/init.d/player-select). Restart it after a change." > "$CONF"
  chmod 0644 "$CONF"
elif [ -n "$(tail -c 1 "$CONF")" ]; then
  echo >> "$CONF"   # its last line has no newline
fi
if [ -n "$GIVEN_PORT" ] && conf_has PORT; then conf_set PORT "$PORT"; fi
if [ -n "$GIVEN_NAV" ] && conf_has NAV; then conf_set NAV "$NAV"; fi
conf_add PORT "$PORT" "Port to listen on"
conf_add NAV "$NAV" "Header link to another page, LABEL=URL with no spaces or quotes; empty for none"
conf_add RUN_USER "$RUN_USER" "The user (and group) the server runs as"
conf_add DATA_DIR "$DATA_DIR" "The database, imports/, and backups/"
conf_add PERSONS_FILE "$PERSONS_FILE" "The people in the person picker"
conf_add LOG_DIR "$LOG_DIR" "server.log and backup.log"

say "Scheduling the nightly backup ($BACKUP_SCHEDULE)"
# Replace only this project's block, so other jobs in the same crontab survive. backup.sh does the dating
# itself: crontab would treat a % in an inline $(date +%F) as a newline.
mkdir -p /etc/crontabs
TAB=/etc/crontabs/$RUN_USER
touch "$TAB"
for t in "$TAB" /etc/crontabs/games /etc/crontabs/player-select; do   # RUN_USER may have been changed since
  if [ -f "$t" ] && grep -q '^# BEGIN player-select$' "$t"; then
    sed -i '/^# BEGIN player-select$/,/^# END player-select$/d' "$t"
  fi
done
cat >> "$TAB" <<EOT
# BEGIN player-select
$BACKUP_SCHEDULE  $PREFIX/backup.sh $DATA_DIR >> $LOG_DIR/backup.log 2>&1
# END player-select
EOT
chmod 0600 "$TAB"
rc-update add crond default >/dev/null 2>&1 || true
rc-service crond restart >/dev/null 2>&1 || rc-service crond start

say "Installing the catalog service (port $PORT)"
install -m 0755 "$SRC/deploy/player-select.initd" "$INIT"
rc-update add player-select default >/dev/null 2>&1 || true
rc-service player-select restart >/dev/null 2>&1 || rc-service player-select start

IP=$(ip -4 -o addr show 2>/dev/null | awk '$2 != "lo" {print $4; exit}' | cut -d/ -f1)
sleep 1
if wget -q -O /dev/null "http://127.0.0.1:$PORT/healthz" 2>/dev/null; then
  echo "Catalog running: http://${IP:-<this-host>}:$PORT/"
else
  echo "WARNING: the catalog didn't answer; check $LOG_DIR/server.log"
fi

cat > "$SAVED" <<EOT
# Written by install/alpine.sh; reused on re-runs. Pass a variable again to change it.
# The port and the link that count are the ones in $CONF; these are copies.
SAVED_PORT='$PORT'
SAVED_NAV='$NAV'
SAVED_TZ_NAME='$TZ_NAME'
SAVED_BACKUP_SCHEDULE='$BACKUP_SCHEDULE'
EOT

say "Done"
echo "Settings: $CONF"
echo "Persons: $PERSONS_FILE"
echo "Data and backups: $DATA_DIR"
echo "Back up now: su -s /bin/sh $RUN_USER -c '$PREFIX/backup.sh $DATA_DIR'"
echo "Logs: $LOG_DIR/"
