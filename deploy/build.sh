#!/bin/sh
# Put everything the app needs to run into $HADEPLOY_OUT. This is the one list of what ships:
# ha-deploy's release mode runs it to build a release (deploy/app.toml names it as `build`), and
# install/alpine.sh runs it to fill a staging directory that it then copies to /opt/player-select.
#
# ha-deploy runs it as an unprivileged user, in a read-only export of the commit, with only PATH,
# HOME, HADEPLOY_OUT, and HADEPLOY_SHA set. $HADEPLOY_OUT is an existing, empty directory, given as
# an absolute path. There is no venv: the server needs only Python's standard library. COMMIT (what
# /healthz reports) is written by the deployer or the installer, never here.
set -eu
: "${HADEPLOY_OUT:?run by ha-deploy or install/alpine.sh, or set it to an empty directory}"
cd "$(dirname "$0")/.."

cp player_select_server.py backup.sh catalog.html "$HADEPLOY_OUT/"
cp -R ps data_static migrations "$HADEPLOY_OUT/"

# The same modes whatever the checkout's umask was, and no bytecode from a developer's tree.
find "$HADEPLOY_OUT" -name __pycache__ -prune -exec rm -rf {} +
find "$HADEPLOY_OUT" -mindepth 1 -type d -exec chmod 0755 {} +
find "$HADEPLOY_OUT" -type f -exec chmod 0644 {} +
chmod 0755 "$HADEPLOY_OUT/player_select_server.py" "$HADEPLOY_OUT/backup.sh"
