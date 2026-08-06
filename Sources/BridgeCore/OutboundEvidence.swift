import Foundation

/// Builds the pipe-delimited outbound-evidence SELECT shared by the send
/// verifiers and doctor smoke probes. `columns` are concatenated with '|'
/// so both the SQLite CLI and native adapter expose one splittable line per row; `joins` and
/// `conditions` are emitted verbatim so each call site keeps its exact
/// joins and filters. A multi-line condition (e.g. a parenthesised OR
/// block) is passed as a single string with its own inner indentation.
internal func outboundEvidenceSQL(
    columns: [String],
    joins: [String] = [],
    conditions: [String],
    orderBy: String = "m.ROWID DESC",
    limit: String = "1"
) -> String {
    var lines = ["SELECT " + columns.joined(separator: " || '|' || "), "FROM message m"]
    lines += joins
    lines.append("WHERE " + conditions[0])
    lines += conditions.dropFirst().map { "  AND " + $0 }
    lines.append("ORDER BY " + orderBy)
    lines.append("LIMIT \(limit);")
    return lines.joined(separator: "\n")
}

/// Splits one pipe-delimited evidence row into its columns, keeping empty
/// fields so column counts stay stable regardless of NULL-coalesced values.
internal func outboundEvidenceFields<S: StringProtocol>(_ row: S) -> [String] {
    row.trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: "|", omittingEmptySubsequences: false)
        .map(String.init)
}

/// Runs an evidence SELECT against the Messages database read-only and
/// returns the parsed columns of the single result row (empty when no row
/// matched).
internal func queryOutboundEvidenceFields(messagesDbPath: String, sql: String, runner: ProcessRunner) async throws -> [String] {
    try await CLIMessagesDatabase(path: messagesDbPath, runner: runner).fields(sql: sql)
}

internal func queryOutboundEvidenceFields(database: any MessagesDatabaseQuerying, sql: String) async throws -> [String] {
    try await database.fields(sql: sql)
}

/// Newest outgoing message ROWID, used as the baseline before a send so
/// verification only has to inspect rows created afterwards.
package func latestOutgoingMessageRowId(messagesDbPath: String, runner: ProcessRunner = ProcessRunner()) async throws -> Int64 {
    try await latestOutgoingMessageRowId(database: CLIMessagesDatabase(path: messagesDbPath, runner: runner))
}

internal func latestOutgoingMessageRowId(database: any MessagesDatabaseQuerying) async throws -> Int64 {
    let sql = "SELECT COALESCE(MAX(ROWID), 0) FROM message WHERE is_from_me = 1;"
    let fields = try await database.fields(sql: sql)
    return Int64(fields.first ?? "") ?? 0
}
