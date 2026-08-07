@testable import BridgeCore
import Foundation
import Testing

@Suite("Task 6 native Messages SQLite", .serialized)
struct Task6NativeSQLiteTests {
    @Test("Codex thread index isolates automation executions from interactive tasks")
    func codexThreadIndexIsolation() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("codex-thread-index-\(UUID().uuidString)")
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("state_5.sqlite")
        try task6RunSQLite(database, """
        CREATE TABLE threads(id TEXT PRIMARY KEY, source TEXT NOT NULL);
        INSERT INTO threads VALUES('automation-run', 'exec');
        INSERT INTO threads VALUES('interactive-task', 'vscode');
        INSERT INTO threads VALUES('subagent-task', '{"subagent":{}}');
        """)

        #expect(codexAutomationExecutionSessionIds(sessionsDirectory: sessions) == ["automation-run"])
        try FileManager.default.removeItem(at: database)
        #expect(codexAutomationExecutionSessionIds(sessionsDirectory: sessions) == nil)
    }

    @Test("database mode defaults to CLI and rejects unknown values")
    func modeCompatibility() throws {
        let paths = makeTestRuntimePaths()
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        #expect(config.effectiveMessagesDatabaseMode == .cli)
        config.messagesDatabaseMode = "native"
        #expect(config.effectiveMessagesDatabaseMode == .native)
        try validateConfig(config)
        config.messagesDatabaseMode = "automatic"
        #expect(throws: StoreError.self) { try validateConfig(config) }

        let legacyJSON = try JSONEncoder().encode(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let decoded = try JSONDecoder().decode(BridgeConfig.self, from: legacyJSON)
        #expect(decoded.effectiveMessagesDatabaseMode == .cli)
    }

    @Test("native query preserves Unicode quoting nulls and a large backlog")
    func nativeValueParity() async throws {
        let db = try makeTask6Database()
        defer { try? FileManager.default.removeItem(at: db) }
        try task6RunSQLite(db, "CREATE TABLE sample(id INTEGER, text TEXT, real REAL, empty TEXT); INSERT INTO sample VALUES (1, 'O''Brien 🙂', 2.5, NULL);")
        var sql = "BEGIN;"
        for id in 2...1_002 { sql += "INSERT INTO sample VALUES(\(id), 'row-\(id)', \(id).5, '');" }
        try task6RunSQLite(db, sql + "COMMIT;")

        let native = MessagesSQLiteDatabase(path: db.path)
        let rows = try await native.rows(sql: "SELECT id, text, real, empty FROM sample ORDER BY id;")
        #expect(rows.count == 1_002)
        #expect(rows[0].int64("id") == 1)
        #expect(rows[0].string("text") == "O'Brien 🙂")
        #expect(rows[0].string("real") == "2.5")
        #expect(rows[0].string("empty") == nil)
        #expect(rows.last?.string("text") == "row-1002")

        try task6RunSQLite(db, "CREATE TABLE binary_value(blob BLOB, nul_text TEXT); INSERT INTO binary_value VALUES(X'00FF41', CAST(X'610062' AS TEXT));")
        let binarySQL = "SELECT blob, nul_text FROM binary_value;"
        let cliRows = try await CLIMessagesDatabase(path: db.path, runner: ProcessRunner()).rows(sql: binarySQL)
        let nativeRows = try await native.rows(sql: binarySQL)
        #expect(nativeRows == cliRows)
        #expect(nativeRows.first?.string("blob") == "\0ÿA")
        #expect(nativeRows.first?.string("nul_text") == "a")
    }

    @Test("native connection reopens after database replacement")
    func replacementInvalidation() async throws {
        let db = try makeTask6Database()
        defer { try? FileManager.default.removeItem(at: db) }
        try task6RunSQLite(db, "CREATE TABLE sample(value TEXT); INSERT INTO sample VALUES('old');")
        let native = MessagesSQLiteDatabase(path: db.path)
        #expect(try await native.fields(sql: "SELECT value FROM sample;") == ["old"])

        let replacement = try makeTask6Database()
        try task6RunSQLite(replacement, "CREATE TABLE sample(value TEXT); INSERT INTO sample VALUES('new');")
        try FileManager.default.removeItem(at: db)
        try FileManager.default.moveItem(at: replacement, to: db)
        #expect(try await native.fields(sql: "SELECT value FROM sample;") == ["new"])
    }

    @Test("native inbound matches CLI for text attributed bodies attachments replies and tapbacks")
    func inboundFixtureParity() async throws {
        let db = try makeTask6MessagesDatabase()
        defer { try? FileManager.default.removeItem(at: db) }
        let native = SQLiteMessageSource(dbPath: db.path, trustedSenders: ["moss@example.com"], databaseMode: .native)
        let cli = SQLiteMessageSource(dbPath: db.path, trustedSenders: ["moss@example.com"], databaseMode: .cli)
        let nativeMessages = try await native.fetchNewMessages(afterRowId: 0)
        let cliMessages = try await cli.fetchNewMessages(afterRowId: 0)

        #expect(nativeMessages == cliMessages)
        #expect(nativeMessages.map(\.rowId) == [1, 2, 3, 4])
        #expect(nativeMessages[0].text == "hello")
        #expect(nativeMessages[1].text == "Attributed 🙂")
        #expect(nativeMessages[2].attachments.map(\.attachmentId) == [10])
        #expect(nativeMessages[2].repliedToText == "hello")
        #expect(nativeMessages[3].associatedMessageType == 2000)
        #expect(nativeMessages[3].associatedMessageEmoji == "👍")
    }

    @Test("native Messages fetch p95 stays below fifty milliseconds after warmup")
    func nativeFetchPerformanceGate() async throws {
        let db = try makeTask6MessagesDatabase()
        defer { try? FileManager.default.removeItem(at: db) }
        let source = SQLiteMessageSource(
            dbPath: db.path,
            trustedSenders: ["moss@example.com"],
            databaseMode: .native
        )
        _ = try await source.fetchNewMessages(afterRowId: 0)

        var durationsMilliseconds: [Double] = []
        for _ in 0..<101 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = try await source.fetchNewMessages(afterRowId: 0)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            durationsMilliseconds.append(Double(elapsed) / 1_000_000)
        }
        durationsMilliseconds.sort()
        let p95 = durationsMilliseconds[95]
        print("NATIVE_MESSAGES_FETCH_P95_MS=\(p95)")
        #expect(p95 < 50.0)
    }

    @Test("native outbound fixtures use no sqlite3 subprocess")
    func outboundFixtureAndZeroCLI() async throws {
        let db = try makeTask6MessagesDatabase()
        defer { try? FileManager.default.removeItem(at: db) }
        try task6RunSQLite(db, "INSERT INTO message(ROWID,guid,text,is_from_me,error,date_delivered) VALUES(20,'out-20','O''Brien',1,0,9);")
        let invocations = Task6Invocations()
        let runner = ProcessRunner(commandObserver: invocations.append)
        let database = MessagesDatabaseRouter(path: db.path, mode: .native, runner: runner)

        let evidence = try await messagesTextDeliveryEvidence(database: database, afterRowId: 0, text: "O'Brien")
        #expect(evidence.dbRowId == 20)
        #expect(try await latestOutgoingMessageRowId(database: database) == 20)
        try task6RunSQLite(db, "INSERT INTO message(ROWID,guid,text,is_from_me,error,date_delivered) VALUES(21,'out-21','',1,0,10); INSERT INTO attachment(ROWID,transfer_name,transfer_state) VALUES(11,'quote''s.png',5); INSERT INTO message_attachment_join VALUES(21,11);")
        let attachmentFields = try await database.fields(sql: outgoingAttachmentEvidenceSQL(afterRowId: 20, originalFileName: "quote's.png"))
        #expect(attachmentFields == ["21", "0", "5", "10", "out-21"])
        try task6RunSQLite(db, "INSERT INTO message(ROWID,guid,text,is_from_me,error,date_delivered) VALUES(30,'failed-text','',1,25,0); INSERT INTO message(ROWID,guid,text,is_from_me,error,date_delivered) VALUES(31,'failed-attachment','',1,0,0); INSERT INTO attachment(ROWID,transfer_name,transfer_state) VALUES(12,'failed.png',6); INSERT INTO message_attachment_join VALUES(31,12);")
        let paths = makeTestRuntimePaths()
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.messagesDbPath = db.path
        config.messagesDatabaseMode = "native"
        let failures = try await recentFailedOutboundEvidence(config: config, runner: runner)
        #expect(failures.map(\.rowId) == [31, 30])
        #expect(invocations.sqliteLaunchCount == 0)
    }

    @Test("shadow reports mismatch and keeps CLI authoritative")
    func shadowAuthority() async throws {
        let cliRows = [SQLiteRow(values: ["rowid": .int(1), "guid": .string("cli")])]
        let nativeRows = [SQLiteRow(values: ["rowid": .int(2), "guid": .string("native")])]
        let warnings = Task6Warnings()
        let router = MessagesDatabaseRouter(
            mode: .shadow,
            cli: Task6StubDatabase(rows: cliRows, fieldRows: [["cli"]]),
            native: Task6StubDatabase(rows: nativeRows, fieldRows: [["native"]]),
            mismatchHandler: warnings.append
        )
        #expect(try await router.rows(sql: "SELECT") == cliRows)
        #expect(try await router.fields(sql: "SELECT") == ["cli"])
        #expect(warnings.values.count == 2)
    }

    @Test("shadow confirmation ignores a concurrent append between queries")
    func shadowConcurrentAppend() async throws {
        let old = [SQLiteRow(values: ["rowid": .int(1)])]
        let appended = [SQLiteRow(values: ["rowid": .int(1)]), SQLiteRow(values: ["rowid": .int(2)])]
        let warnings = Task6Warnings()
        let router = MessagesDatabaseRouter(
            mode: .shadow,
            cli: Task6SequencedDatabase(rowResults: [old, appended]),
            native: Task6StubDatabase(rows: appended, fieldRows: []),
            mismatchHandler: warnings.append
        )
        #expect(try await router.rows(sql: "SELECT") == old)
        #expect(warnings.values.isEmpty)

        let middle = [SQLiteRow(values: ["rowid": .int(2)])]
        let newer = [SQLiteRow(values: ["rowid": .int(3)])]
        let threeState = Task6SequencedDatabase(
            rowResults: [old, newer],
            fieldResults: [["old"], ["newer"]],
            fieldRowResults: [[["old"]], [["newer"]]]
        )
        let candidate = Task6StubDatabase(rows: middle, fieldRows: [["middle"]])
        let threeStateRouter = MessagesDatabaseRouter(mode: .shadow, cli: threeState, native: candidate, mismatchHandler: warnings.append)
        #expect(try await threeStateRouter.rows(sql: "SELECT") == old)
        #expect(try await threeStateRouter.fields(sql: "SELECT") == ["old"])
        #expect(try await threeStateRouter.fieldRows(sql: "SELECT") == [["old"]])
        #expect(warnings.values.isEmpty)
    }

    @Test("native open failure retains actionable Full Disk Access guidance")
    func fullDiskAccessError() async {
        let database = MessagesSQLiteDatabase(path: "/private/task6-missing-\(UUID().uuidString).sqlite")
        do {
            _ = try await database.rows(sql: "SELECT 1;")
            Issue.record("Expected missing database failure")
        } catch {
            #expect(String(describing: error).contains("Full Disk Access"))
        }
    }

    @Test("native long query enforces its explicit timeout")
    func queryTimeout() async throws {
        let db = try makeTask6Database()
        defer { try? FileManager.default.removeItem(at: db) }
        let database = MessagesSQLiteDatabase(path: db.path, queryTimeoutMilliseconds: 1)
        do {
            _ = try await database.fields(sql: "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<100000000) SELECT sum(x) FROM n;")
            Issue.record("Expected native query timeout")
        } catch {
            #expect(String(describing: error).contains("timed out"))
        }
    }

    @Test("native busy database fails within the configured bound")
    func busyDatabase() async throws {
        let db = try makeTask6Database()
        defer { try? FileManager.default.removeItem(at: db) }
        try task6RunSQLite(db, "CREATE TABLE lockrow(value INTEGER); INSERT INTO lockrow VALUES(1);")
        let locker = Process()
        let input = Pipe()
        let output = Pipe()
        locker.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        locker.arguments = [db.path]
        locker.standardInput = input
        locker.standardOutput = output
        try locker.run()
        input.fileHandleForWriting.write(Data("BEGIN EXCLUSIVE; UPDATE lockrow SET value=2; SELECT 'LOCKED';\n".utf8))
        let marker = output.fileHandleForReading.readData(ofLength: 7)
        #expect(String(decoding: marker, as: UTF8.self).contains("LOCKED"))
        defer {
            input.fileHandleForWriting.write(Data("ROLLBACK;\n.quit\n".utf8))
            locker.waitUntilExit()
        }

        let database = MessagesSQLiteDatabase(path: db.path, busyTimeoutMilliseconds: 50)
        do {
            _ = try await database.fields(sql: "SELECT value FROM lockrow;")
            Issue.record("Expected database busy failure")
        } catch {
            let detail = String(describing: error).lowercased()
            #expect(detail.contains("locked") || detail.contains("busy"))
        }
    }

    @Test("native query cancellation interrupts SQLite work")
    func cancellation() async throws {
        let db = try makeTask6Database()
        defer { try? FileManager.default.removeItem(at: db) }
        let database = MessagesSQLiteDatabase(path: db.path, queryTimeoutMilliseconds: 10_000)
        let task = Task {
            try await database.fields(sql: "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<100000000) SELECT sum(x) FROM n;")
        }
        try await Task.sleep(nanoseconds: 10_000_000)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("native cancellation interrupts a database busy wait promptly")
    func cancellationWhileBusy() async throws {
        let db = try makeTask6Database()
        defer { try? FileManager.default.removeItem(at: db) }
        try task6RunSQLite(db, "CREATE TABLE lockrow(value INTEGER); INSERT INTO lockrow VALUES(1);")
        let lock = try task6ExclusiveLock(db)
        defer { lock.release() }
        let database = MessagesSQLiteDatabase(path: db.path, busyTimeoutMilliseconds: 10_000, queryTimeoutMilliseconds: 10_000)
        let started = DispatchTime.now().uptimeNanoseconds
        let task = Task.detached { try await database.fields(sql: "SELECT value FROM lockrow;") }
        try await Task.sleep(nanoseconds: 20_000_000)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        #expect(elapsedMs < 500)
    }

    @Test("failed native query attempts are counted")
    func failedNativeMetrics() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("task6-metrics-\(UUID().uuidString)")
        let recorder = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: directory)
        let database = MessagesSQLiteDatabase(path: "/private/task6-missing-\(UUID().uuidString).sqlite", metrics: recorder)
        _ = try? await database.rows(sql: "SELECT 1;")
        #expect(recorder.snapshot().metrics.sqliteNativeQueries == 1)
    }

    @Test("every codexmsgctl reply sink propagates the configured database mode")
    func cliCompositionPropagatesMode() throws {
        let sourceDirectory = task6RepositoryRoot().appendingPathComponent("Sources/codexmsgctl-swift")
        let sourceURLs = try FileManager.default.contentsOfDirectory(
            at: sourceDirectory,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "swift" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let source = try sourceURLs
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n")
        let calls = source.components(separatedBy: "AppleMessagesReplySink(").dropFirst()
        #expect(!calls.isEmpty)
        for call in calls {
            let initializer = call.prefix { $0 != ")" }
            #expect(initializer.contains("databaseMode: config.effectiveMessagesDatabaseMode"))
        }
    }
}

private func makeTask6Database() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("task6-\(UUID().uuidString).sqlite")
    _ = FileManager.default.createFile(atPath: url.path, contents: nil)
    return url
}

private func makeTask6MessagesDatabase() throws -> URL {
    let db = try makeTask6Database()
    try task6RunSQLite(db, """
    CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
    CREATE TABLE message(
      ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB,
      date INTEGER DEFAULT 0, handle_id INTEGER, service TEXT,
      is_from_me INTEGER DEFAULT 0, error INTEGER DEFAULT 0,
      date_delivered INTEGER DEFAULT 0, thread_originator_guid TEXT,
      associated_message_guid TEXT, associated_message_type INTEGER,
      associated_message_emoji TEXT
    );
    CREATE TABLE attachment(ROWID INTEGER PRIMARY KEY, filename TEXT, mime_type TEXT, uti TEXT, transfer_name TEXT, transfer_state INTEGER DEFAULT 0);
    CREATE TABLE message_attachment_join(message_id INTEGER, attachment_id INTEGER);
    INSERT INTO handle VALUES(1, 'moss@example.com', 'iMessage');
    INSERT INTO message(ROWID,guid,text,date,handle_id,service,is_from_me) VALUES(1,'one','hello',1,1,'iMessage',0);
    INSERT INTO message(ROWID,guid,text,attributedBody,date,handle_id,service,is_from_me) VALUES(2,'two',NULL,\(task6BlobLiteral(task6AttributedBody("Attributed 🙂"))),2,1,'iMessage',0);
    INSERT INTO message(ROWID,guid,text,date,handle_id,service,is_from_me,thread_originator_guid) VALUES(3,'three','reply',3,1,'iMessage',0,'one');
    INSERT INTO attachment VALUES(10, '/tmp/photo.png', 'image/png', 'public.png', 'photo.png', 5);
    INSERT INTO message_attachment_join VALUES(3,10);
    INSERT INTO message(ROWID,guid,text,date,handle_id,service,is_from_me,associated_message_guid,associated_message_type,associated_message_emoji) VALUES(4,'four','',4,1,'iMessage',0,'one',2000,'👍');
    """)
    return db
}

private func task6RunSQLite(_ db: URL, _ sql: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [db.path, sql]
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        throw MessagesDatabaseError(message: "fixture sqlite3 failed with \(process.terminationStatus)")
    }
}

private func task6AttributedBody(_ text: String) -> Data {
    Data("streamtyped\0NSAttributedString\0NSObject\0\(text)".utf8)
}

private func task6BlobLiteral(_ data: Data) -> String {
    "X'\(data.map { String(format: "%02x", $0) }.joined())'"
}

private struct Task6StubDatabase: MessagesDatabaseQuerying {
    var rowsValue: [SQLiteRow]
    var fieldRowsValue: [[String]]

    init(rows: [SQLiteRow], fieldRows: [[String]]) {
        rowsValue = rows
        fieldRowsValue = fieldRows
    }

    func rows(sql: String) async throws -> [SQLiteRow] { rowsValue }
    func fields(sql: String) async throws -> [String] { fieldRowsValue.first ?? [] }
    func fieldRows(sql: String) async throws -> [[String]] { fieldRowsValue }
}

private final class Task6SequencedDatabase: MessagesDatabaseQuerying, @unchecked Sendable {
    private let lock = NSLock()
    private var rowResults: [[SQLiteRow]]
    private var fieldResults: [[String]]
    private var fieldRowResults: [[[String]]]
    init(rowResults: [[SQLiteRow]], fieldResults: [[String]] = [], fieldRowResults: [[[String]]] = []) {
        self.rowResults = rowResults
        self.fieldResults = fieldResults
        self.fieldRowResults = fieldRowResults
    }
    func rows(sql: String) async throws -> [SQLiteRow] {
        lock.withLock { rowResults.count > 1 ? rowResults.removeFirst() : (rowResults.first ?? []) }
    }
    func fields(sql: String) async throws -> [String] {
        lock.withLock { fieldResults.count > 1 ? fieldResults.removeFirst() : (fieldResults.first ?? []) }
    }
    func fieldRows(sql: String) async throws -> [[String]] {
        lock.withLock { fieldRowResults.count > 1 ? fieldRowResults.removeFirst() : (fieldRowResults.first ?? []) }
    }
}

private final class Task6DatabaseLock {
    let process: Process
    let input: Pipe
    init(process: Process, input: Pipe) { self.process = process; self.input = input }
    func release() {
        input.fileHandleForWriting.write(Data("ROLLBACK;\n.quit\n".utf8))
        process.waitUntilExit()
    }
}

private func task6ExclusiveLock(_ db: URL) throws -> Task6DatabaseLock {
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [db.path]
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    input.fileHandleForWriting.write(Data("BEGIN EXCLUSIVE; UPDATE lockrow SET value=2; SELECT 'LOCKED';\n".utf8))
    _ = output.fileHandleForReading.readData(ofLength: 7)
    return Task6DatabaseLock(process: process, input: input)
}

private func task6RepositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

private final class Task6Invocations: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [ProcessInvocation] = []
    func append(_ invocation: ProcessInvocation) { lock.withLock { values.append(invocation) } }
    var sqliteLaunchCount: Int {
        lock.withLock { values.filter { URL(fileURLWithPath: $0.executable).lastPathComponent == "sqlite3" }.count }
    }
}

private final class Task6Warnings: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ value: String) { lock.withLock { storage.append(value) } }
    var values: [String] { lock.withLock { storage } }
}
