#!/usr/bin/env bash
#
# Build and test WhisperKey (macOS), and print what ran.
#
# Usage:
#   scripts/verify.sh        log privacy check + Release app build + package build + package tests
#                            + Debug app build + bundle check
#   scripts/verify.sh -b     log privacy check + builds and bundle check only, no tests
#   scripts/verify.sh -t     log privacy check + package tests only
#   scripts/verify.sh -c     clean the app's derived data first
#
# Every mode first runs scripts/log-privacy-check.py, which fails on a log line
# that puts an error's text or the user's text at `privacy: .public` (#246).
#
# The app is built twice (#264). The Release build comes first and only proves
# that Release compiles: unsigned, arm64 only, nothing installed, log in
# build/verify/release.log. The Debug build is the one the bundle check reads.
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

# The shared tools (build-slot.sh, run-with-deadline.sh, bundle-check.sh). The CI
# runner's user cannot read the owner's home and sets AGENT_TOOLING to the shared
# copy, /Users/Shared/agent-tooling (#268, scripts/ci-runner/install.sh).
AGENT_TOOLING="${AGENT_TOOLING:-$HOME/PersonalProjects/agent-tooling}"

DERIVED="build/verify"
# The WhisperKey scheme carries an "Install to /Applications" build phase that
# exits early when CI=true, which GitHub Actions sets for itself. Locally it
# would hand the unsigned app to scripts/install-app.sh, which targets
# /Applications. Exported once, above every xcodebuild in this script, so neither
# configuration runs the phase. This reproduces what CI builds: it skips it too.
export WHISPERKEY_SKIP_APPLICATIONS_INSTALL=1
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
    h) sed -n '2,29p' "$0"; exit 0 ;;
    *) exit 2 ;;
  esac
done

mkdir -p "$DERIVED"
PKG_LOG="$DERIVED/package.log"
APP_LOG="$DERIVED/app.log"
RELEASE_LOG="$DERIVED/release.log"

echo "----------------------------------------------------------------"

# --- log privacy -------------------------------------------------------------
# Reads the sources, compiles nothing, so it runs before the build slot is
# taken and in every mode.
if ! python3 -B scripts/log-privacy-check.py "$REPO"; then
  echo "LOG PRIVACY FAILED: a log line above puts an error's text or the user's text at privacy: .public (use LogSafe.name(of:))"
  exit 1
fi

# --- build slot --------------------------------------------------------------
# One heavy build runs on this Mac at a time (agent-tooling's build-slot.sh,
# claude/rules/swift-xcode.md item 12). Every mode compiles, so the slot is taken
# before the first compile and held through the last. One EXIT trap releases it
# on every exit path, a failed build included. Locally never wait: on a busy Mac
# exit at once, so the caller waits in the background where the owner can see
# it. CI has nobody to wait for it and waits here. Required, not optional, like
# bundle-check.sh below.
BUILD_SLOT="$AGENT_TOOLING/bin/build-slot.sh"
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

# --- xcode app, Release compiles ---------------------------------------------
# Everything else here builds Debug, so a debug-only type used without
# `#if DEBUG` passed and broke only the release build (#264). First among the
# builds, so a compile error shows early. The same derived data as the Debug
# build, the folder CI keeps between runs; a log of its own, since CI reads the
# Debug build's. -c cleans here, once, before the first of the two app builds.
if [ "$DO_BUILD" = 1 ]; then
  [ "$DO_CLEAN" = 1 ] && rm -rf "$DERIVED/Build" "$DERIVED/ModuleCache.noindex"
  START=$SECONDS
  xcodebuild \
    -project WhisperKey.xcodeproj \
    -scheme WhisperKey \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$DERIVED" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
    CODE_SIGNING_ALLOWED=NO \
    build >"$RELEASE_LOG" 2>&1
  if [ $? != 0 ]; then
    echo "APP BUILD (Release) FAILED after $((SECONDS - START))s"
    grep -E "error:" "$RELEASE_LOG" | sort -u | head -40
    echo "(full log: $RELEASE_LOG)"
    exit 1
  fi
  WARNINGS=$(grep -E "warning:" "$RELEASE_LOG" | sed 's/^ *//' | sort -u | wc -l | tr -d ' ')
  echo "app build, Release ok, $((SECONDS - START))s, ${WARNINGS} warnings"
fi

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
  # A hung test is killed with its whole process tree (claude/rules/swift-xcode.md
  # item 10): an `xctest` left looping can eat the Mac's memory. The tests take
  # one to two minutes; the limit leaves room for a cold package build and stays
  # inside CI's 20 minutes for the whole script. NSUnbufferedIO: without it the
  # log of a killed run stops mid-line, before the test that hung.
  TEST_DEADLINE=600
  RUN_WITH_DEADLINE="$AGENT_TOOLING/bin/run-with-deadline.sh"
  if [ ! -x "$RUN_WITH_DEADLINE" ]; then
    echo "DEADLINE SCRIPT MISSING — $RUN_WITH_DEADLINE is required"
    exit 1
  fi
  START=$SECONDS
  "$RUN_WITH_DEADLINE" "$TEST_DEADLINE" -- env NSUnbufferedIO=YES swift test "${PACKAGE[@]}" >"$PKG_LOG" 2>&1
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
  # The wrapper's own line: what it killed, and why.
  grep -oE "run-with-deadline: .*" "$PKG_LOG"
  if [ "$STATUS" = 124 ]; then
    echo "TESTS HUNG: stopped after ${TEST_DEADLINE}s. Last test started:"
    grep -E "Test Case .* started" "$PKG_LOG" | tail -1
    echo "(full log: $PKG_LOG)"
    exit 1
  fi
  if [ "$STATUS" != 0 ]; then
    echo "FAILURES:"
    grep -E "error:|failed" "$PKG_LOG" | sort -u | head -40
    echo "(full log: $PKG_LOG)"
    exit 1
  fi
fi

# --- xcode app, Debug --------------------------------------------------------
if [ "$DO_BUILD" = 1 ]; then
  START=$SECONDS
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
  "$AGENT_TOOLING/bin/bundle-check.sh" "$APP"
  if [ $? != 0 ]; then
    echo "BUNDLE CHECK FAILED: $APP holds files the app never reads"
    exit 1
  fi
fi
echo "----------------------------------------------------------------"
