# The API key: draft, validation, storage and use

The transcription API key is the only credential WhisperKey holds. This document is the
contract for how it enters, gets verified, where it is stored, and how the transcription
path reads it. The code that implements it lives in `Sources/SettingsStore`:

- `SettingsStore.apiKey(for:)` / `setAPIKey(_:for:)` / `deleteAPIKey(for:)` — the only
  writers of the stored key.
- `TranscriptionProviderID.validateAPIKey(_:)` — the only key verification, and it is the
  real provider call (`GroqProvider.validateAPIKey` / `OpenAIProvider.validateAPIKey`), a
  `GET` to that provider's `/models` endpoint with `Authorization: Bearer <key>`.
- `APIKeyInputController` — the state machine behind the Settings field: draft text,
  validation state, the debounced validation task, and the commit rule.
- `SettingsStore.makeTranscriptionProvider()` — the only reader. The keyed providers
  (OpenAI, Groq) return `nil` unless the selected provider's stored key is non-empty. The
  keyless on-device provider needs no key — see docs/parakeet-provider.md.

`WhisperKey/SettingsView.swift` renders `APIKeyInputController` and nothing else; it holds
no key logic of its own. That split exists so the flow is drivable from tests: see
[Testing the API key flow](#testing-the-api-key-flow).

## Storage

The key is written to the login Keychain as a generic-password item, one item per
provider:

| Provider | `kSecAttrService` | `kSecAttrAccount` |
| --- | --- | --- |
| OpenAI | `WhisperKey.openai` | `apiKey` |
| Groq | `WhisperKey.groq` | `apiKey` |

Nothing reads `.env`, the process environment, or a config file, and the key is never
written to `UserDefaults`, to logs, or to the transcription history. `SettingsStore.init`
reads the Keychain item for the selected provider, so the saved key is present before the
first transcription of a session. The key travels in exactly one request, as the
`Authorization` header of the provider's own HTTPS endpoint.

## Draft versus saved key

The Settings field edits a **draft**. The draft is a pane-local string that holds nothing
but what the user typed. It becomes the **saved key** — the Keychain item and the value
`makeTranscriptionProvider()` reads — when the provider answers `accepted` for exactly
the draft that is typed, for the provider that is selected:

1. The check runs by itself once the user pauses typing (700 ms after the last
   keystroke). Return in the field, or the shield button, runs it immediately instead.
   The check is the provider's own `/models` call with the trimmed draft.
2. The provider answered `accepted`.
3. Nothing invalidated the request while it was in flight: the selected provider changed,
   or the draft changed. Either cancels the task before the save, so an answered-but-stale
   validation never reaches the Keychain.

The settings window closing does not cancel a check that is already running: the check
owns the field for as long as it runs, and an accepted key is saved even though the
window that started it is gone.

`rejected` (the provider said no) and `unavailable` (the provider could not be reached)
both leave the stored key untouched. A validation that cannot reach the provider is not
evidence about the key, and the field says so: "Not verified".

Deleting is explicit: the trash button asks for confirmation, then removes the Keychain
item and clears the draft.

## What is deliberate

No key is ever stored unverified — not on blur, not on pane switch, not on window
close. The only writer of the stored key is an accepted answer from the provider's own
endpoint. Switching provider clears the draft and cancels its check, because the answer
belongs to the field that started it. Clearing the field does not delete a stored key;
only the trash button does.

`SettingsStore.persistAPIKey` discards Keychain errors (`try?`). The field therefore
reports "saved" from the provider's acceptance, and the app cannot distinguish a written
key from a Keychain that refused the write. Keychain writes fail silently for reasons that
are invisible at this layer — a changed code signature, a login keychain the user has not
unlocked, a denied access prompt. `APIKeyFlowTests` covers the write path against an
in-memory store on every run and against the real Keychain when asked
(`WHISPERKEY_KEYCHAIN_INTEGRATION=1`, under a test-only service name so an app key is
never touched).

## Testing the API key flow

`Tests/APIKeyFlowTests` drives the same code the app runs, with a real key read from the
repository's `.env` (`GROQ_API_KEY`), and skips when that file or variable is absent.

```sh
printf 'GROQ_API_KEY=gsk_xxx\n' > .env
scripts/verify.sh -t -- --filter APIKeyFlowTests
```

Covered, in order: the real provider accepts the key from `.env`; a key typed into the
field is checked and saved after the typing pause, then reloaded by a fresh
`SettingsStore` and carried by the provider `makeTranscriptionProvider()` builds; the
check started by Return or the shield button saves too; a rejected key leaves the stored
key untouched; a check whose window closed while it ran still saves its answer. The
network tests hit the provider for real and cost one `/models` request each.

The Keychain round-trip runs only on request, because it needs a real login Keychain:

```sh
WHISPERKEY_KEYCHAIN_INTEGRATION=1 scripts/verify.sh -t -- --filter APIKeyFlowTests
```