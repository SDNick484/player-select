#!/bin/sh
# CI: rehearse ha-deploy's release mode against this repo, with the real deployer, in a throwaway
# Alpine container of the deploy host's release.
#
#   docker run --rm -v "$PWD:/src:ro" alpine:3.24 sh /src/deploy/rehearse.sh
#
# It installs ha-deploy (pinned below), then:
#   0. installs the commit under test (A) on a clean host: the player-select user, its data in
#      /var/lib/player-select, /healthz reporting A; then removes it again
#   1. installs the last commit that had the old layout (the games user, /home/games), with a marker
#      in the data directory and one in the persons file, and upgrades it to A with the installer:
#      the user, the paths, the port, and the link stay
#   2. moves the data with the commands in the README, taken from the README itself
#   3. adopts the running install at A: the service restarts from /opt/player-select/current, /healthz
#      reports A, both markers are intact, and the nightly backup is the release's
#   4. deploys a second commit (B)
#   5. deploys a commit that cannot start (C) and sees the deployer put B back by itself
#   6. removes what the plain install left and checks that a restart and the backup still work, that the
#      installer then changes nothing, and that a release refuses data outside /var/lib/player-select
# Prints "ALL OK" last. It tests the commit that is checked out (HEAD), not uncommitted changes, and
# needs the history back to OLD_SHA. What it cannot show: OpenRC as PID 1, the real network, and the
# real data.
#
# `a && b || fail` is meant as it reads: fail when either is false.
# shellcheck disable=SC2015
set -eu

# The ha-deploy commit this was written against. Bump it with the contract.
HA_DEPLOY_REPO=https://github.com/SDNick484/ha-deploy
HA_DEPLOY_SHA=0937d9738b5f4f50d03361e2a17309cc462715c3
# The last commit whose installer put everything in /home/games. Never bump it: it is what an install
# from before /var/lib/player-select looks like.
OLD_SHA=e0a3140207646b65267c86f52c489589254131fe

ID=player-select
SERVICE=player-select
SVC_USER=player-select
REPO=SDNick484/player-select
DEST=/opt/player-select
CONF=/etc/conf.d/player-select
DATA=/var/lib/player-select/data
PERSONS=/var/lib/player-select/persons.json
LOGS=/var/log/player-select
PORT=8586
URL=http://127.0.0.1:$PORT
CHECKOUT=/srv/apps/player-select
ROOT_CLONE=/usr/local/src/player-select
ORIGIN=/srv/origin/player-select.git
WORK=/srv/origin/work
STATE=/var/lib/ha-deploy-status/$ID.json
CRON_JOB=/etc/periodic/daily/player-select-backup

step() { printf '\n==== %s\n' "$*"; }
dump() {
	# shellcheck disable=SC2012  # newest two by mtime; the deployer names these logs
	for f in $(ls -t /var/log/ha-deploy/$ID/*.log 2>/dev/null | head -n 2); do
		printf '\n---- %s\n' "$f"; tail -n 60 "$f"
	done
	for f in $LOGS/server.log $LOGS/backup.log /home/games/logs/server.log $CONF "$STATE"; do
		[ -f "$f" ] && { printf '\n---- %s\n' "$f"; tail -n 30 "$f"; }
	done
	return 0
}
fail() {
	printf '\nFAIL: %s\n' "$*" >&2
	echo "::error title=Release rehearsal failed::$*"
	dump
	exit 1
}
ok() { printf 'ok: %s\n' "$*"; }
as_deploy() { su -s /bin/sh deploy -c "cd / && $*"; }
git_deploy() { as_deploy "git -c user.name=Rehearsal -c user.email=rehearsal@example.com $*"; }
health() { curl -s -m 5 "$URL/healthz" 2>/dev/null || true; }
wait_health() {   # wait_health BODY
	for _ in $(seq 100); do [ "$(health)" = "$1" ] && return 0; sleep 0.2; done
	return 1
}
wait_commit() { wait_health "{\"status\": \"ok\", \"commit\": \"$1\"}"; }
state() { python3 -c 'import json, sys; print(eval(sys.argv[2], {"s": json.load(open(sys.argv[1]))}))' "$STATE" "$1"; }
# The server's pid, from /proc: the supervisor's command line also holds the server's arguments, so
# match the interpreter.
server_pid() {
	for d in /proc/[0-9]*; do
		if tr '\0' ' ' <"$d/cmdline" 2>/dev/null | grep -q '^[^ ]*python[^ ]* [^ ]*player_select_server\.py '; then
			echo "${d#/proc/}"
			return 0
		fi
	done
	return 0
}
# "<user> <command line>" of the running server.
server() {
	pid=$(server_pid)
	[ -n "$pid" ] || return 0
	echo "$(stat -c %U "/proc/$pid") $(tr '\0' ' ' <"/proc/$pid/cmdline" | sed 's/ $//')"
}
runs() {   # runs USER CODE_DIR DATA PERSONS: exactly this, with the port and the link the first install was given
	[ "$(server)" = "$1 /usr/bin/python3 $2/player_select_server.py --port $PORT --data $3 --persons $4 --nav $NAV" ]
}
runs_release() {   # runs_release WHEN
	runs $SVC_USER $DEST/current $DATA $PERSONS || fail "$1 the service is: $(server)"
}
# Two markers, each checked twice: as files, and through the running service (the person from the persons file is
# in the picker, with the row the old install's database already had for that name).
person() {   # person: the marker person's database id, from the API
	curl -s -m 5 "$URL/api/catalog" | python3 -c 'import json, sys
print(next((p["id"] for p in json.load(sys.stdin)["persons"] if p["name"] == "Rehearsal Marker"), ""))'
}
markers() {   # markers WHEN DATA PERSONS
	[ "$(cat "$2/marker")" = marker ] || fail "$1 lost the marker in $2"
	cmp -s "$3" /tmp/persons.marker || fail "$1 changed $3"
	[ "$(person)" = "$PERSON_ID" ] || fail "$1 the marker person has id '$(person)', expected $PERSON_ID"
}
releases_print() {
	readlink $DEST/current
	find $DEST /etc/init.d/$SERVICE $CONF -exec stat -c '%n %F %s %Y %a %U:%G' {} + | sort
}
dest_holds() { find $DEST -mindepth 1 -maxdepth 1 | sed "s#^$DEST/##" | sort | tr '\n' ' '; }
run_backup() {   # run_backup WHEN: the daily job, the way crond's run-parts starts it
	rm -f $DATA/backups/*.db
	$CRON_JOB || fail "the backup job failed $1"
	db=$(find $DATA/backups -name 'player_select-*.db')
	[ -n "$db" ] || fail "the backup job wrote no copy $1"
	[ "$(stat -c '%U %a' "$db")" = "$SVC_USER 600" ] || fail "the backup is $(stat -c '%U %a' "$db") $1"
	[ "$(sqlite3 "$db" "SELECT id FROM person WHERE name = 'Rehearsal Marker'")" = "$PERSON_ID" ] ||
		fail "the backup does not hold the database $1"
	tail -n 1 $LOGS/backup.log | grep -q "wrote $db" || fail "backup.log does not say so $1"
}

step "What the host already has: OpenRC with crond, git, curl"
apk add --no-cache openrc busybox-openrc git curl su-exec python3 >/dev/null
printf 'rc_sys="docker"\nrc_provide="loopback net"\n' >>/etc/rc.conf   # it has booted, and the network is the host's
mkdir -p /run/openrc /etc/logrotate.d && touch /run/openrc/softlevel

step "ha-deploy at ${HA_DEPLOY_SHA%"${HA_DEPLOY_SHA#???????}"}"
mkdir -p /usr/local/src
git clone -q "$HA_DEPLOY_REPO" /usr/local/src/ha-deploy
git -C /usr/local/src/ha-deploy -c advice.detachedHead=false checkout -q "$HA_DEPLOY_SHA"
sh /usr/local/src/ha-deploy/install.sh >/tmp/ha-deploy-install.log 2>&1 ||
	{ cat /tmp/ha-deploy-install.log; fail "ha-deploy's install.sh failed"; }

step "The repo: A is the commit under test, B is a good change, C cannot start"
src_git() { git -c safe.directory=/src -C /src "$@"; }
A=$(src_git rev-parse HEAD) || fail "/src is not a git checkout that works in here (a git worktree does not)"
src_git merge-base --is-ancestor $OLD_SHA "$A" || fail "/src does not have the history back to $OLD_SHA"
install -d -o deploy -g deploy /srv/origin
git -c safe.directory='*' clone -q --bare file:///src $ORIGIN
chown -R deploy:deploy $ORIGIN
git_deploy "clone -q $ORIGIN $WORK"
git_deploy "-C $WORK checkout -q -B main $A"
as_deploy "echo '# rehearsal: release B' >>$WORK/player_select_server.py"
git_deploy "-C $WORK commit -q -am B"
B=$(as_deploy "git -C $WORK rev-parse HEAD")
as_deploy "echo 'raise SystemExit(\"rehearsal: release C cannot start\")' >$WORK/player_select_server.py"
git_deploy "-C $WORK commit -q -am C"
C=$(as_deploy "git -C $WORK rev-parse HEAD")
git_deploy "-C $WORK push -q -f $ORIGIN $A:refs/heads/main"
# Whoever asks GitHub for this repository gets the copy above: the deployer's root helper, which takes the source of
# a release from the registry's repo= and nowhere else, and the two clones the README has the owner make.
git config --system "url.file://$ORIGIN.insteadOf" "https://github.com/$REPO.git"
git config --system --add safe.directory $ORIGIN
as_deploy "git clone -q -b main https://github.com/$REPO.git $CHECKOUT"
git clone -q -b main "https://github.com/$REPO.git" $ROOT_CLONE
echo "A=$A B=$B C=$C"

NAV='Other=http://192.0.2.10:8484/'
printf '[{"name": "Rehearsal Marker", "color": "#4c78a8"}]\n' >/tmp/persons.marker

step "0. a new install of A on a clean host"
PORT=$PORT NAV=$NAV sh $ROOT_CLONE/install/alpine.sh >/tmp/setup-0.log 2>&1 || { cat /tmp/setup-0.log; fail "the installer failed"; }
wait_commit "$A" || fail "a new install answers '$(health)', expected commit A"
runs $SVC_USER $DEST $DATA $PERSONS || fail "a new install runs: $(server)"
[ "$(cat $DEST/COMMIT)" = "$A
$REPO" ] || fail "COMMIT is: $(cat $DEST/COMMIT)"
[ "$(stat -c '%U %a' $DATA/player_select.db)" = "$SVC_USER 600" ] || fail "the database is $(stat -c '%U %a' $DATA/player_select.db)"
[ -s $LOGS/server.log ] || fail "nothing is logged to $LOGS/server.log"
rc-service $SERVICE stop >/dev/null
rc-update -q del $SERVICE default
rm -rf $DEST /var/lib/player-select $LOGS $CONF /etc/player-select.conf /etc/init.d/$SERVICE /etc/crontabs/player-select
deluser $SVC_USER
ok "a new install runs as $SVC_USER from $DEST with its data in $DATA, and reports A"

step "1. an install in the old layout (${OLD_SHA%"${OLD_SHA#???????}"}), and its upgrade to A with the installer"
mkdir /tmp/old
src_git archive $OLD_SHA | tar -x -C /tmp/old
PORT=$PORT NAV=$NAV sh /tmp/old/install/alpine.sh >/tmp/setup-old.log 2>&1 || { cat /tmp/setup-old.log; fail "the old installer failed"; }
wait_health ok || fail "the old install answers '$(health)', expected ok"
cat /tmp/persons.marker >/home/games/persons.json
su-exec games sh -c 'echo marker >/home/games/data/marker'
rc-service $SERVICE restart >/dev/null
wait_health ok || fail "the old install did not restart"
PERSON_ID=$(person)
[ -n "$PERSON_ID" ] || fail "the marker person is not in the old install's catalog"
sh $ROOT_CLONE/install/alpine.sh >/tmp/setup-1.log 2>&1 || { cat /tmp/setup-1.log; fail "the installer failed over the old install"; }
wait_commit "$A" || fail "the upgraded install answers '$(health)', expected commit A"
runs games $DEST /home/games/data /home/games/persons.json || fail "after the upgrade the service is: $(server)"
[ ! -e /var/lib/player-select ] || fail "the upgrade created /var/lib/player-select"
markers "the upgrade" /home/games/data /home/games/persons.json
ok "the upgraded install reports A, still as games with its data in /home/games"

step "2. the move, as the README has it"
awk '/deploy\/rehearse.sh runs the next block as it is written here/ { found = 1; next }
	found && /^ *```sh$/ { on = 1; next }
	on && /^ *```$/ { exit }
	on { sub(/^   /, ""); print }' $ROOT_CLONE/README.md >/tmp/move.sh
grep -q '^mv /home/games/data ' /tmp/move.sh || fail "the README's move block was not found"
sh /tmp/move.sh || fail "the README's move block failed"
wait_commit "$A" || fail "after the move the service answers '$(health)', expected commit A"
runs $SVC_USER $DEST $DATA $PERSONS || fail "after the move the service is: $(server)"
markers "the move" $DATA $PERSONS
[ ! -e /home/games/data ] && [ ! -e /home/games/persons.json ] || fail "the move left data in /home/games"
[ "$(stat -c %a /root/player-select-before-move.tar.gz)" = 600 ] || fail "the copy taken before the move is readable by others"
tar -tzf /root/player-select-before-move.tar.gz | grep -qx data/player_select.db || fail "the copy taken before the move has no database"
if grep -q player-select /etc/crontabs/games; then fail "the move left the old backup job"; fi
[ -z "$(find /var/lib/player-select ! -user $SVC_USER)" ] || fail "not everything that moved belongs to $SVC_USER"
ok "the plain install runs as $SVC_USER with its data in /var/lib/player-select, and both markers survive"

step "3. adopt at A, over the running plain install"
cat >/etc/ha-deploy/projects.conf <<REG
$ID name="Player Select" mode=release repo=$REPO src=$CHECKOUT dest=$DEST service=$SERVICE user=$SVC_USER health=$URL/healthz checks="release,installer"
REG
as_deploy "ha-deploy manifest-check $CHECKOUT/deploy/app.toml" || fail "deploy/app.toml is not a valid manifest"
as_deploy "ha-deploy manifest-check $CHECKOUT/deploy/app.toml --project $ID" || fail "deploy/app.toml is outside the registry pins"
/opt/ha-deploy/bin/ha-deploy-root sync-doas   # what `rc-service ha-deploy reload` does for the registry
as_deploy "ha-deploy adopt $ID" || fail "adopt failed"
wait_commit "$A" || fail "health is '$(health)' after adopt, expected A"
[ "$(readlink $DEST/current)" = "releases/$A" ] || fail "current points at $(readlink $DEST/current)"
runs_release "after adopt"
[ "$(state 's["result"]')" = adopted ] || fail "state file result is $(state 's["result"]')"
markers adopt $DATA $PERSONS
cmp -s /etc/init.d/$SERVICE $DEST/current/deploy/player-select.initd || fail "adopt did not install the release's init script"
rc-update show default | grep -q " $SERVICE " || fail "the service is not in the default runlevel"
run_backup "after adopt"
ok "adopted: the service runs releases/A, health reports A, the markers survive, and the release's backup job works"

step "4. deploy B"
git_deploy "-C $WORK push -q $ORIGIN $B:refs/heads/main"
as_deploy "ha-deploy run $ID deploy" >/dev/null || fail "deploy of B failed"
wait_commit "$B" || fail "health is '$(health)', expected B"
runs_release "after B"
[ "$(state '(s["result"], s["running"], s["previous"])')" = "('deployed', '$B', '$A')" ] || fail "state file after B: $(state 's')"
loose=$(find $DEST/releases $DEST/current ! -type l \( ! -user root -o -perm -0020 -o -perm -0002 \) | head -n 5)
[ -z "$loose" ] || fail "not root-owned, or writable by others, in a release: $loose"
markers "the deploy of B" $DATA $PERSONS
ok "deployed B: health reports B, and the markers survive"

step "5. deploy C, which cannot start: the deployer must put B back"
backups=$(ls $DATA/backups)
git_deploy "-C $WORK push -q $ORIGIN $C:refs/heads/main"
if as_deploy "ha-deploy run $ID deploy" >/dev/null; then fail "deploy of C reported success"; fi
wait_commit "$B" || fail "health is '$(health)' after the rollback, expected B"
runs_release "after the rollback"
[ "$(state 's["result"]')" = rolled_back ] || fail "state file result is $(state 's["result"]')"
[ "$(state "'$C' in s['bad']")" = True ] || fail "C is not on the state file's bad list"
grep -q 'release C cannot start' $LOGS/server.log || fail "C was never started"
markers "the rollback" $DATA $PERSONS
[ -n "$backups" ] && [ "$(ls $DATA/backups)" = "$backups" ] || fail "the rollback changed the nightly backups"
ok "C was rolled back: health reports B, C is marked bad, and the markers and the nightly backups survive"

step "6. without what the plain install left in $DEST"
find $DEST -mindepth 1 -maxdepth 1 ! -name releases ! -name current -exec rm -rf {} +
rm -rf /home/games/logs /etc/player-select.conf /root/player-select-before-move.tar.gz
[ "$(dest_holds)" = "current releases " ] || fail "$DEST holds: $(dest_holds)"
rc-service $SERVICE restart >/dev/null
wait_commit "$B" || fail "after a restart health is '$(health)', expected B"
runs_release "without the leftovers"
markers "removing the leftovers" $DATA $PERSONS
run_backup "without the leftovers"
ok "the service and its backup need only $DEST/current"

before=$(releases_print)
pid=$(server_pid)
if sh $ROOT_CLONE/install/alpine.sh >/tmp/setup-6.log 2>&1; then fail "the installer did not refuse an adopted host"; fi
grep -q 'deployed by ha-deploy' /tmp/setup-6.log || { cat /tmp/setup-6.log; fail "the installer did not say why it stopped"; }
[ "$(releases_print)" = "$before" ] && [ "$(server_pid)" = "$pid" ] || fail "the installer changed an adopted host"
ok "the installer leaves an adopted host alone"

cp $CONF /tmp/conf.good
sed -i "s#^DATA_DIR=.*#DATA_DIR='/home/games/data'#" $CONF
if rc-service $SERVICE restart >/tmp/refused.log 2>&1; then fail "a release started with its data outside /var/lib/player-select"; fi
grep -q 'Move them first' /tmp/refused.log || { cat /tmp/refused.log; fail "the refusal does not say what to do"; }
cat /tmp/conf.good >$CONF
rc-service $SERVICE start >/dev/null
wait_commit "$B" || fail "health is '$(health)' with the settings put back, expected B"
ok "a release refuses to start on data that ha-deploy would not snapshot"

rc-service $SERVICE stop >/dev/null
printf '\nALL OK\n'
