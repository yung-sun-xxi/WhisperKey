#!/bin/bash
#
# Test scripts/ci-runner/install.sh without root: the copy of the runner's
# program on a small fake runner folder, and the order of the steps under
# --dry-run with launchctl and ps replaced. Changes nothing outside a temporary
# folder. CI does not run it.
#
#   scripts/ci-runner/test-install.sh
#   scripts/ci-runner/test-install.sh --copy FROM TO    only copy a real runner's
#                                      program with install.sh's own copy step
#
# Exit 0: every line says ok.

# The variables set below are read by the sourced script.
# shellcheck source=install.sh disable=SC1091,SC2034,SC2329
. "$(dirname "$0")/install.sh"

if [ "${1:-}" = --copy ]; then
  copy_program "$2" "$3"
  exit
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ci-runner-test.XXXXXX") || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
BAD=0
expect() { # description, then the command
  local what="$1"
  shift
  if "$@"; then say "ok   $what"; else say "BAD  $what"; BAD=1; fi
}
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
real_dir() { [ -d "$1" ] && [ ! -L "$1" ]; }

# --- the copy -------------------------------------------------------------------
OLD="$TMP/owner/actions-runner-whisperkey"
NEW="$TMP/ci/actions-runner"
mkdir -p "$OLD"/{bin.1,bin.2,externals.1,externals.2/node/bin,externals.2/node/lib,_work,_diag}
ln -s "$OLD/bin.2" "$OLD/bin"
ln -s "$OLD/externals.2" "$OLD/externals"
ln -s ../lib/npm.js "$OLD/externals.2/node/bin/npm"
for f in bin.1/Runner.Listener bin.2/Runner.Listener externals.2/node/lib/npm.js config.sh run.sh runsvc.sh \
  .runner .runner_migrated .credentials .credentials_rsaparams .env .path .service update.finished _work/x _diag/x; do
  echo "$f" >"$OLD/$f"
done
chmod +x "$OLD/config.sh"
copy_program "$OLD" "$NEW"

expect "bin is a real folder" real_dir "$NEW/bin"
expect "externals is a real folder" real_dir "$NEW/externals"
expect "bin holds the version in use" grep -qs bin.2 "$NEW/bin/Runner.Listener"
expect "a link inside externals stays a link" [ "$(readlink "$NEW/externals/node/bin/npm")" = ../lib/npm.js ]
expect "no link points into the owner's folder" [ -z "$(find "$NEW" -type l -lname "$TMP/owner/*")" ]
expect "config.sh is copied, still executable" [ -x "$NEW/config.sh" ]
expect "runsvc.sh is copied" [ -f "$NEW/runsvc.sh" ]
for f in bin.1 bin.2 externals.1 externals.2 _work _diag .runner .runner_migrated .credentials \
  .credentials_rsaparams .env .path .service update.finished; do
  expect "$f is left out" absent "$NEW/$f"
done

# setup_runner takes config.sh as the sign of a finished copy.
BROKEN="$TMP/broken-runner"
mkdir -p "$BROKEN"
cp "$OLD/config.sh" "$BROKEN/config.sh"
copy_program "$BROKEN" "$TMP/partial" 2>/dev/null
expect "a copy without bin fails" [ $? != 0 ]
expect "a failed copy leaves no config.sh, so a rerun copies again" absent "$TMP/partial/config.sh"

# --- the order of the steps -----------------------------------------------------
OWNER=owner
OWNER_UID=501
OWNER_HOME="$TMP/owner"
OLD_RUNNER="$OLD"
OLD_PLIST="$OWNER_HOME/Library/LaunchAgents/$OLD_LABEL.plist"
DAEMON_PLIST="$TMP/daemon.plist"
RUNNER_HOME="$TMP/ci"
RUNNER_DIR="$TMP/ci-runner-not-there"
HELDU_HOME="$TMP/heldu"
mkdir -p "$HELDU_HOME" "$(dirname "$OLD_PLIST")"
touch "$OLD_PLIST"
chmod 750 "$OWNER_HOME" "$RUNNER_HOME" "$HELDU_HOME"
LOADED="gui/501/$OLD_LABEL"
PS="$OLD/bin/Runner.Listener"
launchctl() { [ "$1" = print ] && [ "$2" = "$LOADED" ]; }
ps() { printf '%s\n' /sbin/launchd "$PS"; }
line_of() { printf '%s\n' "$OUT" | grep -nF -- "$1" | head -1 | cut -d: -f1; }
before() { [ -n "$(line_of "$1")" ] && [ -n "$(line_of "$2")" ] && [ "$(line_of "$1")" -lt "$(line_of "$2")" ]; }
says() { printf '%s\n' "$OUT" | grep -qF -- "$1"; }

DRY=1
OUT=$(install_all)
expect "install: the old runner stops before the daemon starts" before "bootout gui/501/$OLD_LABEL" "bootstrap system"
expect "install: copies the runner's program before the old runner stops" before "rsync -a $OLD/bin/ $RUNNER_DIR/bin/" "bootout gui/501"
for home in "$RUNNER_HOME" "$HELDU_HOME" "$OWNER_HOME"; do
  expect "install: closes ${home#"$TMP"/} before the daemon starts" before "chmod 700 $home" "bootstrap system"
done
expect "install: an idle old runner is not busy" says "none running"

chmod 000 "$RUNNER_HOME"
OUT=$(OLD_RUNNER="$TMP/gone"; install_all)
expect "dry run: a closed home and no old runner do not stop it" [ $? = 0 ]
expect "dry run: says the closed home hides the runner's steps" says "is closed to"
chmod 750 "$RUNNER_HOME"

# The way back was removed with the old runner: asking for it must change nothing.
OUT=$("$SELF" --dry-run rollback 2>&1)
expect "rollback is refused as unknown" [ $? = 2 ]
expect "rollback runs no step" fails says "would run"

# The real run, up to its first step that would change something.
DRY=0
create_user() { say CHANGED; exit 9; }
PS="$OLD/bin.2/Runner.Worker"
OUT=$(install_all 2>&1)
expect "install: a running job stops it with exit 1" [ $? = 1 ]
expect "install: a running job stops it before any change" fails says CHANGED
expect "install: a running job is named as the reason" says "running a job"
PS="$TMP/other-runner/bin/Runner.Worker"
expect "a job of another runner does not count" fails old_process Runner.Worker

if [ "$BAD" = 0 ]; then say "test-install: green"; else say "test-install: RED"; fi
exit "$BAD"
