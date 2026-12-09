import Foundation
import XCTest
import LogPrivacy

private enum ProviderFailure: Error {
    case unauthorized(message: String)
    case timedOut
    case rejected(String, Int)
}

/// An error whose own text would leak if the name read it.
private enum LoudFailure: Error, CustomStringConvertible {
    case loud
    var description: String { "loud failure at /Users/someone/Recordings/take.wav" }
}

private struct FileFailure: Error {
    let path: String
}

private enum WrappingFailure: Error {
    case inner(ProviderFailure)
}

final class LogSafeTests: XCTestCase {

    func testEnumCaseWithTextPayloadNamesTheCaseOnly() {
        let error = ProviderFailure.unauthorized(message: "Incorrect API key provided: sk-secret")
        let name = LogSafe.name(of: error)
        XCTAssertEqual(name, "ProviderFailure.unauthorized")
        XCTAssertFalse(name.contains("sk-secret"))
    }

    func testEnumCaseWithUnlabeledPayloadsNamesTheCaseOnly() {
        let name = LogSafe.name(of: ProviderFailure.rejected("/Users/someone/take.wav", 413))
        XCTAssertEqual(name, "ProviderFailure.rejected")
    }

    func testEnumCaseWithoutPayloadNamesTheCase() {
        XCTAssertEqual(LogSafe.name(of: ProviderFailure.timedOut), "ProviderFailure.timedOut")
    }

    func testEnumWithItsOwnDescriptionNeverReadsIt() {
        let name = LogSafe.name(of: LoudFailure.loud)
        XCTAssertTrue(name.hasPrefix("LoudFailure"), name)
        XCTAssertFalse(name.contains("/Users/"), name)
        XCTAssertFalse(name.contains("loud failure"), name)
    }

    func testNestedErrorPayloadIsNamedTheSameWay() {
        let error = WrappingFailure.inner(.unauthorized(message: "sk-secret"))
        XCTAssertEqual(LogSafe.name(of: error), "WrappingFailure.inner(ProviderFailure.unauthorized)")
    }

    func testStructErrorNamesTheTypeOnly() {
        let name = LogSafe.name(of: FileFailure(path: "/Users/someone/take.wav"))
        XCTAssertEqual(name, "FileFailure")
    }

    func testNSErrorNamesDomainAndCodeOnly() {
        let error = NSError(
            domain: NSOSStatusErrorDomain,
            code: -10868,
            userInfo: [
                NSLocalizedDescriptionKey: "The operation couldn't be completed for /Users/someone/take.wav",
                NSFilePathErrorKey: "/Users/someone/take.wav",
            ]
        )
        XCTAssertEqual(LogSafe.name(of: error), "NSOSStatusErrorDomain#-10868")
    }

    func testBridgedFoundationErrorNamesDomainAndCodeOnly() {
        let error = CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/Users/someone/take.wav"])
        XCTAssertEqual(LogSafe.name(of: error), "NSCocoaErrorDomain#4")
    }

    func testMissingErrorIsNil() {
        let error: (any Error)? = nil
        XCTAssertEqual(LogSafe.name(of: error), "nil")
    }
}
