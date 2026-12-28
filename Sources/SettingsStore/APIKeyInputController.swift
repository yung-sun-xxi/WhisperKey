import Foundation
import Combine
import TranscriptionProvider

/// Verification of a key against its provider's own endpoint. The one implementation the
/// app and the tests share.
extension TranscriptionProviderID {
    public func validateAPIKey(_ key: String) async -> APIKeyValidationResult {
        switch self {
        case .openai:
            return await OpenAIProvider.validateAPIKey(key)
        case .groq:
            return await GroqProvider.validateAPIKey(key)
        case .parakeetLocal:
            // Keyless: there is nothing to validate, so the answer is immediate and the
            // network is never touched. See docs/parakeet-provider.md.
            return .unavailable(message: "Parakeet (on-device) needs no API key.")
        }
    }
}

/// What the API key field is showing. The view renders this; it does not decide it.
public enum APIKeyInputState: Equatable, Sendable {
    case idle
    case checking
    case accepted(String)
    case rejected(String)
    case unavailable(String)

    public var isChecking: Bool { self == .checking }

    public var isAccepted: Bool {
        if case .accepted = self { return true }
        return false
    }

    public var message: String? {
        switch self {
        case .idle:
            return nil
        case .checking:
            return "Checking"
        case .accepted(let message):
            return message
        case .rejected:
            return "Invalid key"
        case .unavailable:
            return "Not verified"
        }
    }
}

/// The alert shown after a validation the user asked for explicitly.
public struct APIKeyValidationNotice: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let message: String

    public init(result: APIKeyValidationResult) {
        id = UUID()
        switch result {
        case .accepted:
            title = "API key accepted"
            message = "The API key was validated and saved"
        case .rejected(let rejectedMessage):
            title = "Invalid API key"
            message = rejectedMessage
        case .unavailable(let unavailableMessage):
            title = "Could not verify API key"
            message = unavailableMessage
        }
    }
}

/// The API key field's state machine, lifted out of the view so it can be driven by a
/// test with a real key and a real provider call.
///
/// The draft is what the user typed; the stored key is `SettingsStore`'s. The draft
/// becomes the stored key when the provider accepts it: the check starts by itself
/// after a pause in typing, or immediately when asked for by Return or the shield
/// button, and an answer that is still wanted when it lands saves the key. See
/// docs/api-key-input.md.
@MainActor
public final class APIKeyInputController: ObservableObject {

    /// How long after the last keystroke the check starts by itself.
    private static let typingPauseNanoseconds: UInt64 = 700_000_000

    @Published public var draft: String = ""
    @Published public private(set) var state: APIKeyInputState = .idle
    @Published public var notice: APIKeyValidationNotice?
    /// Bumped on every save the provider accepted, so a view can react to each one even
    /// when the resulting state is identical to the previous one.
    @Published public private(set) var acceptedSaveCount = 0

    private let settings: SettingsStore
    private let validate: (String, TranscriptionProviderID) async -> APIKeyValidationResult
    private let sleep: (UInt64) async throws -> Void

    private var validationTask: Task<Void, Never>?
    private var hasPreparedInput = false

    public init(
        settings: SettingsStore,
        validate: @escaping (String, TranscriptionProviderID) async -> APIKeyValidationResult = { key, provider in
            await provider.validateAPIKey(key)
        },
        sleep: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.settings = settings
        self.validate = validate
        self.sleep = sleep
    }

    /// The provider whose key this field edits.
    public var providerID: TranscriptionProviderID { settings.provider }

    /// The key already in the Keychain for the selected provider.
    public var storedKey: String { settings.apiKey(for: settings.provider) }

    /// Whether there is something to validate and no validation already running.
    public var canValidate: Bool {
        !trimmedDraft.isEmpty && state != .checking
    }

    public var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Events from the view

    /// The pane's first appearance in a window: seed the field from what is stored.
    public func prepareIfNeeded() {
        guard !hasPreparedInput else { return }
        hasPreparedInput = true
        resetInput(resetState: true)
    }

    /// The draft changed. What was being checked is stale; what is typed now is checked
    /// by itself once the user pauses. That pause is this field's commit gesture.
    public func draftDidChange() {
        validationTask?.cancel()
        validationTask = nil
        state = .idle
        scheduleValidation(presentNotice: false, debounceNanoseconds: Self.typingPauseNanoseconds)
    }

    /// A different provider is selected: its key is a different key.
    public func providerDidChange() {
        resetInput(resetState: true)
    }

    /// The stored key changed underneath the field.
    public func storedKeyDidChange() {
        guard state != .checking else { return }
        resetInput(resetState: false)
    }

    /// Return in the field, or the shield button: check the draft now — no pause — and
    /// save it if the provider accepts it.
    public func validateAndSave(presentNotice: Bool) {
        scheduleValidation(presentNotice: presentNotice, debounceNanoseconds: 0)
    }

    /// The trash button, after the user confirmed: forget the key.
    public func deleteKey() {
        let provider = settings.provider
        validationTask?.cancel()
        validationTask = nil
        settings.deleteAPIKey(for: provider)
        draft = ""
        state = storedKey.isEmpty ? .idle : .accepted("API key saved")
    }

    // MARK: - Internals

    /// The one scheduler: cancel whatever was running, then check the trimmed draft
    /// against its provider after `debounceNanoseconds`, and save it if the answer is
    /// accepted and still wanted.
    ///
    /// The task captures `self` strongly, not weakly: a check that is already running
    /// when the settings window closes runs to its answer and saves it. The window owns
    /// the field only while it is open; the answer belongs to the check.
    private func scheduleValidation(presentNotice: Bool, debounceNanoseconds: UInt64) {
        validationTask?.cancel()

        let provider = settings.provider
        let key = trimmedDraft
        guard !key.isEmpty else {
            state = .idle
            return
        }

        validationTask = Task { [self] in
            if debounceNanoseconds > 0 {
                try? await sleep(debounceNanoseconds)
            }
            guard !Task.isCancelled,
                  provider == self.providerID,
                  key == self.trimmedDraft
            else { return }

            self.state = .checking
            let result = await validate(key, provider)

            guard !Task.isCancelled,
                  provider == self.providerID,
                  key == self.trimmedDraft
            else { return }

            self.apply(result, key: key, provider: provider, presentNotice: presentNotice)
        }
    }

    private func apply(
        _ result: APIKeyValidationResult,
        key: String,
        provider: TranscriptionProviderID,
        presentNotice: Bool
    ) {
        switch result {
        case .accepted:
            settings.setAPIKey(key, for: provider)
            state = .accepted("API key saved")
            acceptedSaveCount += 1
        case .rejected(let message):
            state = .rejected(message)
        case .unavailable(let message):
            state = .unavailable(message)
        }

        guard presentNotice else { return }
        notice = APIKeyValidationNotice(result: result)
    }

    private func resetInput(resetState: Bool) {
        validationTask?.cancel()
        validationTask = nil
        draft = ""
        if resetState {
            state = storedKey.isEmpty ? .idle : .accepted("API key saved")
        }
    }
}