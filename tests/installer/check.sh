#!/bin/sh
# tests/installer/check.sh - run install/alpine.sh with the system commands stubbed: a fresh install and two
# re-runs (what a re-run must keep and must not duplicate), refusals, and an upgrade of an install in the old
# /home/games layout, whose user and paths must not change. The installed server is then started for real.
#
# It changes /etc, /opt, /var and /home, so it only runs where that is safe: inside the python:3.12-alpine CI
# container, or anywhere else when INSTALLER_TEST_OK=1 (a throwaway VM or container). On a machine that
# isn't Alpine, set FAKE_USERS=1 as well: adduser, addgroup and chown are stubbed, since there is no BusyBox
# adduser, and the health check then runs the server as the current user instead of as the service user.
#
#   docker run --rm -v "$PWD":/src:ro python:3.12-alpine sh /src/tests/installer/check.sh
set -eu

SRC=$(cd "$(dirname "$0")/../.." && pwd)
if [ "${INSTALLER_TEST_OK:-}" != 1 ] && [ ! -f /.dockerenv ] && [ ! -f /etc/alpine-release ]; then
  echo "Refusing to run: this changes /etc, /opt, /var and /home. Use a container, or set INSTALLER_TEST_OK=1." >&2
  exit 2
fi

STUBS=$(mktemp -d)
CALLS=$STUBS/calls.log
: > "$CALLS"
made_alpine_release=0
made_zoneinfo=0
tz_saved=""
server_pid=""
fail=0

# shellcheck disable=SC2317,SC2329  # runs from the EXIT trap (older shellcheck says SC2317, newer SC2329)
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; fi
  [ "$made_alpine_release" = 1 ] && rm -f /etc/alpine-release
  [ "$made_zoneinfo" = 1 ] && rm -f /usr/share/zoneinfo/Etc/UTC
  if [ -n "$tz_saved" ]; then # put the host's time zone files back
    rm -f /etc/localtime /etc/timezone
    cp -P "$tz_saved/localtime" /etc/localtime 2>/dev/null || true
    cp -P "$tz_saved/timezone" /etc/timezone 2>/dev/null || true
  fi
  rm -rf "$STUBS"
}
trap cleanup EXIT

ok()  { printf 'ok    %s\n' "$1"; }
bad() { printf 'FAIL  %s\n' "$1" >&2; fail=1; }
check() { # check "description" command...
  desc=$1; shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}
count() { grep -c "$1" "$2" || true; }

# ---- stubs: record the call, do nothing
for cmd in apk rc-service rc-update wget ip; do
  cat > "$STUBS/$cmd" <<EOF
#!/bin/sh
echo "$cmd \$*" >> "$CALLS"
exit 0
EOF
  chmod +x "$STUBS/$cmd"
done
if [ "${FAKE_USERS:-}" = 1 ]; then
  for cmd in adduser addgroup chown; do
    printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit 0\n' "$cmd" "$CALLS" > "$STUBS/$cmd"
    chmod +x "$STUBS/$cmd"
  done
  # shellcheck disable=SC2016  # the stub's own $1 and $@ must stay literal
  printf '#!/bin/sh\ncase "${1:-}" in games|player-select) exit 1;; esac\nexec /usr/bin/id "$@"\n' > "$STUBS/id"
  chmod +x "$STUBS/id"
fi
PATH="$STUBS:$PATH"
export PATH

[ -f /etc/alpine-release ] || { echo "3.20.0" > /etc/alpine-release; made_alpine_release=1; }
# The installer copies the zone file when TZ_NAME is given.
if [ ! -f /usr/share/zoneinfo/Etc/UTC ]; then
  mkdir -p /usr/share/zoneinfo/Etc
  : > /usr/share/zoneinfo/Etc/UTC
  made_zoneinfo=1
fi

# The installer rewrites these when TZ_NAME is given; restore them on exit.
tz_saved=$STUBS/tz
mkdir -p "$tz_saved"
cp -P /etc/localtime "$tz_saved/localtime" 2>/dev/null || true
cp -P /etc/timezone "$tz_saved/timezone" 2>/dev/null || true

PREFIX=/opt/player-select
SAVED=/etc/player-select.conf
INIT=/etc/init.d/player-select
CONF=/etc/conf.d/player-select
STATE=/var/lib/player-select
OLD_HOME=/home/games

# The layout under test: the checks and helpers below read these.
SVC_USER=player-select
DATA=$STATE/data
PERSONS=$STATE/persons.json
LOGS=/var/log/player-select
TAB=/etc/crontabs/$SVC_USER

clean() { # a machine that has never had the installer (matters when this is re-run in the same VM, too)
  rm -f "$SAVED" "$INIT" "$CONF" "$OLD_HOME/persons.json" /etc/crontabs/player-select /etc/crontabs/games
  rm -rf "$PREFIX" "$STATE" /var/log/player-select "$OLD_HOME/data" "$OLD_HOME/logs"
  mkdir -p /etc/crontabs /etc/init.d
}
clean

# git, which the installer asks for the commit: there is none in python:3.12-alpine, and /src may be a git worktree,
# whose .git does not resolve in a container. $STUBS/git.commit and $STUBS/git.dirty say what it answers. The real
# git is used in deploy/rehearse.sh.
SHA=0123456789abcdef0123456789abcdef01234567
cat > "$STUBS/git" <<EOF
#!/bin/sh
case "\$*" in
  *rev-parse*) cat "$STUBS/git.commit";;
  *status*) if [ -f "$STUBS/git.dirty" ]; then echo " M ps/db.py"; fi;;
  *remote.origin.url*) echo https://github.com/example/player-select.git;;
esac
EOF
chmod +x "$STUBS/git"
echo "$SHA" > "$STUBS/git.commit"

# An unrelated job, and a block from an older install that must be replaced rather than duplicated.
cat > "$TAB" <<'EOF'
0 3 * * * /usr/local/bin/other-job.sh
# BEGIN player-select
1 1 * * 1  /old/path/backup.sh >> /old.log 2>&1
# END player-select
30 6 * * * /usr/local/bin/another-job.sh
EOF

run() { # run label [VAR=value ...]
  label=$1; shift
  printf '\n--- %s\n' "$label"
  env "$@" sh "$SRC/install/alpine.sh" > "$STUBS/out.$label" 2>&1 || { cat "$STUBS/out.$label" >&2; bad "$label: installer exited non-zero"; return 1; }
  ok "$label: installer exited 0"
}

# shellcheck disable=SC2317,SC2329  # called through check(), which older shellcheck cannot follow
# Fetch a URL with the real interpreter (wget is stubbed in PATH).
http_get() { python3 -c 'import sys, urllib.request; sys.stdout.write(urllib.request.urlopen(sys.argv[1], timeout=5).read().decode())' "$1"; }

# What the installed init script makes of the installed settings, read in the order OpenRC reads them:
# init_var command_args. OpenRC's own variables and functions are not needed for that.
# shellcheck disable=SC2016  # expanded by the inner shell
init_var() { sh -c '. "$1"; . "$2"; eval "printf %s \"\$$3\""' sh "$CONF" "$INIT" "$1"; }
# shellcheck disable=SC2317,SC2329  # called through check()
args_are() { [ "$(init_var command_args)" = "$1" ]; }
# shellcheck disable=SC2317,SC2329  # called through check()
args_have() { init_var command_args | grep -qF -- "$1"; }
# shellcheck disable=SC2317,SC2329  # called through check()
owned_by() { # owned_by USER PATH...
  owner=$1; shift
  for f in "$@"; do [ "$(stat -c %U "$f")" = "$owner" ] || return 1; done
}

# shellcheck disable=SC2317,SC2329  # called through check()
# Start the installed server with the installed --data and --persons, ask /healthz, stop it.
# service_healthy [COMMIT]: the commit it must report; none when not given.
service_healthy() {
  want='{"status": "ok"}'
  [ -z "${1:-}" ] || want="{\"status\": \"ok\", \"commit\": \"$1\"}"
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  pidfile=/tmp/player-select-check.$$.pid
  rm -f "$pidfile"
  if [ "${FAKE_USERS:-}" = 1 ]; then
    sh -c 'echo $$ > "$1"; shift; exec "$@"' sh "$pidfile" python3 "$PREFIX/player_select_server.py" \
      --port "$port" --bind 127.0.0.1 --data "$DATA" --persons "$PERSONS" > "$STUBS/server.log" 2>&1 &
  else
    su -s /bin/sh -c "echo \$\$ > '$pidfile'; exec python3 '$PREFIX/player_select_server.py' --port $port --bind 127.0.0.1 --data '$DATA' --persons '$PERSONS'" "$SVC_USER" \
      > "$STUBS/server.log" 2>&1 &
  fi
  server_pid=$!
  answer=""
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    answer=$(http_get "http://127.0.0.1:$port/healthz" 2>/dev/null) && break
    sleep 0.5
  done
  inner=$(cat "$pidfile" 2>/dev/null || true)
  if [ -n "$inner" ]; then kill "$inner" 2>/dev/null || true; fi
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  server_pid=""
  rm -f "$pidfile"
  [ "$answer" = "$want" ] || { cat "$STUBS/server.log" >&2; return 1; }
}

# ================================================================== first install
run first PORT=8586 'NAV=Steam=http://steam.example.com:8484/' TZ_NAME=Etc/UTC 'BACKUP_SCHEDULE=0 4 * * *'

check "saves the port" grep -q "SAVED_PORT='8586'" "$SAVED"
check "saves the nav link" grep -q "SAVED_NAV='Steam=http://steam.example.com:8484/'" "$SAVED"
check "saves the time zone name" grep -q "SAVED_TZ_NAME='Etc/UTC'" "$SAVED"
check "saves the backup schedule" grep -q "SAVED_BACKUP_SCHEDULE='0 4 \* \* \*'" "$SAVED"
check "init script uses the port, persons file, data dir and nav link" args_are \
  "$PREFIX/player_select_server.py --port '8586' --data '$DATA' --persons '$PERSONS' --nav 'Steam=http://steam.example.com:8484/'"
check "init script is executable" test -x "$INIT"
check "init script is the repository's, unchanged" cmp -s "$INIT" "$SRC/deploy/player-select.initd"
check "the service runs as player-select" test "$(init_var command_user)" = player-select:player-select
check "the service logs to /var/log/player-select" test "$(init_var output_log)" = "$LOGS/server.log"
check "the settings file is mode 644" test "$(stat -c %a "$CONF")" = 644
check "nothing was put where the old layout has its data" test ! -e "$OLD_HOME/data" -a ! -e "$OLD_HOME/persons.json"
printf '%s\nexample/player-select\n' "$SHA" > "$STUBS/COMMIT"
check "COMMIT is in the deployer's format: the commit, then owner/name" cmp -s "$PREFIX/COMMIT" "$STUBS/COMMIT"
check "COMMIT is mode 644" test "$(stat -c %a "$PREFIX/COMMIT")" = 644
mkdir "$STUBS/built"
HADEPLOY_OUT="$STUBS/built" sh "$SRC/deploy/build.sh"
cp "$STUBS/COMMIT" "$STUBS/built/"
check "ships exactly what deploy/build.sh builds, and COMMIT" diff -r "$STUBS/built" "$PREFIX"
check "unrelated cron line before the block is kept" grep -qx '0 3 \* \* \* /usr/local/bin/other-job.sh' "$TAB"
check "unrelated cron line after the block is kept" grep -qx '30 6 \* \* \* /usr/local/bin/another-job.sh' "$TAB"
check "the old block's schedule is gone" sh -c "! grep -q '/old/path' '$TAB'"
check "the new schedule runs backup.sh with the data dir" grep -qF "0 4 * * *  $PREFIX/backup.sh $DATA" "$TAB"
check "the cron line has no percent sign" sh -c "! grep -q '%' '$TAB'"
check "exactly one BEGIN" test "$(count '^# BEGIN player-select$' "$TAB")" = 1
check "exactly one END" test "$(count '^# END player-select$' "$TAB")" = 1
check "installed the executables, mode 755" sh -c "for f in player_select_server.py backup.sh; do [ \"\$(stat -c %a '$PREFIX'/\$f)\" = 755 ] || exit 1; done"
check "installed catalog.html, mode 644" test "$(stat -c %a "$PREFIX/catalog.html")" = 644
check "installed the ps package, migrations and data_static" \
  test -f "$PREFIX/ps/importer.py" -a -f "$PREFIX/migrations/001_init.sql" -a -f "$PREFIX/data_static/gameeye_id_maps.json"
check "installed files are mode 644 and directories 755" sh -c "
  [ \"\$(stat -c %a '$PREFIX/ps/importer.py')\" = 644 ] && [ \"\$(stat -c %a '$PREFIX/ps')\" = 755 ] &&
  [ \"\$(stat -c %a '$PREFIX/migrations')\" = 755 ] && [ \"\$(stat -c %a '$PREFIX/data_static/gameeye_id_maps.json')\" = 644 ]"
check "no bytecode caches were installed" sh -c "! find '$PREFIX' -name __pycache__ | grep -q ."
check "installs the sqlite package" grep -q '^apk add .*sqlite' "$CALLS"
check "enabled and restarted the service" grep -q '^rc-service player-select restart' "$CALLS"
check "sets the time zone" grep -qx 'Etc/UTC' /etc/timezone
check "creates the data directory" test -d "$DATA"
check "imports/ is mode 700" test "$(stat -c %a "$DATA/imports")" = 700
check "backups/ exists" test -d "$DATA/backups"
check "the data directory is mode 700" test "$(stat -c %a "$DATA")" = 700
check "backups/ is mode 700" test "$(stat -c %a "$DATA/backups")" = 700
check "persons.json holds the placeholder person" \
  grep -qx '\[{"name": "Player 1", "color": "#4c78a8"}\]' "$PERSONS"
check "persons.json is mode 600" test "$(stat -c %a "$PERSONS")" = 600
check "the installed server and its modules import (rc-service is stubbed, so nothing started it)" \
  sh -c "cd '$PREFIX' && python3 -c 'import player_select_server, ps.importer'"
if [ "${FAKE_USERS:-}" != 1 ]; then
  check "the player-select account was created, with no login shell" grep -q '^player-select:.*:/sbin/nologin$' /etc/passwd
  check "the data, persons.json and the logs are owned by player-select" \
    owned_by player-select "$STATE" "$DATA" "$DATA/imports" "$DATA/backups" "$PERSONS" "$LOGS" "$LOGS/server.log"
  check "the code is owned by root" test -z "$(find "$PREFIX" ! -user root)"
else
  check "the player-select account is created with no login shell" \
    grep -q -- "^adduser -S -D -H -h $STATE -s /sbin/nologin -G player-select player-select" "$CALLS"
fi
check "the printed backup hint uses su -s" grep -q "su -s /bin/sh $SVC_USER -c '$PREFIX/backup.sh $DATA'" "$STUBS/out.first"
check "service healthy: the installed server answers /healthz with ok and the commit" service_healthy "$SHA"

cp "$TAB" "$STUBS/tab.first"
# The owner edits persons.json between runs; later runs must never touch it.
echo '[{"name": "Player B", "color": "#e45756"}]' > "$PERSONS"
chmod 600 "$PERSONS"
cp "$PERSONS" "$STUBS/persons.before"
# So is the settings file: the owner's own lines must survive.
printf '# mine\nEXTRA=1\n' >> "$CONF"
cp "$CONF" "$STUBS/conf.before"
touch "$STUBS/git.dirty"

# ================================================================== re-run: nothing given
run second

check "keeps persons.json byte for byte" cmp -s "$PERSONS" "$STUBS/persons.before"
check "keeps persons.json mode 600" test "$(stat -c %a "$PERSONS")" = 600
check "keeps the settings file byte for byte" cmp -s "$CONF" "$STUBS/conf.before"
check "a checkout with local changes names no commit, and the old COMMIT is gone" test ! -e "$PREFIX/COMMIT"
check "/healthz then names none" service_healthy
rm "$STUBS/git.dirty"
check "remembers PORT" args_have "--port '8586' "
check "remembers NAV" args_have "--nav 'Steam=http://steam.example.com:8484/'"
check "remembers TZ_NAME" grep -q "SAVED_TZ_NAME='Etc/UTC'" "$SAVED"
check "remembers BACKUP_SCHEDULE" grep -qF "0 4 * * *  $PREFIX/backup.sh $DATA" "$TAB"
check "still exactly one BEGIN" test "$(count '^# BEGIN player-select$' "$TAB")" = 1
check "still exactly one END" test "$(count '^# END player-select$' "$TAB")" = 1
check "crontab is identical to after the first run" cmp -s "$TAB" "$STUBS/tab.first"
check "unrelated cron lines still there" sh -c "grep -qx '0 3 \* \* \* /usr/local/bin/other-job.sh' '$TAB' && grep -qx '30 6 \* \* \* /usr/local/bin/another-job.sh' '$TAB'"

# ================================================================== re-run: change one option, clear another
run third PORT=8686 NAV=

check "a given option replaces the saved one" args_have "--port '8686' "
check "an empty NAV removes the link" test -z "$(init_var command_args | grep -e --nav)"
check "the owner's lines in the settings file are kept" test "$(grep -cx -e '# mine' -e 'EXTRA=1' "$CONF")" = 2
check "each setting is there once" test "$(grep -c '^[A-Z_]*=' "$CONF")" = 7
check "the other saved option is kept" grep -qF "0 4 * * *  $PREFIX/backup.sh" "$TAB"
check "still exactly one block after the third run" test "$(count '^# BEGIN player-select$' "$TAB")" = 1
check "persons.json still untouched after the third run" cmp -s "$PERSONS" "$STUBS/persons.before"
check "the service still comes up healthy after the third run" service_healthy "$SHA"

# ================================================================== refusals
printf '\n--- refusals\n'
if env 'NAV=bad nav' sh "$SRC/install/alpine.sh" >/dev/null 2>&1; then bad "NAV with a space is refused"; else ok "NAV with a space is refused"; fi
# A mistyped time zone is refused before anything is changed: /etc/localtime, the saved options, packages.
cp -P /etc/localtime "$STUBS/localtime.before"
cp "$SAVED" "$STUBS/saved.before"
calls_before=$(wc -l < "$CALLS")
if env TZ_NAME=No/Such_Zone sh "$SRC/install/alpine.sh" > "$STUBS/out.badtz" 2>&1; then
  bad "a TZ_NAME with no zone file is refused"
else
  ok "a TZ_NAME with no zone file is refused"
fi
check "the refusal names the zone" grep -q "No/Such_Zone" "$STUBS/out.badtz"
check "the refusal leaves /etc/localtime in place" cmp -s /etc/localtime "$STUBS/localtime.before"
check "the refusal leaves the saved options alone" cmp -s "$SAVED" "$STUBS/saved.before"
check "the refusal runs no system command" test "$(wc -l < "$CALLS")" = "$calls_before"
if env PORT='8486;' sh "$SRC/install/alpine.sh" >/dev/null 2>&1; then bad "a PORT that is not a number is refused"; else ok "a PORT that is not a number is refused"; fi

# On a host that ha-deploy deploys to, nothing is changed.
listing() { find "$PREFIX" /etc "$STATE" -exec stat -c '%n %s %Y %a %U' {} + | sort; }
ln -s releases/x "$PREFIX/current"
listing > "$STUBS/tree.before"
if env PORT=9999 sh "$SRC/install/alpine.sh" > "$STUBS/out.adopted" 2>&1; then
  bad "an install that ha-deploy manages is refused"
else
  ok "an install that ha-deploy manages is refused"
fi
listing > "$STUBS/tree.after"
check "that refusal says who deploys it" grep -q "deployed by ha-deploy" "$STUBS/out.adopted"
check "that refusal changes no file" cmp -s "$STUBS/tree.before" "$STUBS/tree.after"
check "that refusal runs no system command" test "$(wc -l < "$CALLS")" = "$calls_before"

# ================================================================== upgrade of an install in the old layout
# What the installer left before /var/lib/player-select: everything in /home/games, run by the stock 'games' account,
# and an init script that names the paths itself. (deploy/rehearse.sh upgrades a real one.)
clean
SVC_USER=games
DATA=$OLD_HOME/data
PERSONS=$OLD_HOME/persons.json
LOGS=$OLD_HOME/logs
TAB=/etc/crontabs/games
# Stock Alpine (and so python:3.12-alpine) already has a 'games' account; the installer must reuse it untouched.
games_pre=0
id games >/dev/null 2>&1 && games_pre=1
grep '^games:' /etc/passwd > "$STUBS/games.before" || true
mkdir -p "$DATA/imports" "$DATA/backups" "$LOGS"
chmod 0700 "$DATA" "$DATA/imports" "$DATA/backups"
echo marker > "$DATA/marker"
echo '[{"name": "Player C", "color": "#54a24b"}]' > "$PERSONS"
chmod 600 "$PERSONS"
[ "$games_pre" = 0 ] || chown -R games:games "$OLD_HOME"
cp "$PERSONS" "$STUBS/persons.old"
cat > "$SAVED" <<'EOF'
# Written by install/alpine.sh; reused on re-runs. Pass a variable again to change it.
SAVED_PORT='8786'
SAVED_NAV='Steam=http://steam.example.com:8484/'
SAVED_TZ_NAME=''
SAVED_BACKUP_SCHEDULE='5 5 * * *'
EOF
cat > "$TAB" <<'EOF'
0 3 * * * /usr/local/bin/other-job.sh
# BEGIN player-select
5 5 * * *  /opt/player-select/backup.sh /home/games/data >> /home/games/logs/backup.log 2>&1
# END player-select
EOF
cp "$TAB" "$STUBS/tab.old"
cat > "$INIT" <<'EOF'
#!/sbin/openrc-run
name="player-select"
command="/usr/bin/python3"
command_args="/opt/player-select/player_select_server.py --port 8786 --data /home/games/data --persons /home/games/persons.json --nav Steam=http://steam.example.com:8484/"
command_user="games:games"
EOF

old_layout_kept() { # old_layout_kept WHEN
  check "$1: the port, link and paths are the old install's" args_are \
    "$PREFIX/player_select_server.py --port '8786' --data '$DATA' --persons '$PERSONS' --nav 'Steam=http://steam.example.com:8484/'"
  check "$1: the service still runs as games" test "$(init_var command_user)" = games:games
  check "$1: it still logs to /home/games/logs" test "$(init_var output_log)" = "$LOGS/server.log"
  check "$1: the init script is the repository's" cmp -s "$INIT" "$SRC/deploy/player-select.initd"
  check "$1: the data did not move" test "$(cat "$DATA/marker")" = marker
  check "$1: persons.json is untouched" cmp -s "$PERSONS" "$STUBS/persons.old"
  check "$1: the crontab is untouched" cmp -s "$TAB" "$STUBS/tab.old"
  check "$1: nothing was created for the new layout" \
    test ! -e "$STATE" -a ! -e /var/log/player-select -a ! -e /etc/crontabs/player-select
}
run upgrade
old_layout_kept upgrade
if [ "$games_pre" = 1 ] && [ "${FAKE_USERS:-}" != 1 ]; then
  check "a pre-existing games account is reused, and says so" grep -q "Existing 'games' account reused" "$STUBS/out.upgrade"
  check "the data tree is owned by games" owned_by games "$DATA" "$DATA/imports" "$PERSONS"
  grep '^games:' /etc/passwd > "$STUBS/games.after"
  check "the games account was not modified or duplicated" cmp -s "$STUBS/games.before" "$STUBS/games.after"
fi
check "the printed backup hint names the old user and path" grep -q "su -s /bin/sh games -c '$PREFIX/backup.sh $DATA'" "$STUBS/out.upgrade"
check "service healthy after the upgrade, with the commit" service_healthy "$SHA"
run upgrade-again
old_layout_kept "a second upgrade"

# The owner moved the data and changed the settings (README, Adopting an existing install): a re-run follows them.
mkdir -p "$STATE"
mv "$OLD_HOME/data" "$OLD_HOME/persons.json" "$STATE/"
DATA=$STATE/data
PERSONS=$STATE/persons.json
SVC_USER=player-select
sed -i -e "s#^RUN_USER=.*#RUN_USER='player-select'#" -e "s#^DATA_DIR=.*#DATA_DIR='$DATA'#" \
  -e "s#^PERSONS_FILE=.*#PERSONS_FILE='$PERSONS'#" -e "s#^LOG_DIR=.*#LOG_DIR='/var/log/player-select'#" "$CONF"
run moved
check "after a move: the service uses the new user" test "$(init_var command_user)" = player-select:player-select
check "after a move: the service uses the new paths" args_have "--data '$DATA' --persons '$PERSONS'"
check "after a move: nothing is put back in /home/games" test ! -e "$OLD_HOME/data" -a ! -e "$OLD_HOME/persons.json"
check "after a move: the backup job is in the new user's crontab" grep -qF "$PREFIX/backup.sh $DATA" /etc/crontabs/player-select
check "after a move: and only there" test "$(count player-select "$TAB")" = 0
check "after a move: the unrelated job is still in the old user's" grep -qx '0 3 \* \* \* /usr/local/bin/other-job.sh' "$TAB"
check "after a move: service healthy" service_healthy "$SHA"

echo
if [ "$fail" = 0 ]; then echo "installer checks passed"; else echo "installer checks FAILED" >&2; fi
exit "$fail"
