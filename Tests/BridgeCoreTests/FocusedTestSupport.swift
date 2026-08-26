@testable import BridgeCore
import Foundation

internal final class FakeCodexAppServerConnection: CodexAppServerConnection, @unchecked Sendable {
    private var lines: [String]
    private let diagnosticsText: String
    private let stallWhenEmpty: Bool
    private(set) var sentMethods: [String] = []
    private(set) var sentMessages: [[String: Any]] = []
    private(set) var closed = false

    init(lines: [String], diagnostics: String = "", stallWhenEmpty: Bool = false) {
        self.lines = lines
        self.diagnosticsText = diagnostics
        self.stallWhenEmpty = stallWhenEmpty
    }

    var diagnostics: String { diagnosticsText }
    var processIdentifier: Int32? { 4242 }

    func start() throws {}

    func send(_ message: [String: Any]) throws {
        sentMethods.append(message["method"] as? String ?? "")
        sentMessages.append(message)
    }

    func readLine(deadline: Date) throws -> String? {
        if !lines.isEmpty {
            return lines.removeFirst()
        }
        if stallWhenEmpty {
            while Date() < deadline, !closed {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        return nil
    }

    func close() {
        closed = true
    }
}

internal final class FakeProgressCodexBackend: CodexBackend {
    let events: [CodexStreamEvent]
    let response: String

    init(events: [CodexStreamEvent], response: String) {
        self.events = events
        self.response = response
    }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        for event in events {
            onEvent?(event)
        }
        return CodexResponse(
            text: response,
            sessionId: "thread-progress",
            stdout: "",
            stderr: "",
            args: [],
            outputPath: ""
        )
    }
}

internal actor CapturingCodexBackend: CodexBackend {
    private var request: PromptRequest?
    private let response: String

    init(response: String) {
        self.response = response
    }

    func requestSnapshot() -> PromptRequest? { request }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        self.request = request
        onEvent?(.sessionStarted("thread-smoke"))
        onEvent?(.turnStarted("turn-smoke"))
        let marker = request.promptText.components(separatedBy: " ").first { $0.hasPrefix("CODEX_BRIDGE_SMOKE_") } ?? "CODEX_BRIDGE_SMOKE_UNKNOWN"
        return CodexResponse(
            text: "\(marker) SUCCESS \(response)",
            sessionId: "thread-smoke",
            stdout: "",
            stderr: "",
            args: [],
            outputPath: ""
        )
    }
}

internal actor GeneratedImageSmokeCodexBackend: CodexBackend {
    private var request: PromptRequest?

    func promptText() -> String? {
        request?.promptText
    }

    func requestSnapshot() -> PromptRequest? {
        request
    }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        self.request = request
        onEvent?(.sessionStarted("thread-generated-image"))
        onEvent?(.turnStarted("turn-generated-image"))
        let marker = request.promptText.components(separatedBy: .whitespacesAndNewlines)
            .first { $0.hasPrefix("CODEX_BRIDGE_SMOKE_") }?
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,:;"))
            ?? "CODEX_BRIDGE_SMOKE_UNKNOWN"
        guard let artifactPath = request.promptText.components(separatedBy: .newlines).compactMap({ line -> String? in
            let generatedPrefix = "Create a small valid PNG image file at this exact path: "
            let editPrefix = "Save the edited result as a valid PNG at this exact path:"
            if line.hasPrefix(generatedPrefix) {
                return String(line.dropFirst(generatedPrefix.count))
            }
            if line == editPrefix {
                return nil
            }
            if line.hasPrefix("/") && line.hasSuffix(".png") {
                return line
            }
            return nil
        }).first else {
            throw TestFailure(description: "Generated image smoke prompt did not include artifact path")
        }
        try Data("fake png".utf8).write(to: URL(fileURLWithPath: artifactPath))
        return CodexResponse(
            text: "\(marker) SUCCESS generated image ready.\nBRIDGE_ATTACH: \(artifactPath)",
            sessionId: "thread-generated-image",
            stdout: "",
            stderr: "",
            args: [],
            outputPath: artifactPath
        )
    }
}

internal final class ResponderCodexBackend: CodexBackend, @unchecked Sendable {
    private let responder: CodexInteractiveCallbackResponder?

    init(responder: CodexInteractiveCallbackResponder?) {
        self.responder = responder
    }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        guard let responder else {
            throw TestFailure(description: "Expected interactive callback responder")
        }
        onEvent?(.sessionStarted("thread-callback"))
        onEvent?(.turnStarted("turn-callback"))
        let isElicitationSmoke = request.promptText.contains("MCP elicitation smoke test")
        let method = isElicitationSmoke ? "mcpServer/elicitation/request" : "item/tool/requestUserInput"
        let params: [String: Any] = isElicitationSmoke
            ? ["message": "Confirm MCP elicitation answer"]
            : [
                "questions": [
                    [
                        "id": "choice",
                        "header": "Test",
                        "question": "Choose a test answer"
                    ]
                ]
            ]
        let reply = try responder(method, 80, params)
        let answer: String
        if isElicitationSmoke {
            let result = reply["result"] as? [String: Any]
            let content = result?["content"] as? [String: Any]
            answer = content?["response"] as? String ?? ""
        } else {
            let result = reply["result"] as? [String: Any]
            let answers = result?["answers"] as? [String: Any]
            let choice = answers?["choice"] as? [String: Any]
            let values = choice?["answers"] as? [String]
            answer = values?.first ?? ""
        }
        let appServerMarker = request.promptText.components(separatedBy: .whitespacesAndNewlines)
            .first { $0.hasPrefix("CODEX_BRIDGE_SMOKE_APP-SERVER-CALLBACK_") }?
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,:;"))
        let mcpMarker = request.promptText.components(separatedBy: .whitespacesAndNewlines)
            .first { $0.hasPrefix("CODEX_BRIDGE_SMOKE_MCP-ELICITATION-CALLBACK_") }?
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,:;"))
        let text = mcpMarker.map { "\($0) SUCCESS elicitation reply: \(answer)" }
            ?? appServerMarker.map { "\($0) SUCCESS callback reply: \(answer)" }
            ?? "Callback completed with \(answer)."
        return CodexResponse(
            text: text,
            sessionId: "thread-callback",
            stdout: "",
            stderr: "",
            args: [],
            outputPath: "/tmp/callback-output.txt"
        )
    }
}

internal final class QueueMessageSource: MessageSource {
    private var messages: [MessageItem]

    init(messages: [MessageItem]) {
        self.messages = messages
    }

    func append(_ message: MessageItem) {
        messages.append(message)
    }

    func initializeCursor(state: inout BridgeState) async throws {}

    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] {
        let result = messages.filter { $0.rowId > afterRowId }
        messages.removeAll()
        return result
    }
}

internal final class PersistentMessageSource: MessageSource {
    private var messages: [MessageItem]

    init(messages: [MessageItem]) {
        self.messages = messages
    }

    func initializeCursor(state: inout BridgeState) async throws {}

    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] {
        messages.filter { $0.rowId > afterRowId }
    }
}

internal final class CapturingReplySink: ReplySink, @unchecked Sendable {
    struct Reply: Equatable {
        var recipient: String
        var service: String
        var text: String
    }
    struct Attachment: Equatable {
        var recipient: String
        var service: String
        var filePath: String
    }

    private let collector = ReplyCollector()
    private let failAttachments: Bool

    init(failAttachments: Bool = false) {
        self.failAttachments = failAttachments
    }

    func repliesSnapshot() async -> [Reply] {
        await collector.snapshot()
    }
    func attachmentsSnapshot() async -> [Attachment] {
        await collector.attachmentsSnapshot()
    }
    func eventsSnapshot() async -> [String] {
        await collector.eventsSnapshot()
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        await collector.append(Reply(recipient: recipient, service: service, text: text))
        return OutboundDeliveryEvidence(transport: "test", detail: "captured text reply")
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        await collector.append(Attachment(recipient: recipient, service: service, filePath: filePath))
        if failAttachments {
            throw OutboundDeliveryFailure(message: "simulated attachment failure")
        }
        return OutboundDeliveryEvidence(transport: "test", dbRowId: 123, detail: "captured attachment")
    }
}

internal actor ReplyCollector {
    private var replies: [CapturingReplySink.Reply] = []
    private var attachments: [CapturingReplySink.Attachment] = []
    private var events: [String] = []

    func append(_ reply: CapturingReplySink.Reply) {
        replies.append(reply)
        events.append("text:\(reply.text)")
    }
    func append(_ attachment: CapturingReplySink.Attachment) {
        attachments.append(attachment)
        events.append("attachment:\(attachment.filePath)")
    }

    func snapshot() -> [CapturingReplySink.Reply] {
        replies
    }
    func attachmentsSnapshot() -> [CapturingReplySink.Attachment] {
        attachments
    }
    func eventsSnapshot() -> [String] {
        events
    }
}

internal final class IncrementingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private let step: TimeInterval

    init(start: Date, step: TimeInterval) {
        self.current = start
        self.step = step
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        let value = current
        current = current.addingTimeInterval(step)
        return value
    }
}

internal actor CapturingStreamPublisher {
    enum Mode {
        case success(publicUrl: String, commitHash: String, crosspostsJson: String? = nil)
        case failure(phase: String, error: String, stderr: String)
        case noisyFailure(phase: String, error: String, stdout: String, stderr: String)
    }

    private let mode: Mode
    private let delayNanoseconds: UInt64
    private var invocations: [StreamPublishInvocation] = []
    private var running = 0
    private var maxConcurrent = 0

    init(mode: Mode, delayNanoseconds: UInt64 = 0) {
        self.mode = mode
        self.delayNanoseconds = delayNanoseconds
    }

    func run(_ invocation: StreamPublishInvocation) async -> StreamPublishProcessResult {
        running += 1
        maxConcurrent = max(maxConcurrent, running)
        invocations.append(invocation)
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        defer { running -= 1 }
        switch mode {
        case .success(let publicUrl, let commitHash, let crosspostsJson):
            let crosspostsField = crosspostsJson.map { #","crossposts":"# + $0 } ?? ""
            let json = """
            {"success":true,"phase":"verify","publicUrl":"\(publicUrl)","commitHash":"\(commitHash)"\(crosspostsField)}
            """
            try? Data(json.utf8).write(to: URL(fileURLWithPath: invocation.resultJsonPath))
            return StreamPublishProcessResult(stdout: "published \(publicUrl)", stderr: "", exitCode: 0)
        case .failure(let phase, let error, let stderr):
            let json = """
            {"success":false,"phase":"\(phase)","error":"\(error)"}
            """
            try? Data(json.utf8).write(to: URL(fileURLWithPath: invocation.resultJsonPath))
            return StreamPublishProcessResult(stdout: "", stderr: stderr, exitCode: 1)
        case .noisyFailure(let phase, let error, let stdout, let stderr):
            let json = """
            {"success":false,"phase":"\(phase)","error":"\(error)"}
            """
            try? Data(json.utf8).write(to: URL(fileURLWithPath: invocation.resultJsonPath))
            return StreamPublishProcessResult(stdout: stdout, stderr: stderr, exitCode: 1)
        }
    }

    func invocationsSnapshot() -> [StreamPublishInvocation] {
        invocations
    }

    func maxConcurrentSnapshot() -> Int {
        maxConcurrent
    }
}

internal func parseStreamPublishResultForTest(_ json: String) throws -> StreamPublishResultSummary {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let resultJson = paths.tmpDir.appendingPathComponent("result.json")
    try Data(json.utf8).write(to: resultJson)
    return parseStreamPublishResult(
        resultJsonPath: resultJson.path,
        processResult: StreamPublishProcessResult(stdout: "noisy stdout", stderr: "noisy stderr", exitCode: 0)
    )
}

func testPaths() -> RuntimePaths {
    makeTestRuntimePaths()
}

func makeSmokeMessagesDb(paths: RuntimePaths) throws -> URL {
    try FileManager.default.createDirectory(at: paths.tmpDir, withIntermediateDirectories: true)
    let db = paths.tmpDir.appendingPathComponent("chat.db")
    try runSQLite(db, """
    CREATE TABLE message (
      ROWID INTEGER PRIMARY KEY,
      guid TEXT,
      text TEXT,
      attributedBody BLOB,
      is_from_me INTEGER,
      error INTEGER,
      date_delivered INTEGER,
      date INTEGER,
      service TEXT,
      handle_id INTEGER,
      thread_originator_guid TEXT,
      associated_message_guid TEXT,
      associated_message_type INTEGER,
      associated_message_emoji TEXT
    );
    CREATE TABLE handle (
      ROWID INTEGER PRIMARY KEY,
      id TEXT,
      service TEXT
    );
    CREATE TABLE attachment (
      ROWID INTEGER PRIMARY KEY,
      transfer_name TEXT,
      filename TEXT,
      mime_type TEXT,
      uti TEXT,
      transfer_state INTEGER
    );
    CREATE TABLE message_attachment_join (
      message_id INTEGER,
      attachment_id INTEGER
    );
    """)
    return db
}

internal func attributedBodyFixture(text: String, extraStrings: [String]) -> Data {
    let joined = (extraStrings + [text]).joined(separator: "\u{0}")
    return Data(joined.utf8)
}

internal func sqliteBlobLiteral(_ data: Data) -> String {
    "X'\(data.map { String(format: "%02x", $0) }.joined())'"
}

internal func insertRepairMessages(db: URL) throws {
    try runSQLite(db, """
    INSERT INTO handle (ROWID, id, service)
    VALUES (1, '+15206099095', 'iMessage');
    INSERT INTO message (ROWID, guid, text, attributedBody, is_from_me, date, service, handle_id)
    VALUES
      (887, 'guid-887', NULL, \(sqliteBlobLiteral(attributedBodyFixture(text: "Small update before you implement.", extraStrings: ["streamtyped", "NSMutableAttributedString", "NSObject"]))), 0, 1000000000, 'iMessage', 1),
      (888, 'guid-888', NULL, \(sqliteBlobLiteral(attributedBodyFixture(text: "Did you ever take my prior prompts anywhere?", extraStrings: ["streamtyped", "NSAttributedString"]))), 0, 1000000001, 'iMessage', 1),
      (889, 'guid-889', NULL, \(sqliteBlobLiteral(attributedBodyFixture(text: "Hello?", extraStrings: ["streamtyped", "__kIMMessagePartAttributeName"]))), 0, 1000000002, 'iMessage', 1);
    """)
}

internal func repairIncidentState() -> BridgeState {
    let original = MessageItem(
        rowId: 885,
        guid: "guid-885",
        text: "Please implement the Messages bridge side of the stream publisher.",
        handleId: "+15206099095",
        service: "iMessage",
        receivedAt: "2026-05-30T07:20:22.990Z",
        attachments: []
    )
    let batch = PendingBatch(
        handleId: "+15206099095",
        service: "iMessage",
        startedAt: "2026-05-30T07:20:22.990Z",
        deadlineAt: "2026-05-30T07:20:33.990Z",
        items: [original]
    )
    var state = defaultBridgeState()
    state.lastProcessedRowId = 885
    state.lastProcessedGuid = "guid-885"
    state.codexSession = CodexSessionState(sessionId: "thread-stale", startedAt: nil, lastPromptAt: nil, lastCompletedAt: nil, expiresAt: nil, lastErrorAt: nil)
    state.activeJob = ActiveJob(
        jobId: "stale-job",
        guid: "guid-885",
        rowId: 885,
        type: "promptBatch",
        receivedAt: "2026-05-30T07:20:34.732Z",
        promptPreview: original.text,
        recipient: "+15206099095",
        service: "iMessage",
        startedAt: "2026-05-30T07:20:34.732Z",
        lastProgressAt: nil,
        lastUserUpdateAt: nil,
        lastEventAt: "2026-05-30T07:27:05.270Z",
        codexPid: 999_999,
        codexSessionId: "thread-stale",
        codexTurnId: "turn-stale",
        outputPath: nil,
        sessionLogPath: nil,
        status: "running",
        lastObservedSummary: "Started bridge restart.",
        permissionRecoveryAttempts: 0,
        waitingForPermissionSince: nil,
        lastPermissionEventId: nil,
        recoverableBatch: batch
    )
    return state
}

internal func writeAutomationToml(id: String, name: String, status: String, paths: RuntimePaths) throws {
    let dir = paths.codexAutomationsDir.appendingPathComponent(id)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let toml = """
    version = 1
    id = "\(id)"
    kind = "cron"
    name = "\(name)"
    prompt = "test"
    status = "\(status)"
    rrule = "FREQ=YEARLY;BYMONTH=12;BYMONTHDAY=31;BYHOUR=23;BYMINUTE=59;BYSECOND=0"
    model = "gpt-test"
    execution_environment = "local"
    cwds = ["~"]
    created_at = 1778640000000
    updated_at = 1778640000000
    """
    try Data(toml.utf8).write(to: dir.appendingPathComponent("automation.toml"))
}

func runSQLite(_ db: URL, _ sql: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [db.path, sql]
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        throw TestFailure(description: "sqlite3 failed with status \(process.terminationStatus)")
    }
}

internal func shellQuoted(_ value: String) -> String {
    "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
}

internal func unwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw TestFailure(description: message) }
    return value
}

internal func readJsonObject(_ path: String) throws -> [String: Any] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw TestFailure(description: "Expected JSON object at \(path)")
    }
    return object
}

internal func waitForReplies(_ sink: CapturingReplySink, count: Int, timeout: TimeInterval = 5) async throws -> [CapturingReplySink.Reply] {
    let deadline = Date().addingTimeInterval(timeout)
    var replies = await sink.repliesSnapshot()
    while replies.count < count, Date() < deadline {
        try await Task.sleep(nanoseconds: 50_000_000)
        replies = await sink.repliesSnapshot()
    }
    guard replies.count >= count else {
        throw TestFailure(description: "Timed out waiting for \(count) replies; saw \(replies.count)")
    }
    return replies
}

internal func waitForReplies(
    _ sink: CapturingReplySink,
    timeout: TimeInterval = 5,
    until condition: ([CapturingReplySink.Reply]) -> Bool
) async throws -> [CapturingReplySink.Reply] {
    let deadline = Date().addingTimeInterval(timeout)
    var replies = await sink.repliesSnapshot()
    while !condition(replies), Date() < deadline {
        try await Task.sleep(nanoseconds: 50_000_000)
        replies = await sink.repliesSnapshot()
    }
    guard condition(replies) else {
        throw TestFailure(description: "Timed out waiting for matching reply; saw \(replies.count)")
    }
    return replies
}

internal func waitForState(_ stores: RuntimeStores, timeout: TimeInterval = 5, condition: (BridgeState) -> Bool) async throws -> BridgeState {
    let deadline = Date().addingTimeInterval(timeout)
    var latest = try stores.state.load()
    while !condition(latest), Date() < deadline {
        try await Task.sleep(nanoseconds: 50_000_000)
        latest = try stores.state.load()
    }
    guard condition(latest) else {
        throw TestFailure(description: "Timed out waiting for bridge state condition")
    }
    return latest
}

internal func message(rowId: Int64, text: String) -> MessageItem {
    MessageItem(rowId: rowId, guid: "guid-\(rowId)", text: text, handleId: "+1", service: "iMessage", receivedAt: "2026-05-09T00:00:00.000Z", attachments: [])
}

internal final class ConcurrentErrorRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptions: [String] = []

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return descriptions.isEmpty
    }

    func record(_ error: Error) {
        lock.lock()
        descriptions.append(String(describing: error))
        lock.unlock()
    }
}

internal func writeCapabilityCache(paths: RuntimePaths) throws {
    try FileManager.default.createDirectory(at: paths.stateDir, withIntermediateDirectories: true)
    let data = Data("""
    {
      "cachedAt" : "2026-05-09T00:00:00.000Z",
      "capabilities" : {
        "version" : "0.130.0",
        "appServerAvailable" : true,
        "remoteControlAvailable" : true,
        "threadReadAvailable" : true,
        "warnings" : []
      }
    }
    """.utf8)
    try data.write(to: paths.stateDir.appendingPathComponent("codex-capabilities.json"), options: .atomic)
}

internal func writeAutomationSessionFixture(paths: RuntimePaths) throws {
    let dir = paths.codexSessionsDir.appendingPathComponent("2026/05/13")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("rollout-2026-05-13T07-01-03-019e20ff-4dca-7571-9425-0713bddb0d73.jsonl")
    let data = Data("""
    {"timestamp":"2026-05-13T11:01:03.218Z","type":"session_meta","payload":{"id":"019e20ff-4dca-7571-9425-0713bddb0d73","cwd":"/Users/moss/Developer/Codex Misc"}}
    {"timestamp":"2026-05-13T11:01:07.737Z","type":"event_msg","payload":{"type":"user_message","message":"Automation: Morning News and Weather Digest\\nAutomation ID: morning-news-and-weather-digest\\nAutomation memory: $CODEX_HOME/automations/morning-news-and-weather-digest/memory.md"}}
    {"timestamp":"2026-05-13T11:05:16.869Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Morning Digest\\nBring an umbrella.\\n::inbox-item{title=\\"Morning digest\\" summary=\\"Review highlights\\"}"}}

    """.utf8)
    try data.write(to: file, options: .atomic)
}

internal func writeCapabilityCacheWithInventory(paths: RuntimePaths) throws {
    try FileManager.default.createDirectory(at: paths.stateDir, withIntermediateDirectories: true)
    let entry = CodexCapabilityCacheEntryForTest(
        cachedAt: "2026-05-09T00:00:00.000Z",
        capabilities: CodexCapabilities(
            version: "0.130.0",
            appServerAvailable: true,
            remoteControlAvailable: true,
            threadReadAvailable: true,
            inventory: CodexToolInventory(
                skills: [CodexSkillInventoryItem(name: "chrome:Chrome", enabled: true)],
                plugins: [CodexPluginInventoryItem(name: "openai-bundled", displayName: "OpenAI Bundled")],
                apps: [CodexAppInventoryItem(id: "browser", name: "Browser", isAccessible: true, isEnabled: true)],
                mcpServers: [CodexMcpServerInventoryItem(name: "node_repl", toolCount: 1)]
            ),
            warnings: []
        )
    )
    let data = try JSONEncoder().encode(entry)
    try data.write(to: paths.stateDir.appendingPathComponent("codex-capabilities.json"), options: .atomic)
}

internal struct CodexCapabilityCacheEntryForTest: Codable {
    var cachedAt: String
    var capabilities: CodexCapabilities
}
