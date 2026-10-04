import Foundation

/// Reads the repository's `.env`, which holds a real `GROQ_API_KEY` for the integration
/// tests in this target. Nothing in the app reads `.env`; only these tests do.
enum DotEnvFile {

    /// The repository root, derived from this file's own location:
    /// `Tests/APIKeyFlowTests/DotEnvFile.swift`.
    static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static var fileURL: URL { repositoryRoot.appendingPathComponent(".env") }

    /// The value of one variable, or nil when the file or the variable is absent.
    /// Handles `export NAME=value`, surrounding quotes and `#` comments.
    static func value(for name: String) -> String? {
        guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count))
            }
            guard let separator = line.firstIndex(of: "=") else { continue }
            guard line[..<separator].trimmingCharacters(in: .whitespaces) == name else { continue }

            var value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, isQuoted(value) {
                value = String(value.dropFirst().dropLast())
            }
            return value
        }
        return nil
    }

    private static func isQuoted(_ value: String) -> Bool {
        let hasDoubleQuotes = value.hasPrefix("\"") && value.hasSuffix("\"")
        let hasSingleQuotes = value.hasPrefix("'") && value.hasSuffix("'")
        return hasDoubleQuotes || hasSingleQuotes
    }
}