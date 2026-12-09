import Foundation

/// What a log line may say about an error at `privacy: .public` (#246).
///
/// An error's text is not safe there: a provider's 401 body quotes a fragment of
/// the API key, a file error names `/Users/<name>/...`. The name is built from
/// the error's type and case only, so it says which failure happened and nothing
/// the failure carries.
public enum LogSafe {
    /// The error's log-safe name.
    ///
    /// - A Swift enum: its type and case, `TranscriptionError.unauthorized`, never
    ///   the associated values. A payload that is itself an error is named the same
    ///   way: `CaptureBeginError.recorder(AudioRecorderError.alreadyRecording)`.
    /// - An `NSError`, or a Foundation error bridged from one (`CocoaError`,
    ///   `URLError`, an `OSStatus` error): its domain and code,
    ///   `NSOSStatusErrorDomain#-10868`, never its message or `userInfo`.
    /// - Any other Swift error (a struct, a class): its type alone.
    ///
    /// The error's own `description` is never read: a type may put text in it.
    public static func name(of error: any Error) -> String {
        let typeName = String(describing: type(of: error))
        let bridged = error as NSError
        // A native Swift error bridges with its qualified type name as the domain;
        // any other domain is an NSError or a Foundation error that carries one.
        if bridged.domain != String(reflecting: type(of: error)) {
            return "\(bridged.domain)#\(bridged.code)"
        }
        let mirror = Mirror(reflecting: error)
        guard mirror.displayStyle == .enum else { return typeName }
        if let payload = mirror.children.first, let caseName = payload.label {
            if let inner = payload.value as? any Error {
                return "\(typeName).\(caseName)(\(name(of: inner)))"
            }
            return "\(typeName).\(caseName)"
        }
        // A case without a payload: its name is what the default description
        // prints, unless the type replaced that description with its own text.
        // Asked of the type, not the value: every error bridges to NSError, which
        // has a description, so `error is CustomStringConvertible` is always true.
        let errorType: Any.Type = type(of: error)
        if errorType is CustomStringConvertible.Type
            || errorType is CustomDebugStringConvertible.Type
            || errorType is TextOutputStreamable.Type {
            return "\(typeName)#\(bridged.code)"
        }
        return "\(typeName).\(String(describing: error))"
    }

    /// The name of an optional error, `nil` when there is none.
    public static func name(of error: (any Error)?) -> String {
        error.map { name(of: $0) } ?? "nil"
    }
}
