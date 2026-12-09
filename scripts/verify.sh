#!/usr/bin/env bash
#
# Build and test WhisperKey (macOS), and print what ran.
#
# Usage:
#   scripts/verify.sh        log privacy check + package build + package tests + app build + bundle check
#   scripts/verify.sh -b     log privacy check + builds and bundle check only, no tests
#   scripts/verify.sh -t     log privacy check + package tests only
#   scripts/verify.sh -c     clean the app's derived data first
#
# Every mode first runs scripts/log-privacy-check.py, which fails on a log line
# that puts an error's text or the user's text at `privacy: .public` (#246).
#
# Every mode takes a machine-wide build slot before it compiles anything
# (agent-tooling's bin/build-slot.sh) and releases it on exit. Exit 2: no free
# slot, nothing was compiled; wait for one in the background with
# `build-slot.sh acquire --wait 30`, then re-run. Exit 3: still no slot at the
# CI deadline (CI waits 20 minutes).
#
# This is the only place these commands live. README, CLAUDE.md and CI all call
# this script rather than repeating them — see ~/PersonalProjects/AGENTS.md,
# "One recipe, one home".
#
# Exit code is 0 only when every step succeeded.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO" || exit 1

DERIVED="build/verify"
# The Swift package lives in its own folder so Xcode does not list the whole
# repository inside it. Its build cache stays at the repository's .build, the
# folder CI keeps between runs.
PACKAGE=(--package-path Packages/WhisperKeyKit --scratch-path "$REPO/.build")
APP="$DERIVED/Build/Products/Debug/WhisperKey Dev.app"
DO_CLEAN=0
DO_BUILD=1
DO_TEST=1

while getopts "cbth" opt; do
  case "$opt" in
    c) DO_CLEAN=1 ;;
    b) DO_TEST=0 ;;
    t) DO_BUILD=0 ;;
    h) sed -n '2,24p' "$0"; exit 0 ;;
    *) exit 2 ;;
  esac
done

mkdir -p "$DERIVED"
PKG_LOG="$DERIVED/package.log"
APP_LOG="$DERIVED/app.log"

echo "----------------------------------------------------------------"

# --- log privacy -------------------------------------------------------------
# Reads the sources, compiles nothing, so it runs before the build slot is
# taken and in every mode.
if ! python3 -B scripts/log-privacy-check.py "$REPO"; then
  echo "LOG PRIVACY FAILED: a log line above puts an error's text or the user's text at privacy: .public (use LogSafe.name(of:))"
  exit 1
fi

# --- build slot --------------------------------------------------------------
# At most two heavy builds run on this Mac at once (agent-tooling's
# build-slot.sh, claude/rules/swift-xcode.md item 12). Every mode compiles, so
# the slot is taken before the first swift build or swift test and held through
# the app build. One EXIT trap releases it on every exit path, a failed build
# included. Locally never wait: on a busy Mac exit at once, so the caller waits
# in the background where the owner can see it. CI has nobody to wait for it
# and waits here. Required, not optional, like bundle-check.sh below.
BUILD_SLOT="$HOME/PersonalProjects/agent-tooling/bin/build-slot.sh"
BUILD_SLOT_HELD=0
release_build_slot() {
  if [ "$BUILD_SLOT_HELD" = 1 ]; then
    echo "build slot  $("$BUILD_SLOT" release 2>&1)"
  fi
}
trap release_build_slot EXIT

if [ ! -x "$BUILD_SLOT" ]; then
  echo "BUILD SLOT SCRIPT MISSING — $BUILD_SLOT is required"
  exit 1
fi
if [ -n "${CI:-}" ]; then
  BUILD_WAIT=(--wait 20)
else
  BUILD_WAIT=()
fi
# Set before acquire, so a run killed while CI waits still releases whatever
# acquire took; release of a record never taken prints "nothing to release".
BUILD_SLOT_HELD=1
"$BUILD_SLOT" acquire ${BUILD_WAIT[@]+"${BUILD_WAIT[@]}"} "verify WhisperKey"
BUILD_SLOT_STATUS=$?
case "$BUILD_SLOT_STATUS" in
  0) ;;
  2|3)
    BUILD_SLOT_HELD=0
    echo "NO FREE BUILD SLOT (build-slot.sh exit $BUILD_SLOT_STATUS) — nothing was compiled. Wait for one in the background:"
    echo "  ~/PersonalProjects/agent-tooling/bin/build-slot.sh acquire --wait 30"
    echo "then re-run this script."
    exit "$BUILD_SLOT_STATUS" ;;
  *)
    BUILD_SLOT_HELD=0
    echo "NO BUILD SLOT (build-slot.sh exit $BUILD_SLOT_STATUS) — see \`$BUILD_SLOT status\`"
    exit 1 ;;
esac

# --- swift package -----------------------------------------------------------
if [ "$DO_BUILD" = 1 ]; then
  START=$SECONDS
  swift build "${PACKAGE[@]}" >"$PKG_LOG" 2>&1
  if [ $? != 0 ]; then
    echo "PACKAGE BUILD FAILED"
    grep -E "error:" "$PKG_LOG" | sort -u | head -40
    exit 1
  fi
  echo "swift build ok, $((SECONDS - START))s"
fi

if [ "$DO_TEST" = 1 ]; then
  START=$SECONDS
  swift test "${PACKAGE[@]}" >"$PKG_LOG" 2>&1
  STATUS=$?
  # Each test bundle prints its own "Executed N tests" total under its
  # "Test Suite 'X.xctest'" line; the last one alone is a single bundle's
  # count, so the totals are summed across bundles.
  EXECUTED="$(awk '
    /Test Suite .*\.xctest. (passed|failed)/ { bundle = 1; next }
    bundle && /Executed [0-9]+ tests?, with [0-9]+ failures?/ {
      match($0, /Executed [0-9]+/); tests += substr($0, RSTART + 9, RLENGTH - 9)
      match($0, /with [0-9]+/); failures += substr($0, RSTART + 5, RLENGTH - 5)
      bundles++
    }
    { bundle = 0 }
    END { if (bundles) printf "%d tests, %d failures, %d bundles", tests, failures, bundles }
  ' "$PKG_LOG")"
  echo "swift test  $((SECONDS - START))s — ${EXECUTED:-no test summary found}"
  if [ "$STATUS" != 0 ]; then
    echo "FAILURES:"
    grep -E "error:|failed" "$PKG_LOG" | sort -u | head -40
    echo "(full log: $PKG_LOG)"
    exit 1
  fi
fi

# --- xcode app ---------------------------------------------------------------
if [ "$DO_BUILD" = 1 ]; then
  [ "$DO_CLEAN" = 1 ] && rm -rf "$DERIVED/Build" "$DERIVED/ModuleCache.noindex"
  START=$SECONDS
  # The scheme carries an "Install to /Applications" build phase that exits
  # early when CI=true, which GitHub Actions sets for itself. Locally the phase
  # runs and fails, because CODE_SIGNING_ALLOWED=NO leaves the app unsigned.
  # Setting this reproduces exactly what CI builds — it does not skip a check
  # that CI performs, because CI skips it too.
  export WHISPERKEY_SKIP_APPLICATIONS_INSTALL=1
  xcodebuild \
    -project WhisperKey.xcodeproj \
    -scheme WhisperKey \
    -configuration Debug \
    -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO \
    build >"$APP_LOG" 2>&1
  if [ $? != 0 ]; then
    echo "APP BUILD FAILED after $((SECONDS - START))s"
    grep -E "error:" "$APP_LOG" | sort -u | head -40
    exit 1
  fi
  WARNINGS=$(grep -E "warning:" "$APP_LOG" | sed 's/^ *//' | sort -u | wc -l | tr -d ' ')
  echo "app build   ok, $((SECONDS - START))s, ${WARNINGS} warnings"
  if [ "$DO_CLEAN" != 1 ]; then
    echo "            INCREMENTAL — only recompiled files re-emit warnings."
  fi

  # The bundle carries only what the app reads at runtime: no docs, notes or
  # web pages copied in by a folder the project takes whole.
  "$HOME/PersonalProjects/agent-tooling/bin/bundle-check.sh" "$APP"
  if [ $? != 0 ]; then
    echo "BUNDLE CHECK FAILED: $APP holds files the app never reads"
    exit 1
  fi
fi
echo "----------------------------------------------------------------"
