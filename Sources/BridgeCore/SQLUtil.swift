import Foundation

/// Returns the value as a single-quoted SQLite string literal with embedded
/// quotes escaped. All hand-built SQL in the bridge must use this instead of
/// inline `replacingOccurrences` escaping.
internal func sqlQuotedLiteral(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
}
