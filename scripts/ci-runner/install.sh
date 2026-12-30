#!/bin/bash
#
# Move WhisperKey's self-hosted CI runner from the owner's account to its own
# standard macOS user, whisperkey-ci (issue #268). A job then cannot reach the
# owner's files, desktop session or login keychain, nor the files of Heldu's CI
# user. Adapted from Heldu's scripts/ci-runner/install.sh (Heldu issue #833).
#
# Usage, once, by the owner from the repository's main folder:
#   sudo scripts/ci-runner/install.sh             install (the default)
#   sudo scripts/ci-runner/install.sh rollback    back to the runner under the owner
#   scripts/ci-runner/install.sh --dry-run [install|rollback]
#                                                 print every action, change nothing
#                                                 (needs no root)
#
# install refuses to start while the owner's runner is running a job. It is
# idempotent: a rerun skips what is already in place and runs the checks again.
# It changes, on this Mac:
#   - the user whisperkey-ci (standard, hidden, group staff, a random password that
#     is never printed or stored), home /Users/whisperkey-ci;
#   - home folders closed to mode 700: whisperkey-ci's, heldu-ci's if that user
#     exists, and the owner's if it is not 700 yet. Every user here is in group
#     staff, and macOS creates homes readable by staff;
#   - Xcode's license (accepted if not yet) and first launch;
#   - /Users/Shared/agent-state/builds (owner:staff 2775), the build slot's
#     state shared with the owner's sessions;
#   - /Users/whisperkey-ci/actions-runner: a copy of the runner's program from the
#     owner's runner folder, registered on GitHub as runner whisperkey-ci (labels
#     self-hosted, macOS, whisperkey), with AGENT_TOOLING=/Users/Shared/agent-tooling;
#   - the owner's runner LaunchAgent: stopped and renamed *.disabled-YYYYMMDD.
#     Its folder and its GitHub registration stay; it shows offline on GitHub;
#   - /Library/LaunchDaemons/actions.runner.yung-sun-xxi-WhisperKey.whisperkey-ci.plist,
#     loaded into the system domain, running as whisperkey-ci. It starts only after
#     the owner's runner has stopped, so no job lands on the old one in between.
# Nothing is ever deleted, and no keychain or keychain search list is written.
#
# rollback stops and renames the daemon (a job it is running is cut off), then
# restores and starts the owner's LaunchAgent. It keeps the user and its files,
# and leaves every home at 700: Heldu's CI depends on that. GitHub removes a
# runner offline for 14 days, so a rollback after that, or after the old
# registration was removed by hand, also needs the old runner registered again.
#
# The first CI run after the move builds from an empty cache: Xcode keys its
# cache by absolute path, and the work folder is a new one.
#
# Test: scripts/ci-runner/test-install.sh (no root, changes nothing).
#
# Exit codes: 0 done and every check passed; 1 a step or a check failed;
# 2 usage, or not run with sudo by the owner.

set -uo pipefail

# System tools first: this runs as root. Homebrew is here for gh.
PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
export PATH

RUNNER_USER="whisperkey-ci"
RUNNER_HOME="/Users/$RUNNER_USER"
RUNNER_DIR="$RUNNER_HOME/actions-runner"
RUNNER_LABEL="whisperkey"
HELDU_HOME="/Users/heldu-ci"
GH_REPO="yung-sun-xxi/WhisperKey"
LABEL="actions.runner.yung-sun-xxi-WhisperKey.$RUNNER_USER"
DAEMON_PLIST="/Library/LaunchDaemons/$LABEL.plist"
LOG_DIR="$RUNNER_HOME/Library/Logs/$LABEL"
OLD_LABEL="actions.runner.yung-sun-xxi-WhisperKey.whisperkey-MacBook-Air-Aleksandr"
SHARED_STATE="/Users/Shared/agent-state/builds"
SHARED_TOOLING="/Users/Shared/agent-tooling"
SHARED_TOOLS="build-slot.sh bundle-check.sh run-with-deadline.sh"
RUNNER_PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
STAMP=$(date +%Y%m%d)
# Absolute, since the script leaves the caller's folder (see "cd /" below).
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

DRY=0
CMD=install
FAILED=0
OLD_STOPPED=0

say() { printf '%s\n' "$*"; }
die() {
  printf 'STOP: %s\n' "$*" >&2
  if [ "$OLD_STOPPED" = 1 ]; then
    printf 'The old runner is stopped. Fix the cause and rerun, or go back to it: sudo %s rollback\n' "$SELF" >&2
  fi
  exit 1
}

# Run a command, or under --dry-run print it.
run() {
  if [ "$DRY" = 1 ]; then
    printf 'would run:'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

# Write a file as root with an owner and a mode, or under --dry-run print it.
write_file() { # path owner:group mode content
  if [ "$DRY" = 1 ]; then
    say "would write $1 ($2, $3):"
    printf '%s\n' "$4" | sed 's/^/    /'
    return 0
  fi
  printf '%s\n' "$4" >"$1" && chown "$2" "$1" && chmod "$3" "$1"
}

as_runner() { sudo -u "$RUNNER_USER" -H "$@"; }

# In the owner's security session, so gh reaches its token in his login Keychain.
as_owner() { launchctl asuser "$OWNER_UID" sudo -u "$OWNER" -H "$@"; }

find_owner() {
  if [ "$DRY" = 1 ]; then
    OWNER="${SUDO_USER:-$(id -un)}"
    say "dry run: nothing changes; owner $OWNER"
  else
    if [ "$(id -u)" != 0 ] || [ -z "${SUDO_USER:-}" ] || [ "$SUDO_USER" = root ]; then
      echo "Run it with sudo from the owner's account: sudo $SELF ${CMD}" >&2
      exit 2
    fi
    OWNER="$SUDO_USER"
  fi
  OWNER_HOME=$(dscl . -read "/Users/$OWNER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
  OWNER_UID=$(id -u "$OWNER" 2>/dev/null)
  [ -n "$OWNER_HOME" ] && [ -d "$OWNER_HOME" ] || die "no home folder for $OWNER"
  [ -n "$OWNER_UID" ] || die "no uid for $OWNER"
  OLD_RUNNER="$OWNER_HOME/actions-runner-whisperkey"
  OLD_PLIST="$OWNER_HOME/Library/LaunchAgents/$OLD_LABEL.plist"
}

is_loaded() { launchctl print "$1" >/dev/null 2>&1; } # domain/label

# Stop a launchd job and wait until launchd has let go of it: bootout can return
# before the job is gone, and a bootstrap right after it then fails.
unload() { # domain/label
  local i
  run launchctl bootout "$1"
  [ "$DRY" = 1 ] && return 0
  for i in $(seq 1 30); do
    is_loaded "$1" || return 0
    [ "$i" -lt 30 ] && sleep 1
  done
  return 1
}

# Is a program of the old runner running? Runner.Worker lives only while a job
# runs, Runner.Listener as long as the runner does.
old_process() { # Runner.Worker | Runner.Listener
  local list
  list=$(ps -axo comm=) || die "ps failed; cannot tell whether the old runner is busy"
  printf '%s\n' "$list" | awk -v dir="$OLD_RUNNER/" -v name="/$1" '
    index($0, dir) == 1 && substr($0, length($0) - length(name) + 1) == name { found = 1 }
    END { exit !found }'
}

# --- rollback -------------------------------------------------------------------
rollback() {
  local disabled=""
  if [ ! -f "$OLD_PLIST" ]; then
    disabled=$(find "$(dirname "$OLD_PLIST")" -maxdepth 1 -name "$OLD_LABEL.plist.disabled-*" 2>/dev/null | sort | tail -n 1)
    [ -n "$disabled" ] || die "neither $OLD_PLIST nor a disabled copy of it exists; nothing changed"
  fi

  say "== daemon $LABEL"
  if is_loaded "system/$LABEL"; then
    unload "system/$LABEL" || die "$LABEL does not stop"
  else
    say "   not loaded"
  fi
  if [ -f "$DAEMON_PLIST" ]; then
    run mv "$DAEMON_PLIST" "$DAEMON_PLIST.disabled-$STAMP" || die "cannot rename $DAEMON_PLIST"
  else
    say "   no $DAEMON_PLIST"
  fi

  say "== owner's runner $OLD_LABEL"
  if [ -n "$disabled" ]; then
    run mv "$disabled" "$OLD_PLIST" || die "cannot restore $OLD_PLIST"
  else
    say "   $OLD_PLIST in place"
  fi
  if is_loaded "gui/$OWNER_UID/$OLD_LABEL"; then
    say "   already loaded"
  else
    run launchctl bootstrap "gui/$OWNER_UID" "$OLD_PLIST" || die "launchctl bootstrap failed"
  fi

  # The owner's home stays 700: Heldu's CI depends on it.
  if [ "$DRY" = 1 ]; then
    say "dry run done"
  else
    say "rollback done; the user $RUNNER_USER and $RUNNER_DIR are kept"
  fi
}

# --- install --------------------------------------------------------------------
refuse_if_busy() {
  say "== jobs of the owner's runner"
  if ! old_process Runner.Worker; then
    say "   none running"
  elif [ "$DRY" = 1 ]; then
    say "   A JOB IS RUNNING: the real run stops here"
  else
    die "the owner's runner is running a job; rerun this when it has finished"
  fi
}

not_admin() {
  dsmemberutil checkmembership -U "$RUNNER_USER" -G admin 2>/dev/null | grep -q "is not a member"
}

create_user() {
  say "== user $RUNNER_USER"
  if id -u "$RUNNER_USER" >/dev/null 2>&1; then
    say "   exists (uid $(id -u "$RUNNER_USER"))"
  elif [ "$DRY" = 1 ]; then
    say "would run: sysadminctl -addUser $RUNNER_USER -fullName 'WhisperKey CI' -password <random, never printed> -home $RUNNER_HOME"
  else
    local password
    password=$(openssl rand -base64 30) || die "openssl rand failed"
    sysadminctl -addUser "$RUNNER_USER" -fullName "WhisperKey CI" -password "$password" -home "$RUNNER_HOME"
    unset password
    id -u "$RUNNER_USER" >/dev/null 2>&1 || die "sysadminctl did not create $RUNNER_USER"
  fi
  if [ ! -d "$RUNNER_HOME" ]; then
    run createhomedir -c -u "$RUNNER_USER"
    [ "$DRY" = 1 ] || [ -d "$RUNNER_HOME" ] || die "createhomedir did not create $RUNNER_HOME"
  fi
  run dscl . -create "/Users/$RUNNER_USER" IsHidden 1
  if [ "$DRY" = 0 ]; then
    local gid
    gid=$(dscl . -read "/Users/$RUNNER_USER" PrimaryGroupID | awk '{print $2}')
    [ "$gid" = 20 ] || die "$RUNNER_USER's primary group is $gid, not staff (20)"
    not_admin || die "$RUNNER_USER is an admin, or its groups cannot be read; it must be a standard user"
    say "   primary group staff (20), not an admin"
  fi
}

close_home() { # path; the mode only, an ACL stays
  if [ "$(stat -f %Lp "$1" 2>/dev/null)" = 700 ]; then
    say "   $1 is 700 already"
  else
    run chmod 700 "$1" || die "cannot close $1"
  fi
}

close_homes() {
  say "== home folders, mode 700"
  close_home "$RUNNER_HOME"
  if [ -d "$HELDU_HOME" ]; then
    close_home "$HELDU_HOME"
  else
    say "   no $HELDU_HOME"
  fi
  close_home "$OWNER_HOME"
}

setup_xcode() {
  say "== Xcode ($(xcode-select -p 2>/dev/null))"
  if xcodebuild -license check >/dev/null 2>&1; then
    say "   license accepted"
  else
    run xcodebuild -license accept || die "cannot accept Xcode's license"
  fi
  if xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
    say "   first launch done"
  else
    run xcodebuild -runFirstLaunch || die "Xcode's first launch failed"
  fi
}

setup_shared() {
  say "== shared state $SHARED_STATE"
  local dir
  for dir in "$(dirname "$SHARED_STATE")" "$SHARED_STATE"; do
    [ -d "$dir" ] || run mkdir "$dir" || die "cannot create $dir"
    run chown "$OWNER:staff" "$dir" || die "cannot chown $dir"
    run chmod 2775 "$dir" || die "cannot chmod $dir"
  done

  say "== shared agent-tooling $SHARED_TOOLING/bin"
  local tool missing=0
  for tool in $SHARED_TOOLS; do
    if [ "$DRY" = 1 ]; then
      if [ -x "$SHARED_TOOLING/bin/$tool" ]; then
        say "   $tool present (the real run checks it as $RUNNER_USER)"
      else
        say "   MISSING $SHARED_TOOLING/bin/$tool: the real run stops here"
        missing=1
      fi
    elif ! as_runner test -x "$SHARED_TOOLING/bin/$tool"; then
      say "   $RUNNER_USER cannot run $SHARED_TOOLING/bin/$tool"
      missing=1
    fi
  done
  if [ "$missing" = 1 ] && [ "$DRY" = 0 ]; then
    die "install agent-tooling's shared copy first (~/PersonalProjects/agent-tooling/link.sh), then rerun"
  fi
  [ "$missing" = 0 ] && say "   $SHARED_TOOLS runnable"
}

# Copy the runner's program: no registration, credentials, environment, work,
# logs or leftovers of its updates. After an update, bin and externals are links
# with absolute targets inside the owner's home, dead for another user, so their
# contents go into real folders (the slash after the source follows the link).
# Links inside them are relative and stay links. config.sh comes last:
# setup_runner takes it as the sign of a finished copy.
copy_program() { # from to
  local part
  for part in bin externals; do
    run mkdir -p "$2/$part" || return 1
    run rsync -a "$1/$part/" "$2/$part/" || return 1
  done
  run rsync -a \
    --exclude '/bin' --exclude '/bin.*' --exclude '/externals' --exclude '/externals.*' \
    --exclude '/update.*' --exclude '/_update' --exclude '.DS_Store' \
    --exclude '/.runner*' --exclude '/.credentials*' --exclude '/.service' \
    --exclude '/.env' --exclude '/.path' --exclude '/_work' --exclude '/_diag' \
    --exclude '/config.sh' \
    "$1/" "$2/" || return 1
  run rsync -a "$1/config.sh" "$2/config.sh"
}

setup_runner() {
  say "== runner folder $RUNNER_DIR"
  if [ -x "$RUNNER_DIR/config.sh" ]; then
    say "   program in place (the runner updates itself; not copied again)"
  else
    [ -x "$OLD_RUNNER/config.sh" ] || die "no runner program in $OLD_RUNNER"
    copy_program "$OLD_RUNNER" "$RUNNER_DIR" || die "copying the runner's program failed; a rerun continues it"
  fi
  run chown -R "$RUNNER_USER:staff" "$RUNNER_DIR" || die "cannot chown $RUNNER_DIR"

  say "== registration on GitHub"
  if [ -f "$RUNNER_DIR/.runner" ]; then
    say "   registered already"
  elif [ "$DRY" = 1 ]; then
    say "would run: launchctl asuser $OWNER_UID sudo -u $OWNER -H gh api -X POST repos/$GH_REPO/actions/runners/registration-token -q .token"
    say "would run: (cd $RUNNER_DIR && sudo -u $RUNNER_USER -H ./config.sh --unattended --url https://github.com/$GH_REPO --token <token> --name $RUNNER_USER --labels $RUNNER_LABEL --work _work --replace)"
  else
    local token
    token=$(as_owner gh api -X POST "repos/$GH_REPO/actions/runners/registration-token" -q .token) \
      || die "gh could not get a registration token as $OWNER; check gh as the owner: gh auth status"
    [ -n "$token" ] || die "gh returned an empty registration token"
    (cd "$RUNNER_DIR" && as_runner ./config.sh --unattended --url "https://github.com/$GH_REPO" \
      --token "$token" --name "$RUNNER_USER" --labels "$RUNNER_LABEL" --work _work --replace)
    local status=$?
    unset token
    [ "$status" = 0 ] || die "config.sh failed ($status)"
  fi

  # Written after config.sh, which rewrites .path from the caller's PATH.
  write_file "$RUNNER_DIR/.path" "$RUNNER_USER:staff" 644 "$RUNNER_PATH" || die "cannot write .path"
  write_file "$RUNNER_DIR/.env" "$RUNNER_USER:staff" 644 "LANG=C.UTF-8
AGENT_TOOLING=$SHARED_TOOLING" || die "cannot write .env"
}

stop_old_runner() {
  say "== owner's runner $OLD_LABEL"
  if is_loaded "gui/$OWNER_UID/$OLD_LABEL"; then
    # Asked again: the steps before this one take a minute, and a job may have
    # started meanwhile.
    refuse_if_busy
    OLD_STOPPED=1
    unload "gui/$OWNER_UID/$OLD_LABEL" || die "$OLD_LABEL does not stop"
  else
    say "   not loaded"
    OLD_STOPPED=1
  fi
  if [ -f "$OLD_PLIST" ]; then
    run mv "$OLD_PLIST" "$OLD_PLIST.disabled-$STAMP" || die "cannot rename $OLD_PLIST"
  else
    say "   no $OLD_PLIST (disabled already)"
  fi
  if [ "$DRY" = 0 ] && old_process Runner.Listener; then
    die "a Runner.Listener of $OLD_RUNNER still runs; stop it, then rerun"
  fi
  say "   kept: $OLD_RUNNER and its registration on GitHub"
}

daemon_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$RUNNER_DIR/runsvc.sh</string>
  </array>
  <key>UserName</key>
  <string>$RUNNER_USER</string>
  <key>GroupName</key>
  <string>staff</string>
  <key>WorkingDirectory</key>
  <string>$RUNNER_DIR</string>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$LOG_DIR/stdout.log</string>
  <key>StandardErrorPath</key>
  <string>$LOG_DIR/stderr.log</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>ACTIONS_RUNNER_SVC</key>
    <string>1</string>
    <key>HOME</key>
    <string>$RUNNER_HOME</string>
    <key>USER</key>
    <string>$RUNNER_USER</string>
  </dict>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>SessionCreate</key>
  <true/>
</dict>
</plist>
EOF
}

setup_daemon() {
  say "== daemon $DAEMON_PLIST"
  local dir
  for dir in "$RUNNER_HOME/Library" "$RUNNER_HOME/Library/Logs" "$LOG_DIR"; do
    [ -d "$dir" ] || run mkdir "$dir" || die "cannot create $dir"
    run chown "$RUNNER_USER:staff" "$dir" || die "cannot chown $dir"
  done

  local content changed=0 loaded=0
  content=$(daemon_plist)
  if [ ! -f "$DAEMON_PLIST" ] || [ "$(cat "$DAEMON_PLIST")" != "$content" ]; then
    changed=1
  fi
  is_loaded "system/$LABEL" && loaded=1
  if [ "$changed" = 1 ]; then
    if [ "$loaded" = 1 ]; then
      unload "system/$LABEL" || die "$LABEL does not stop"
      loaded=0
    fi
    write_file "$DAEMON_PLIST" root:wheel 644 "$content" || die "cannot write $DAEMON_PLIST"
  else
    say "   plist unchanged"
  fi
  if [ "$loaded" = 1 ]; then
    say "   loaded"
  else
    run launchctl bootstrap system "$DAEMON_PLIST" || die "launchctl bootstrap failed"
  fi
}

check() { # description, then the command; PASS when it exits 0
  local what="$1"
  shift
  if [ "$DRY" = 1 ]; then
    say "would check: $what"
    return 0
  fi
  if "$@" >/dev/null 2>&1; then
    say "PASS $what"
  else
    say "FAIL $what"
    FAILED=1
  fi
}

fails() { ! "$@"; }

no_links_into_owner_home() {
  local links
  links=$(find "$RUNNER_DIR" -path "$RUNNER_DIR/_work" -prune -o -type l -lname "$OWNER_HOME/*" -print) || return 1
  [ -z "$links" ]
}

runner_online() {
  local status="" i
  for i in $(seq 1 18); do
    status=$(as_owner gh api "repos/$GH_REPO/actions/runners" \
      -q ".runners[] | select(.name == \"$RUNNER_USER\") | .status" 2>/dev/null)
    [ "$status" = online ] && break
    [ "$i" -lt 18 ] && sleep 5
  done
  say "runner $RUNNER_USER: ${status:-not listed}"
  [ "$status" = online ]
}

checks() {
  say "== checks"
  # First, or the "cannot" checks below would pass because sudo itself failed.
  check "$RUNNER_USER can list its own home $RUNNER_HOME" as_runner ls "$RUNNER_HOME"
  check "$RUNNER_USER cannot list $OWNER_HOME" fails as_runner ls "$OWNER_HOME"
  if [ -d "$HELDU_HOME" ]; then
    check "$RUNNER_USER cannot list $HELDU_HOME" fails as_runner ls "$HELDU_HOME"
  fi
  check "$RUNNER_USER is not an admin" not_admin
  local service tool
  for service in WhisperKey.openai WhisperKey.groq; do
    check "$RUNNER_USER finds no $service in a keychain" \
      fails as_runner security find-generic-password -s "$service"
  done
  for tool in $SHARED_TOOLS; do
    check "$RUNNER_USER can run $SHARED_TOOLING/bin/$tool" \
      as_runner test -x "$SHARED_TOOLING/bin/$tool"
  done
  check "$RUNNER_USER can write to $SHARED_STATE" as_runner test -w "$SHARED_STATE"
  check "$RUNNER_USER can run xcodebuild -version" as_runner xcodebuild -version
  check "no link in $RUNNER_DIR points into $OWNER_HOME" no_links_into_owner_home
  check "the owner's runner is stopped" fails is_loaded "gui/$OWNER_UID/$OLD_LABEL"
  if [ "$DRY" = 1 ]; then
    say "would check: runner $RUNNER_USER online on GitHub (polled up to 90 s, gh as $OWNER via launchctl asuser $OWNER_UID)"
  elif runner_online; then
    say "PASS runner online"
  else
    say "FAIL runner not online after 90 s (logs: $LOG_DIR; if gh failed, check it as the owner: gh auth status)"
    FAILED=1
  fi
}

install_all() {
  refuse_if_busy
  create_user
  close_homes
  setup_xcode
  setup_shared
  setup_runner
  stop_old_runner
  setup_daemon
  checks
  if [ "$FAILED" = 1 ]; then
    say "install: RED (see FAIL above). To go back to the old runner: sudo $SELF rollback"
    exit 1
  fi
  if [ "$DRY" = 1 ]; then
    say "dry run done"
  else
    say "install: green"
  fi
}

main() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --dry-run|-n) DRY=1 ;;
      install|rollback) CMD="$arg" ;;
      -h|--help) sed -n '2,/^$/p' "$SELF"; exit 0 ;;
      *) echo "unknown argument: $arg (see --help)" >&2; exit 2 ;;
    esac
  done
  find_owner
  # The caller's folder is the repository inside the owner's home, which is
  # closed: a command run as whisperkey-ci must not start there.
  cd / || die "cannot cd /"
  case "$CMD" in
    rollback) rollback ;;
    install) install_all ;;
  esac
}

# Sourced by test-install.sh, the script only defines its functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
