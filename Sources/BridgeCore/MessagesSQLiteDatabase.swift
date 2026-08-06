import CSQLite
import Foundation

internal protocol MessagesDatabaseQuerying: Sendable {
    func rows(sql: String) async throws -> [SQLiteRow]
    func fields(sql: String) async throws -> [String]
    func fieldRows(sql: String) async throws -> [[String]]
}

internal struct MessagesDatabaseError: Error, CustomStringConvertible, Sendable {
    let message: String
    var description: String { message }
}

internal final class CLIMessagesDatabase: MessagesDatabaseQuerying, Sendable {
    private let path: String
    private let runner: ProcessRunner

    init(path: String, runner: ProcessRunner) {
        self.path = path
        self.runner = runner
    }

    func rows(sql: String) async throws -> [SQLiteRow] {
        let result = try await runSQLiteCompatibilityQuery(["-readonly", "-json", path, sql], runner: runner)
        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.isEmpty ? [] : try JSONDecoder().decode([SQLiteRow].self, from: Data(output.utf8))
    }

    func fields(sql: String) async throws -> [String] {
        let rows = try await fieldRows(sql: sql)
        return rows.first ?? []
    }

    func fieldRows(sql: String) async throws -> [[String]] {
        let result = try await runSQLiteCompatibilityQuery(["-readonly", path, sql], runner: runner)
        return result.stdout.split(whereSeparator: \.isNewline).map(outboundEvidenceFields)
    }
}

internal actor MessagesSQLiteDatabase: MessagesDatabaseQuerying {
    private let path: String
    private let busyTimeoutMilliseconds: Int32
    private let queryTimeoutMilliseconds: Int
    private let metrics: any RuntimeMetricsRecording
    nonisolated(unsafe) private var connection: OpaquePointer?
    nonisolated(unsafe) private var statements: [String: OpaquePointer] = [:]
    nonisolated(unsafe) private var statementOrder: [String] = []
    private var identity: String?

    init(
        path: String,
        busyTimeoutMilliseconds: Int32 = Int32(ProcessTimeoutPolicy.sqliteCompatibilityMilliseconds),
        queryTimeoutMilliseconds: Int = ProcessTimeoutPolicy.sqliteCompatibilityMilliseconds,
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current
    ) {
        self.path = path
        self.busyTimeoutMilliseconds = max(1, busyTimeoutMilliseconds)
        self.queryTimeoutMilliseconds = max(1, queryTimeoutMilliseconds)
        self.metrics = metrics
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        if let connection { sqlite3_close_v2(connection) }
    }

    func rows(sql: String) async throws -> [SQLiteRow] {
        let control = makeQueryControl()
        return try await withTaskCancellationHandler {
            let result = try execute(sql: sql, control: control)
            return result.values.map { values in
                SQLiteRow(values: Dictionary(uniqueKeysWithValues: zip(result.columns, values)))
            }
        } onCancel: {
            control.cancel()
        }
    }

    func fields(sql: String) async throws -> [String] {
        let rows = try await fieldRows(sql: sql)
        return rows.first ?? []
    }

    func fieldRows(sql: String) async throws -> [[String]] {
        let control = makeQueryControl()
        return try await withTaskCancellationHandler {
            let result = try execute(sql: sql, control: control)
            let cliFormattedOutput = result.values
                .map { $0.map(\.stringValue).joined(separator: "|") }
                .joined(separator: "\n")
            return cliFormattedOutput.split(whereSeparator: \.isNewline).map(outboundEvidenceFields)
        } onCancel: {
            control.cancel()
        }
    }

    private func makeQueryControl() -> SQLiteQueryControl {
        SQLiteQueryControl(
            deadline: DispatchTime.now().uptimeNanoseconds + UInt64(queryTimeoutMilliseconds) * 1_000_000,
            busyTimeoutMilliseconds: busyTimeoutMilliseconds
        )
    }

    private func execute(sql: String, control: SQLiteQueryControl) throws -> NativeQueryResult {
        try Task.checkCancellation()
        metrics.recordSQLiteQuery(mode: .native)
        let db = try openConnectionIfNeeded()
        let unmanagedControl = Unmanaged.passRetained(control)
        sqlite3_progress_handler(db, 1_000, sqliteQueryProgress, unmanagedControl.toOpaque())
        sqlite3_busy_handler(db, sqliteQueryBusy, unmanagedControl.toOpaque())
        var activeStatement: OpaquePointer?
        defer {
            sqlite3_progress_handler(db, 0, nil, nil)
            sqlite3_busy_handler(db, nil, nil)
            unmanagedControl.release()
            if let activeStatement {
                sqlite3_reset(activeStatement)
                sqlite3_clear_bindings(activeStatement)
            }
        }
        let statement: OpaquePointer
        do {
            statement = try preparedStatement(sql: sql, connection: db)
        } catch {
            if control.isCancelled { throw CancellationError() }
            if DispatchTime.now().uptimeNanoseconds >= control.deadline {
                throw MessagesDatabaseError(message: "Messages database query timed out after \(queryTimeoutMilliseconds) ms.")
            }
            throw error
        }
        activeStatement = statement
        let count = Int(sqlite3_column_count(statement))
        let columns = (0..<count).map { index in
            String(cString: sqlite3_column_name(statement, Int32(index)))
        }
        var rows: [[SQLiteValue]] = []
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else {
                if status == SQLITE_BUSY, control.isCancelled { throw CancellationError() }
                if status == SQLITE_BUSY, DispatchTime.now().uptimeNanoseconds >= control.deadline {
                    throw MessagesDatabaseError(message: "Messages database query timed out after \(queryTimeoutMilliseconds) ms.")
                }
                if status == SQLITE_INTERRUPT, control.isCancelled { throw CancellationError() }
                if status == SQLITE_INTERRUPT, DispatchTime.now().uptimeNanoseconds >= control.deadline {
                    throw MessagesDatabaseError(message: "Messages database query timed out after \(queryTimeoutMilliseconds) ms.")
                }
                throw sqliteError(connection: db, status: status)
            }
            rows.append((0..<count).map { sqliteValue(statement: statement, column: Int32($0)) })
        }
        return NativeQueryResult(columns: columns, values: rows)
    }

    private func openConnectionIfNeeded() throws -> OpaquePointer {
        let metadata: StrictFileMetadata
        do {
            guard let current = try strictFileMetadata(at: URL(fileURLWithPath: path), followSymbolicLinks: true) else {
                throw MessagesDatabaseError(message: "Messages database is missing at \(path). Grant Full Disk Access if macOS is blocking access.")
            }
            metadata = current
        } catch let error as MessagesDatabaseError {
            throw error
        } catch {
            throw MessagesDatabaseError(message: "Unable to inspect Messages database at \(path): \(error). Grant Full Disk Access to the bridge and helper.")
        }
        if let connection, identity == metadata.identity { return connection }
        closeConnection()
        var opened: OpaquePointer?
        let status = sqlite3_open_v2(path, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let opened else {
            let detail = opened.flatMap(sqlite3_errmsg).map(String.init(cString:)) ?? "SQLite error \(status)"
            if let opened { sqlite3_close_v2(opened) }
            throw MessagesDatabaseError(message: "Unable to open Messages database read-only at \(path): \(detail). Grant Full Disk Access to the bridge and helper.")
        }
        sqlite3_extended_result_codes(opened, 1)
        connection = opened
        identity = metadata.identity
        return opened
    }

    private func preparedStatement(sql: String, connection: OpaquePointer) throws -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v3(connection, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil)
        guard status == SQLITE_OK, let statement else { throw sqliteError(connection: connection, status: status) }
        statements[sql] = statement
        statementOrder.append(sql)
        if statementOrder.count > 32 {
            let evictedSQL = statementOrder.removeFirst()
            if let evicted = statements.removeValue(forKey: evictedSQL) { sqlite3_finalize(evicted) }
        }
        return statement
    }

    private func closeConnection() {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll(keepingCapacity: true)
        statementOrder.removeAll(keepingCapacity: true)
        if let connection { sqlite3_close_v2(connection) }
        connection = nil
        identity = nil
    }

    private func sqliteError(connection: OpaquePointer, status: Int32) -> MessagesDatabaseError {
        let detail = String(cString: sqlite3_errmsg(connection))
        return MessagesDatabaseError(message: "Messages database query failed (\(status)): \(detail)")
    }
}

internal final class MessagesDatabaseRouter: MessagesDatabaseQuerying, Sendable {
    private let mode: MessagesDatabaseMode
    private let cli: any MessagesDatabaseQuerying
    private let native: any MessagesDatabaseQuerying
    private let mismatchHandler: @Sendable (String) -> Void

    init(
        path: String,
        mode: MessagesDatabaseMode,
        runner: ProcessRunner = ProcessRunner(),
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current,
        mismatchHandler: @escaping @Sendable (String) -> Void = { message in
            FileHandle.standardError.write(Data("WARN \(message)\n".utf8))
        }
    ) {
        self.mode = mode
        self.cli = CLIMessagesDatabase(path: path, runner: runner)
        self.native = MessagesSQLiteDatabase(path: path, metrics: metrics)
        self.mismatchHandler = mismatchHandler
    }

    internal init(
        mode: MessagesDatabaseMode,
        cli: any MessagesDatabaseQuerying,
        native: any MessagesDatabaseQuerying,
        mismatchHandler: @escaping @Sendable (String) -> Void
    ) {
        self.mode = mode
        self.cli = cli
        self.native = native
        self.mismatchHandler = mismatchHandler
    }

    func rows(sql: String) async throws -> [SQLiteRow] {
        switch mode {
        case .cli: return try await cli.rows(sql: sql)
        case .native: return try await native.rows(sql: sql)
        case .shadow:
            let authoritative = try await cli.rows(sql: sql)
            do {
                let candidate = try await native.rows(sql: sql)
                if candidate != authoritative {
                    let confirmation = try await cli.rows(sql: sql)
                    if confirmation == authoritative { mismatchHandler("Native Messages SQLite shadow result differed from stable CLI authority.") }
                }
            } catch {
                mismatchHandler("Native Messages SQLite shadow query failed: \(error)")
            }
            return authoritative
        }
    }

    func fields(sql: String) async throws -> [String] {
        switch mode {
        case .cli: return try await cli.fields(sql: sql)
        case .native: return try await native.fields(sql: sql)
        case .shadow:
            let authoritative = try await cli.fields(sql: sql)
            do {
                let candidate = try await native.fields(sql: sql)
                if candidate != authoritative {
                    let confirmation = try await cli.fields(sql: sql)
                    if confirmation == authoritative { mismatchHandler("Native Messages SQLite shadow fields differed from stable CLI authority.") }
                }
            } catch {
                mismatchHandler("Native Messages SQLite shadow fields query failed: \(error)")
            }
            return authoritative
        }
    }

    func fieldRows(sql: String) async throws -> [[String]] {
        switch mode {
        case .cli: return try await cli.fieldRows(sql: sql)
        case .native: return try await native.fieldRows(sql: sql)
        case .shadow:
            let authoritative = try await cli.fieldRows(sql: sql)
            do {
                let candidate = try await native.fieldRows(sql: sql)
                if candidate != authoritative {
                    let confirmation = try await cli.fieldRows(sql: sql)
                    if confirmation == authoritative { mismatchHandler("Native Messages SQLite shadow field rows differed from stable CLI authority.") }
                }
            } catch {
                mismatchHandler("Native Messages SQLite shadow field rows query failed: \(error)")
            }
            return authoritative
        }
    }
}

internal final class MessagesDatabaseRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var databases: [String: MessagesDatabaseRouter] = [:]

    func database(
        path: String,
        mode: MessagesDatabaseMode,
        runner: ProcessRunner,
        metrics: any RuntimeMetricsRecording
    ) -> MessagesDatabaseRouter {
        let key = "\(mode.rawValue):\(path)"
        return lock.withLock {
            if let existing = databases[key] { return existing }
            let database = MessagesDatabaseRouter(path: path, mode: mode, runner: runner, metrics: metrics)
            databases[key] = database
            return database
        }
    }
}

private struct NativeQueryResult {
    var columns: [String]
    var values: [[SQLiteValue]]
}

private final class SQLiteQueryControl: @unchecked Sendable {
    let deadline: UInt64
    let busyDeadline: UInt64
    private let lock = NSLock()
    private var cancelled = false
    init(deadline: UInt64, busyTimeoutMilliseconds: Int32 = 10_000) {
        self.deadline = deadline
        let busyNanos = UInt64(max(1, busyTimeoutMilliseconds)) * 1_000_000
        let now = DispatchTime.now().uptimeNanoseconds
        let addition = now.addingReportingOverflow(busyNanos)
        self.busyDeadline = min(deadline, addition.overflow ? .max : addition.partialValue)
    }
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

private let sqliteQueryProgress: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { context in
    guard let context else { return 0 }
    let control = Unmanaged<SQLiteQueryControl>.fromOpaque(context).takeUnretainedValue()
    return control.isCancelled || DispatchTime.now().uptimeNanoseconds >= control.deadline ? 1 : 0
}

private let sqliteQueryBusy: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32 = { context, _ in
    guard let context else { return 0 }
    let control = Unmanaged<SQLiteQueryControl>.fromOpaque(context).takeUnretainedValue()
    guard !control.isCancelled else { return 0 }
    let now = DispatchTime.now().uptimeNanoseconds
    guard now < control.deadline, now < control.busyDeadline else { return 0 }
    usleep(1_000)
    return 1
}

private func sqliteValue(statement: OpaquePointer, column: Int32) -> SQLiteValue {
    switch sqlite3_column_type(statement, column) {
    case SQLITE_INTEGER: return .int(sqlite3_column_int64(statement, column))
    case SQLITE_FLOAT: return .double(sqlite3_column_double(statement, column))
    case SQLITE_TEXT:
        guard let bytes = sqlite3_column_text(statement, column) else { return .null }
        return .string(String(cString: bytes))
    case SQLITE_BLOB:
        guard let bytes = sqlite3_column_blob(statement, column) else { return .string("") }
        let count = Int(sqlite3_column_bytes(statement, column))
        let data = Data(bytes: bytes, count: count)
        return .string(String(data: data, encoding: .isoLatin1) ?? "")
    default: return .null
    }
}

private extension SQLiteValue {
    var stringValue: String {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .null: return ""
        }
    }
}
