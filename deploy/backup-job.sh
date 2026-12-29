#!/bin/sh
# The nightly backup under ha-deploy's release mode (deploy/app.toml, [[cron]]). It runs once a day
# from /opt/player-select/current as the service user, with an empty environment and nowhere for
# its output to go, so it reads the service's own settings and writes its own log. A plain install
# does not use it: there the installer schedules backup.sh in the service user's crontab.
set -eu
DATA_DIR=""
LOG_DIR=""
if [ -r /etc/conf.d/player-select ]; then . /etc/conf.d/player-select; fi
exec /opt/player-select/current/backup.sh "${DATA_DIR:-/var/lib/player-select/data}" \
  >> "${LOG_DIR:-/var/log/player-select}/backup.log" 2>&1
