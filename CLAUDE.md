# WhisperKey (macOS) — how to check the work

The process lives in the `do-work` skill and the branch/commit/merge rules live in
`~/PersonalProjects/CLAUDE.md`. This file holds only what is specific to this
repository.

## Checking the work

```bash
scripts/verify.sh
```

A log privacy check (`scripts/log-privacy-check.py`: no error text or user text at
`privacy: .public`; log errors by `LogSafe.name(of:)`), the macOS app build in Release
(unsigned, arm64 only, nothing installed: a debug-only type used without `#if DEBUG`
fails here; log in `build/verify/release.log`), package build, package tests (1043),
the app build in Debug and a check that the built Debug app carries no docs
(`bundle-check.sh`). `-t` runs the package tests alone, `-b` skips them, `-c` cleans
the app's derived data first. CI runs this same script.

**CI runs 1022 of the 1043 tests.** Its macOS user has no desktop session, so macOS gives
it no pasteboard, and the 21 tests in `PasteEngineTests` that need a real one are skipped
there (#268). A pull request that touches `Sources/PasteEngine`,
`Sources/ClipboardHistoryStore` or their tests is merged only after a full local
`scripts/verify.sh` on its head commit, with the result quoted in the pull request.

Measured 2026-12-24 on a Mac with other builds waiting in line: `-c -b` (app derived
data cleared, package cache warm) spent 92 s on the Release build and 26 s on the
Debug one; `-b` after a change in ThemeKit, 49 s and 10 s; the tests of `-t` took
93 s at a load average over 100. A full incremental run took about 90 s. Tests that
hang are killed after 10 minutes.

Fast loop: `scripts/verify.sh -t` (the package tests alone, no app build); `scripts/verify.sh` runs once at the end.

## Traps

1. **The `WhisperKey` scheme installs into `/Applications` as a build phase**,
   and that phase fails whenever the app is unsigned. It exits early when `CI`
   is `true` — which GitHub Actions sets for itself — so the same command is
   green on CI and red on a laptop. `scripts/verify.sh` sets
   `WHISPERKEY_SKIP_APPLICATIONS_INSTALL=1` for the same reason. **CI therefore
   never exercises the install path**; only a hand-run scheme does.
2. **Debug builds are signed with the "Apple Development" identity of team
   `UGLRY9ACZ6`**, so macOS keeps their Keychain access and TCC permissions across
   rebuilds. The Keychain remembers an app by its team ID; an app signed without a
   team is remembered by its code hash, which changes on every build, so each new
   build would ask for the API key again. `scripts/install-app.sh` refuses a dev
   app signed by any other team.
3. **The dev app and the release app are different identities to macOS** —
   `yung-sun-xxi.WhisperKey.dev` and `yung-sun-xxi.WhisperKey`. Microphone,
   Accessibility and the rest are granted separately for each, so a permission
   proved on one says nothing about the other.
4. **The default branch is `master`, not `main`.** Read it rather than assuming.
5. **Anything touching the microphone, Accessibility, global hotkeys, auto-paste
   or launch behaviour has to run as the installed app**, not from the build
   directory. That is what the `WhisperKey Dev Installed` scheme is for.
6. **The local package lives in `Packages/WhisperKeyKit/` and is referenced as
   `relativePath = Packages/WhisperKeyKit`, relative to the project.** A reference
   that spells out the checkout's folder name — `../WhisperKey/...` — resolves only
   in a checkout whose directory carries that name. In a git worktree named
   anything else, `xcodebuild` fails with `Could not resolve package dependencies`
   while `swift build` and `swift test` still pass, so the package graph looks
   healthy right up to the app build. Keep every local package path relative to the
   project itself, never to the name of the folder it sits in. Run the package's
   own commands through `scripts/verify.sh`, which passes `--package-path`; a bare
   `swift test` at the repository root finds no package.
7. **The self-hosted runner's logs (`/Users/whisperkey-ci/actions-runner/_diag`,
   readable only with `sudo`) write decimals with a comma**, after this Mac's
   locale: `Back off 7,642 seconds` is 7.6 seconds, not two hours.

## Releases

Developer ID signing, notarization, DMG packaging and publishing are in
[RELEASING.md](RELEASING.md). Do not improvise around it.
