import XCTest
@testable import SettingsStore
import KeychainStore
import TranscriptionProvider

/// Drives the API key flow the app runs, with a real key read from the repository's
/// `.env`. The provider calls are real network calls; see docs/api-key-input.md.
@MainActor
final class GroqAPIKeyFlowTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "WhisperKey.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - The key in .env is real

    func testGroqKeyFromDotEnvIsAcceptedByTheProvidersOwnValidation() async throws {
        let key = try groqKeyFromDotEnv()

        switch await TranscriptionProviderID.groq.validateAPIKey(key) {
        case .accepted:
            break
        case .rejected(let message):
            XCTFail("Groq rejected GROQ_API_KEY from .env: \(message)")
        case .unavailable(let message):
            throw XCTSkip("Could not reach Groq to validate the key: \(message)")
        }
    }

    // MARK: - Validate, save, reload, use

    /// The whole path in one test: a key typed into the field is checked against the
    /// provider after the typing pause — no button, no Return — then written to the
    /// Keychain, read back by a fresh `SettingsStore` the way the next launch reads it,
    /// and carried by the provider `makeTranscriptionProvider()` builds for the
    /// transcription request.
    func testAKeyTypedIntoTheFieldSavesItselfAndIsCarriedByTheTranscriptionProvider() async throws {
        let key = try groqKeyFromDotEnv()
        let keychain = InMemoryKeychain()

        let store = SettingsStore(keychain: keychain, defaults: defaults)
        store.provider = .groq

        let controller = APIKeyInputController(settings: store, sleep: { _ in })
        controller.prepareIfNeeded()
        controller.draft = key
        controller.draftDidChange()

        // What the field does per keystroke, and nothing else.
        let state = try await settledState(of: controller)
        if case .unavailable(let message) = state {
            throw XCTSkip("Could not reach Groq to validate the key: \(message)")
        }

        XCTAssertTrue(controller.state.isAccepted, "expected the key to be accepted, got \(controller.state)")
        XCTAssertEqual(controller.acceptedSaveCount, 1)

        // The Keychain is the only carrier between launches.
        let reloaded = SettingsStore(keychain: keychain, defaults: defaults)
        XCTAssertEqual(reloaded.apiKey(for: .groq), key, "the accepted key was not stored")

        // The provider the transcription path builds carries that same key, to the
        // provider's own endpoint and nowhere else.
        let provider = try XCTUnwrap(reloaded.makeTranscriptionProvider() as? GroqProvider)
        XCTAssertEqual(provider.apiKey, key)
        XCTAssertEqual(provider.endpoint, GroqProvider.defaultEndpoint)
    }

    /// Return in the field and the shield button both check immediately and say so.
    func testReturnOrTheShieldButtonValidatesAndSavesImmediately() async throws {
        let keychain = InMemoryKeychain()
        let store = SettingsStore(keychain: keychain, defaults: defaults)
        store.provider = .groq

        let controller = APIKeyInputController(
            settings: store,
            validate: { key, _ in .accepted },
            sleep: { _ in }
        )
        controller.prepareIfNeeded()
        controller.draft = "gsk_the_returned_key"
        controller.validateAndSave(presentNotice: true)
        _ = try await settledState(of: controller)

        XCTAssertEqual(controller.state, .accepted("API key saved"))
        XCTAssertEqual(controller.notice?.title, "API key accepted")
        XCTAssertEqual(store.apiKey(for: .groq), "gsk_the_returned_key")
    }

    func testNoStoredKeyMeansNoTranscriptionProvider() {
        let store = SettingsStore(keychain: InMemoryKeychain(), defaults: defaults)
        store.provider = .groq

        XCTAssertEqual(store.apiKey(for: .groq), "")
        XCTAssertNil(
            store.makeTranscriptionProvider(),
            "a provider was built without a stored key, so the transcript request would carry no key"
        )
    }

    // MARK: - What still does not save

    /// A key the provider rejects is never stored, however it was entered.
    func testARejectedKeyDoesNotOverwriteAStoredKey() async throws {
        let keychain = InMemoryKeychain()
        let store = SettingsStore(keychain: keychain, defaults: defaults)
        store.provider = .groq
        store.setAPIKey("gsk_the_key_that_is_stored", for: .groq)

        let controller = APIKeyInputController(
            settings: store,
            validate: { _, _ in .rejected(message: "Invalid API key.") },
            sleep: { _ in }
        )
        controller.prepareIfNeeded()
        controller.draft = "gsk_a_bad_key"
        controller.draftDidChange()
        _ = try await settledState(of: controller)

        XCTAssertEqual(store.apiKey(for: .groq), "gsk_the_key_that_is_stored")
    }

    /// The check owns the field for as long as it runs: the settings window can go away
    /// mid-check and the accepted answer still lands in the Keychain.
    func testAValidationRunningWhenItsWindowClosesStillSaves() async throws {
        let keychain = InMemoryKeychain()
        let store = SettingsStore(keychain: keychain, defaults: defaults)
        store.provider = .groq

        // A provider that takes its time, like a slow network.
        var controller: APIKeyInputController? = APIKeyInputController(
            settings: store,
            validate: { _, _ in
                try? await Task.sleep(nanoseconds: 300_000_000)
                return .accepted
            },
            sleep: { _ in }
        )
        controller?.prepareIfNeeded()
        controller?.draft = "gsk_key_typed_as_the_window_closes"
        controller?.draftDidChange()

        // The settings window goes away while the check is in flight.
        controller = nil
        try await Task.sleep(nanoseconds: 900_000_000)

        XCTAssertEqual(
            store.apiKey(for: .groq),
            "gsk_key_typed_as_the_window_closes",
            "a check already running when the window closed did not save its answer"
        )
        XCTAssertEqual(SettingsStore(keychain: keychain, defaults: defaults).apiKey(for: .groq), "gsk_key_typed_as_the_window_closes")
    }

    // MARK: - The real Keychain

    /// Opt-in: needs a real login Keychain, and writes under a test-only service name so
    /// the app's own key is never read or written.
    func testTheKeySurvivesARealKeychainRoundTrip() throws {
        guard ProcessInfo.processInfo.environment["WHISPERKEY_KEYCHAIN_INTEGRATION"] == "1" else {
            throw XCTSkip("Set WHISPERKEY_KEYCHAIN_INTEGRATION=1 to exercise the real login Keychain.")
        }

        let keychain = KeychainStore()
        let service = "WhisperKey.apiKeyFlowTests"
        let account = "groq"
        let value = "gsk_round_trip_\(UUID().uuidString)"
        defer { try? keychain.delete(service: service, account: account) }

        try keychain.write(value, service: service, account: account)
        XCTAssertEqual(try keychain.read(service: service, account: account), value)

        try keychain.delete(service: service, account: account)
        XCTAssertNil(try keychain.read(service: service, account: account))
    }

    // MARK: - Helpers

    private func groqKeyFromDotEnv() throws -> String {
        guard let key = DotEnvFile.value(for: "GROQ_API_KEY"), !key.isEmpty else {
            throw XCTSkip("No GROQ_API_KEY in .env at \(DotEnvFile.fileURL.path)")
        }
        return key
    }

    /// Waits out the controller's validation task and hands back the state it settled on.
    private func settledState(
        of controller: APIKeyInputController,
        timeout: TimeInterval = 30
    ) async throws -> APIKeyInputState {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, controller.state == .idle {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        while Date() < deadline, controller.state == .checking {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        if controller.state == .idle || controller.state == .checking {
            XCTFail("the validation never settled; state is \(controller.state)")
        }
        return controller.state
    }
}