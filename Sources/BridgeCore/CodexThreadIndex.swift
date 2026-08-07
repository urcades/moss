import CSQLite
import Foundation

/// Returns rollout session ids created by Codex's standalone execution path.
/// Interactive desktop tasks use `source = vscode`; automation runs use
/// `source = exec`. A nil result means the index could not be read and callers
/// must retain the broad compatibility scan.
internal func codexAutomationExecutionSessionIds(sessionsDirectory: URL) -> Set<String>? {
    let databasePath = sessionsDirectory
        .deletingLastPathComponent()
        .appendingPathComponent("state_5.sqlite")
        .path
    var connection: OpaquePointer?
    let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
    guard sqlite3_open_v2(databasePath, &connection, flags, nil) == SQLITE_OK,
          let connection else {
        if let connection { sqlite3_close_v2(connection) }
        return nil
    }
    defer { sqlite3_close_v2(connection) }
    sqlite3_busy_timeout(connection, 250)

    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(
        connection,
        "SELECT id FROM threads WHERE source = 'exec'",
        -1,
        &statement,
        nil
    ) == SQLITE_OK,
    let statement else { return nil }
    defer { sqlite3_finalize(statement) }

    var result = Set<String>()
    while true {
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            if let value = sqlite3_column_text(statement, 0) {
                result.insert(String(cString: value))
            }
        case SQLITE_DONE:
            return result
        default:
            return nil
        }
    }
}
