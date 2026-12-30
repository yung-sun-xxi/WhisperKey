# Releasing WhisperKey

This document describes the normal Developer ID-signed release path, which
notarizes when Apple accepts and otherwise ships signed but not notarized, and
the temporary ad-hoc fallback for when the Developer ID certificate itself is
unavailable. WhisperKey does not include an in-app auto-update mechanism; a new
release reaches the owner's Mac through `scripts/install-release.sh`.

## Signing Inputs

The Xcode project keeps the app bundle identifier because it is part of the app
identity:

```text
yung-sun-xxi.WhisperKey
```

Machine-specific Apple signing values are configured outside git through
environment variables or an ignored local file named `release.local.env`.

Create `release.local.env` in the repository root:

```sh
WHISPERKEY_TEAM_ID=<APPLE_DEVELOPER_TEAM_ID>
WHISPERKEY_NOTARY_PROFILE=WhisperKey-Notary

# Optional. If omitted, scripts/release.sh uses the Developer ID Application
# identity in the login keychain that expires last. A SHA-1 works even when two
# certificates share a name; a name does not.
# WHISPERKEY_SIGN_IDENTITY="<SHA-1 of the certificate>"
```

`release.local.env` is ignored by git. The Team ID, bundle ID, and certificate
common name are not API secrets, but keeping them configurable makes the public
release flow reusable by forks and less owner-specific.

## One-time Setup

1. Confirm Apple Developer Program membership is active for the Team ID in
   `WHISPERKEY_TEAM_ID`.

2. Install the Developer ID Application certificate: steps 1-3 of
   [Renewing the Developer ID certificate](#renewing-the-developer-id-certificate).

   Verify it is available:

   ```sh
   security find-identity -v -p codesigning | grep "Developer ID Application"
   ```

3. Create an app-specific password at <https://appleid.apple.com> under
   Sign-In and Security -> App-Specific Passwords.

4. Store the notarytool profile. The profile name must match
   `WHISPERKEY_NOTARY_PROFILE`.

   ```sh
   xcrun notarytool store-credentials "$WHISPERKEY_NOTARY_PROFILE" \
       --apple-id "<your-apple-id>" \
       --team-id "$WHISPERKEY_TEAM_ID" \
       --password "<app-specific-password>"
   ```

   Verify:

   ```sh
   xcrun notarytool history --keychain-profile "$WHISPERKEY_NOTARY_PROFILE"
   ```

## Renewing the Developer ID certificate

Certificates issued from Apple's G2 intermediate are valid for about a year, so
this repeats every year. The current one expires on January 29, 2028. Releases
already shipped keep working after that, because they are notarized and
timestamped; only new ones cannot be signed.

The owner does all of this except the last step: it needs the Account Holder
role and handles the private key.

1. In Keychain Access, select any item that is not a key, then choose Keychain
   Access -> Certificate Assistant -> Request a Certificate From a Certificate
   Authority. With a key selected, the request reuses that key. Enter an email
   address and a common name such as `WhisperKey Developer ID 2028`, choose
   "Saved to disk" and leave the CA email empty.
2. On <https://developer.apple.com/account/resources/certificates/add>, choose
   Developer ID Application, upload the request and download the certificate.
   The page should say that certificates are issued from the G2 intermediary; if
   it offers a choice of intermediary instead, choose G2 Sub-CA.
3. Open the downloaded `.cer` to add it to the login keychain.
4. In Keychain Access -> login -> My Certificates, export the new certificate as
   a `.p12`, protected with any password. The old one has the same name: tell
   them apart by the expiration date.
5. In a terminal, set both repository secrets. The script asks for the password
   from step 4.

   ```sh
   scripts/set-signing-secret.sh ~/Desktop/devid.p12
   ```

   It refuses a file that holds anything but one Developer ID Application
   certificate from G2, and adds the G2 intermediate to what it stores.
6. Delete the exported `.p12`: it holds the private key.
7. Prove it with a trial release (see
   [Cutting an automated release](#cutting-an-automated-release)): it must end
   `notarized`, and the `Create signing keychain` step must list the new
   certificate's SHA-1.

The runner also needs the G2 intermediate in the Mac's System keychain, once per
Mac, until it expires in September 2031:

```sh
curl -fsSo /tmp/DeveloperIDG2CA.cer https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer
sudo security add-certificates -k /Library/Keychains/System.keychain /tmp/DeveloperIDG2CA.cer
```

macOS ships the original intermediate but not G2, and on the runner, which has no
desktop session, `codesign` does not use the copy in the job's keychain. Without
this it fails with `unable to build chain to self-signed root for signer` and
`errSecInternalComponent` (seen December 30, 2026, #270).

Leave the old certificate in the keychain until it expires, and do not revoke
it. `scripts/release.sh` signs with the one that expires last.

## Cutting a Release

From a clean checkout on `master`:

```sh
./scripts/release.sh 1.0.0
```

The script:

- Archives the app in Release configuration.
- Signs with Developer ID Application and hardened runtime.
- Exports with Developer ID distribution settings.
- Verifies the app signature.
- Submits the app to Apple notarization and staples the result.
- Builds and signs a DMG.
- Submits the DMG to Apple notarization and staples the result.
- Runs final Gatekeeper checks with `spctl` (notarized builds only).
- Writes `build/notarization.txt`: `notarized`, `not-notarized` or `ad-hoc`.
- Installs the app into `/Applications/WhisperKey.app`.
- Prints the app's designated requirement.

## Signed but not notarized

Notarization is attempted, never required. If the notarytool profile is missing
or Apple rejects it (for example `HTTP status code: 403. A required agreement
is missing or has expired`), or a submit or staple fails,
`release.sh` prints a warning and carries on:

- the app and the DMG stay signed with Developer ID and the hardened runtime;
- `spctl --assess` is skipped, because it rejects an unnotarized Developer ID
  build by design;
- the DMG gets an `INSTALL.txt` describing the one-time **Open Anyway**;
- `build/notarization.txt` says `not-notarized`, and the release title ends in
  `(not notarized)`.

When Apple accepts the profile again, the same command produces a notarized
release with no change.

The designated requirement does not depend on notarization. It names the bundle
identifier and the Developer ID certificate, not the build's cdhash:

```text
identifier "yung-sun-xxi.WhisperKey" and anchor apple generic and ... certificate leaf[subject.OU] = UGLRY9ACZ6
```

So macOS sees every Developer ID release as the same app: Microphone,
Accessibility and Keychain access granted to one version survive installing the
next, notarized or not.

## Installing a Release on the Owner's Mac

```sh
scripts/install-release.sh 1.3.1
```

The script downloads the release DMG with `gh`, refuses an app that is not
signed with Developer ID, quits the running `/Applications/WhisperKey.app`,
replaces it, relaunches it, removes `com.apple.quarantine` from the installed
bundle if present, and prints the designated requirement. It also quits a
running WhisperKey Dev, wherever its bundle lives, and does not relaunch it, so
only the release app holds the global hotkey afterwards. `gh` downloads without
the quarantine attribute, so a signed, unnotarized app launches without a
Gatekeeper prompt.

This is the last step of every release: the agent runs it after the release
workflow publishes the DMG. The owner downloads nothing.

## Temporary ad-hoc releases

Use this only when the Developer ID certificate itself is unavailable or
revoked. Notarization being unavailable is not a reason: Developer ID mode
already ships signed but not notarized then, and keeps the designated
requirement stable. An ad-hoc signature's designated requirement is its cdhash,
new in every build, so each ad-hoc version costs the Microphone and
Accessibility grants, and `scripts/install-release.sh` refuses it.

The script builds without the unavailable Developer ID certificate, then applies
an ad-hoc signature so the app bundle is internally consistent. It does not
submit anything to Apple notarization.

```sh
WHISPERKEY_RELEASE_MODE=ad-hoc WHISPERKEY_SKIP_INSTALL=1 \
  ./scripts/release.sh 1.1.7
```

The generated DMG includes an `INSTALL.txt`. On the first launch, each user
must open System Settings → Privacy & Security and choose **Open Anyway** for
WhisperKey. After that one-time approval, the app opens normally. Do not remove
the existing signature from a Developer ID build: a revoked signature can make
Gatekeeper treat the app as compromised and move it to the Trash.

Outputs:

- `build/export/WhisperKey.app` - signed app; notarized and stapled when
  notarization succeeded.
- `build/WhisperKey-<VERSION>.dmg` - signed DMG; notarized and stapled when
  notarization succeeded.
- `build/notarization.txt` - `notarized`, `not-notarized` or `ad-hoc`.
- `/Applications/WhisperKey.app` - installed app.

Publish by hand only when the workflow below is unavailable. The script's last
line prints the `gh release create` command with the title that matches
`build/notarization.txt`.

## Automated Releases (GitHub Actions)

`.github/workflows/release.yml` runs the same `scripts/release.sh` on the
self-hosted macOS runner when a `v*` tag is pushed (or via manual
`workflow_dispatch` with a version input), then publishes/updates the GitHub
Release with the DMG.

The runner is a LaunchDaemon under its own standard user, `whisperkey-ci`, with
no desktop session and no access to the owner's home or login keychain; the job
checks that first and stops if it is not so. The release job builds a keychain of
its own under `$RUNNER_TEMP`, with a password generated inside the job, imports
the Developer ID identity and the notarytool profile into it from repository
secrets, signs and notarizes, and deletes it in a post-step that also restores
that user's keychain search list. No signing credential persists on the
runner between runs, and the owner has no second keychain password to know.

The runner's installer is `scripts/ci-runner/install.sh` (`--dry-run` prints
its steps and changes nothing).

If Apple rejects the notarytool credentials while the job stores the profile,
the step emits a warning and the job goes on; `release.sh` then builds the
release signed but not notarized. A missing secret or any failure in creating
the keychain or importing the certificate still fails the job.

### Repository secrets and variables

| Name | Kind | Value |
|------|------|-------|
| `SIGNING_CERTIFICATE_P12_BASE64` | secret | The `Developer ID Application` identity (certificate + private key) and the G2 intermediate as a base64-encoded `.p12`, legacy PKCS#12 encryption |
| `SIGNING_CERTIFICATE_PASSWORD` | secret | Password of that `.p12` |
| `NOTARY_APPLE_ID` | secret | Apple ID used for notarization |
| `NOTARY_APP_SPECIFIC_PASSWORD` | secret | App-specific password for that Apple ID |
| `WHISPERKEY_TEAM_ID` | variable | Team ID |

`scripts/set-signing-secret.sh` sets both certificate secrets; see
[Renewing the Developer ID certificate](#renewing-the-developer-id-certificate).
It writes legacy PKCS#12 encryption, because `security import` rejects the
AES-encrypted PKCS#12 that OpenSSL 3 writes by default ("MAC verification
failed").

The Apple app-specific password lives only in the repository secret and, on the
maintainer machine, in the login keychain as the `WhisperKey-Notary` notarytool
profile. Do not store it in plaintext files, commit it, or paste it into
issue/PR/release notes.

### Cutting an automated release

Push a tag, or dispatch manually:

```sh
git tag v1.2.0 && git push origin v1.2.0
# or
gh workflow run release.yml -f version=1.2.0
```

The job creates its temporary signing keychain, builds, signs and (when Apple
accepts) notarizes via `release.sh` (with `WHISPERKEY_SKIP_INSTALL=1`, so it
does not touch `/Applications`), removes the keychain, and attaches the DMG to
the release. The release title comes from `build/notarization.txt`, so a tag
push and a dispatch name the same outcome the same way:

| `build/notarization.txt` | Release title |
|------|------|
| `notarized` | `WhisperKey v<VERSION>` |
| `not-notarized` | `WhisperKey v<VERSION> (not notarized)` |
| `ad-hoc` | `WhisperKey v<VERSION> (temporary ad-hoc build)` |

To try the whole path without publishing, run a trial release:

```sh
gh workflow run release.yml -f version=1.2.0 -f publish=false
```

It builds, signs and notarizes the same way, then prints
`build/notarization.txt` and publishes nothing. In `developer-id` mode it fails
unless the build is `notarized`. A tag push always publishes.

A tag build uses `developer-id` mode. Dispatching manually accepts either mode
through the `release_mode` input; `ad-hoc` is a fallback for when the Developer
ID certificate is unavailable, not for when notarization is.

Once the release is published, the agent installs it on the owner's Mac:

```sh
scripts/install-release.sh 1.2.0
```

## If Notarization Fails

A failed notarization no longer stops a release: it ships signed but not
notarized (see above). What to do depends on where it failed.

**Apple rejects the credentials** (the profile check or `store-credentials`
fails, for example the 403 about a missing agreement). This is an account
problem, not a build problem. Releases keep shipping `(not notarized)`, and
notarized ones resume by themselves once Apple accepts the profile. Nothing in
the repository needs to change.

**Apple rejects the submission** (`notarytool submit` returns `Invalid`). Pull
the human-readable log:

```sh
xcrun notarytool log <submission-id> \
    --keychain-profile "$WHISPERKEY_NOTARY_PROFILE"
```

Common causes are missing hardened runtime, unsigned nested binaries,
secure-timestamp problems, or deprecated linking. Fix the issue, bump the build
number if needed, and re-run `./scripts/release.sh`.

## Entitlements

`WhisperKey/WhisperKey.entitlements` contains microphone access and Apple
Events automation. The latter is required to pause and resume Apple Music
during recording.

App Sandbox is off because WhisperKey needs Accessibility, CGEventTap, and a
system-wide hotkey. Microphone and Accessibility are runtime TCC permissions,
not entitlements.

Do not add JIT, library-validation disable, or dyld-env entitlements unless
there is a specific reviewed need. They widen the attack surface and
notarization may require a justification.
