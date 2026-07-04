import BridgeCore
import Foundation

func runAutomationDeliveryTests() async throws {
    try await testAutomationDeliveryPersistsWatermarkBeforeSinkSend()
    try await testAutomationDeliverySinkFailureRollsBackWatermarkForRetry()
    try await testAutomationDeliveryHappyPathForwardsEachRunOnce()
    try await testAutomationDeliveryForwardsHeartbeatTaggedRunsPerTurn()
    try testAutomationScanReadBudgetKeepsActiveHeartbeatThread()
    try await testBareAutomationTagWithoutHeartbeatEnvelopeIsIgnored()
}

/// A quoted/pasted <automation_id> line outside a <heartbeat> envelope must
/// not attribute the turn: it would advance the route watermark to the
/// quoting session and permanently orphan the real heartbeat thread.
func testBareAutomationTagWithoutHeartbeatEnvelopeIsIgnored() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
    let automationId = "morning-news-and-weather-digest"
    try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: automationId)]))
    _ = try writeAutomationBareTagSpoofFixture(paths: paths, automationId: automationId, sessionId: "019e9999-0000-7000-8000-000000000001")

    let sink = AutomationDeliveryRecordingSink()
    let result = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: sink,
        now: Date(timeIntervalSince1970: 1_780_000_000),
        maximumFilesToRead: 10
    )

    try expect(result.forwardedCount == 0, "a bare tag line outside a heartbeat envelope does not attribute")
    try expect(sink.snapshot().isEmpty, "nothing is forwarded for the spoofed tag")
    let route = try expectAutomationRoute(stores, automationId: automationId)
    try expect(route.lastSeenSessionId == nil && route.lastDeliveredSessionId == nil, "the watermark does not advance past the spoofing session")
}

/// Ordering proof: the delivery watermark must already be persisted to bridge
/// state when the reply sink is invoked (persist-before-send, at-most-once).
func testAutomationDeliveryPersistsWatermarkBeforeSinkSend() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
    let automationId = "morning-news-and-weather-digest"
    let sessionId = "019e20ff-4dca-7571-9425-0713bddb0d73"
    try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: automationId)]))
    try writeAutomationDeliverySessionFixture(
        paths: paths,
        automationId: automationId,
        sessionId: sessionId,
        fileStamp: "2026-05-13T07-01-03",
        completedAt: "2026-05-13T11:05:16.869Z",
        message: "Morning digest: bring an umbrella."
    )

    let sink = AutomationDeliveryWatermarkProbeSink(stores: stores, automationId: automationId, expectedSessionId: sessionId)
    let result = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: sink,
        now: Date(timeIntervalSince1970: 1_778_650_000),
        maximumFilesToRead: 10
    )

    try expect(result.forwardedCount == 1, "watermark probe run forwards the completed automation run")
    try expect(sink.watermarkAdvancedObservations() == [true], "delivery watermark is persisted before the reply sink is invoked")
}

/// Crash-safety: a throwing sink must leave the run marked undelivered
/// (watermark rolled back and persisted) so a later poll retries it, and the
/// retry must deliver the message exactly once.
func testAutomationDeliverySinkFailureRollsBackWatermarkForRetry() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
    let automationId = "morning-news-and-weather-digest"
    let sessionId = "019e20ff-4dca-7571-9425-0713bddb0d73"
    try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: automationId)]))
    try writeAutomationDeliverySessionFixture(
        paths: paths,
        automationId: automationId,
        sessionId: sessionId,
        fileStamp: "2026-05-13T07-01-03",
        completedAt: "2026-05-13T11:05:16.869Z",
        message: "Morning digest: bring an umbrella."
    )

    var sinkFailurePropagated = false
    do {
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths,
            stores: stores,
            replySink: AutomationDeliveryFailingSink(),
            now: Date(timeIntervalSince1970: 1_778_650_000),
            maximumFilesToRead: 10
        )
    } catch {
        sinkFailurePropagated = true
    }
    try expect(sinkFailurePropagated, "reply sink failure propagates to the caller")
    let routeAfterFailure = try expectAutomationRoute(stores, automationId: automationId)
    try expect(routeAfterFailure.lastDeliveredSessionId != sessionId, "failed send leaves the run marked undelivered")

    let retrySink = AutomationDeliveryRecordingSink()
    let retryResult = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: retrySink,
        now: Date(timeIntervalSince1970: 1_778_650_010),
        maximumFilesToRead: 10
    )
    try expect(retryResult.forwardedCount == 1, "rolled-back run is retried on a later poll")
    try expect(
        retrySink.snapshot().map(\.text) == ["Morning digest: bring an umbrella."],
        "retry delivers the automation message exactly once"
    )
    let routeAfterRetry = try expectAutomationRoute(stores, automationId: automationId)
    try expect(routeAfterRetry.lastDeliveredSessionId == sessionId, "retry records the delivered session watermark")

    let repeatSink = AutomationDeliveryRecordingSink()
    let repeatResult = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: repeatSink,
        now: Date(timeIntervalSince1970: 1_778_650_020),
        maximumFilesToRead: 10
    )
    try expect(repeatResult.forwardedCount == 0, "delivered run is not redelivered after the retry")
    try expect(repeatSink.snapshot().isEmpty, "no replies are sent once the run is delivered")
}

/// Happy path: two completed runs forward once each; re-running forwards
/// nothing new.
func testAutomationDeliveryHappyPathForwardsEachRunOnce() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
    let alphaSessionId = "019e20ff-4dca-7571-9425-0713bddb0d73"
    let betaSessionId = "019e20ff-4dca-7571-9425-0713bddb0d74"
    try stores.state.save(automationDeliveryState(routes: [
        automationDeliveryRoute(automationId: "alpha-daily-digest", recipient: "+15550001"),
        automationDeliveryRoute(automationId: "beta-daily-digest", recipient: "+15550002")
    ]))
    try writeAutomationDeliverySessionFixture(
        paths: paths,
        automationId: "alpha-daily-digest",
        sessionId: alphaSessionId,
        fileStamp: "2026-05-13T07-01-03",
        completedAt: "2026-05-13T11:05:16.869Z",
        message: "Alpha digest ready."
    )
    try writeAutomationDeliverySessionFixture(
        paths: paths,
        automationId: "beta-daily-digest",
        sessionId: betaSessionId,
        fileStamp: "2026-05-13T07-02-03",
        completedAt: "2026-05-13T11:06:16.869Z",
        message: "Beta digest ready."
    )

    let sink = AutomationDeliveryRecordingSink()
    let result = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: sink,
        now: Date(timeIntervalSince1970: 1_778_650_000),
        maximumFilesToRead: 10
    )
    try expect(result.forwardedCount == 2, "both completed automation runs forward once each")
    let replies = sink.snapshot()
    try expect(replies.map(\.text) == ["Alpha digest ready.", "Beta digest ready."], "each automation forwards its own final message")
    try expect(replies.map(\.recipient) == ["+15550001", "+15550002"], "each automation forwards to its own route recipient")
    let alphaRoute = try expectAutomationRoute(stores, automationId: "alpha-daily-digest")
    let betaRoute = try expectAutomationRoute(stores, automationId: "beta-daily-digest")
    try expect(alphaRoute.lastDeliveredSessionId == alphaSessionId, "alpha route records its delivered session")
    try expect(betaRoute.lastDeliveredSessionId == betaSessionId, "beta route records its delivered session")

    let repeatSink = AutomationDeliveryRecordingSink()
    let repeatResult = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: repeatSink,
        now: Date(timeIntervalSince1970: 1_778_650_010),
        maximumFilesToRead: 10
    )
    try expect(repeatResult.forwardedCount == 0, "re-running forwards nothing new")
    try expect(repeatSink.snapshot().isEmpty, "re-running sends no replies")
}

/// Heartbeat automations (Codex 0.140+) append each run as a turn to one
/// long-lived thread and mark it with an `<automation_id>` tag instead of the
/// legacy `Automation ID:` header. Each new turn must forward exactly once,
/// keyed by its `session#turn` delivery id.
func testAutomationDeliveryForwardsHeartbeatTaggedRunsPerTurn() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
    let automationId = "morning-news-and-weather-digest"
    let sessionId = "019e93e4-8d75-7ad3-aef7-0d7610c25fdf"
    try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: automationId)]))
    try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: sessionId,
        turns: [(turnId: "019e9771-ab7b-7461-a8a9-d6c27c13f5e4", completedAt: "2026-06-05T11:03:57.242Z", message: "Friday digest: heat warning.")]
    )

    let firstSink = AutomationDeliveryRecordingSink()
    let firstResult = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: firstSink,
        now: Date(timeIntervalSince1970: 1_780_000_000),
        maximumFilesToRead: 10
    )
    try expect(firstResult.forwardedCount == 1, "heartbeat-tagged run forwards to the route")
    try expect(firstSink.snapshot().map(\.text) == ["Friday digest: heat warning."], "heartbeat run forwards the digest text")
    let routeAfterFirst = try expectAutomationRoute(stores, automationId: automationId)
    try expect(
        routeAfterFirst.lastDeliveredSessionId == "\(sessionId)#019e9771-ab7b-7461-a8a9-d6c27c13f5e4",
        "heartbeat delivery watermark is turn-scoped"
    )

    // The next run appends a new turn to the same rollout file.
    try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: sessionId,
        turns: [
            (turnId: "019e9771-ab7b-7461-a8a9-d6c27c13f5e4", completedAt: "2026-06-05T11:03:57.242Z", message: "Friday digest: heat warning."),
            (turnId: "019e9bbb-77c6-7b43-b87c-d68635bd52e9", completedAt: "2026-06-06T07:01:58.411Z", message: "Saturday digest: rain later.")
        ]
    )
    let secondSink = AutomationDeliveryRecordingSink()
    let secondResult = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: secondSink,
        now: Date(timeIntervalSince1970: 1_780_100_000),
        maximumFilesToRead: 10
    )
    try expect(secondResult.forwardedCount == 1, "a later heartbeat turn in the same thread forwards once")
    try expect(secondSink.snapshot().map(\.text) == ["Saturday digest: rain later."], "only the newest heartbeat turn is forwarded")
    let routeAfterSecond = try expectAutomationRoute(stores, automationId: automationId)
    try expect(
        routeAfterSecond.lastDeliveredSessionId == "\(sessionId)#019e9bbb-77c6-7b43-b87c-d68635bd52e9",
        "watermark advances to the newest delivered turn"
    )

    let repeatSink = AutomationDeliveryRecordingSink()
    let repeatResult = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: repeatSink,
        now: Date(timeIntervalSince1970: 1_780_200_000),
        maximumFilesToRead: 10
    )
    try expect(repeatResult.forwardedCount == 0, "delivered heartbeat turns are not redelivered")
    try expect(repeatSink.snapshot().isEmpty, "no replies once the newest turn is delivered")
}

/// The read budget must keep the most recently modified rollout files, not the
/// files with the newest session ids: a heartbeat thread keeps its original
/// session id forever while newer unrelated sessions accumulate after it.
func testAutomationScanReadBudgetKeepsActiveHeartbeatThread() throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let automationId = "morning-news-and-weather-digest"
    let heartbeatSessionId = "019e93e4-8d75-7ad3-aef7-0d7610c25fdf"
    let heartbeatFile = try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: heartbeatSessionId,
        turns: [(turnId: "019f27a3-14b6-75c1-a87a-d830671b26b9", completedAt: "2026-07-03T11:05:17.490Z", message: "Thursday digest: extreme heat.")]
    )
    let decoySessionIds = [
        "019f0000-0000-7000-8000-000000000001",
        "019f0000-0000-7000-8000-000000000002",
        "019f0000-0000-7000-8000-000000000003"
    ]
    var decoyFiles: [URL] = []
    for decoySessionId in decoySessionIds {
        decoyFiles.append(try writeAutomationDecoySessionFixture(paths: paths, sessionId: decoySessionId))
    }
    // Decoy session ids all sort after the heartbeat thread's id, but the
    // heartbeat thread is the most recently modified file.
    try setAutomationFixtureModificationDate(heartbeatFile, to: Date(timeIntervalSince1970: 1_782_000_000))
    for (index, decoyFile) in decoyFiles.enumerated() {
        try setAutomationFixtureModificationDate(decoyFile, to: Date(timeIntervalSince1970: 1_781_000_000 + TimeInterval(index)))
    }

    let scan = completedCodexAutomationRunScan(
        in: paths.codexSessionsDir,
        routes: [automationDeliveryRoute(automationId: automationId)],
        options: CodexAutomationScanOptions(maximumFilesToRead: 2)
    )

    try expect(scan.candidateFileCount == 4, "scan sees the heartbeat thread and all decoy sessions")
    try expect(scan.readFileCount == 2, "scan reads only files inside the read budget")
    try expect(scan.skippedFileCount == 2, "scan accounts for files trimmed by the read budget")
    try expect(
        scan.runs.map(\.sessionId) == ["\(heartbeatSessionId)#019f27a3-14b6-75c1-a87a-d830671b26b9"],
        "read budget keeps the recently modified heartbeat thread over newer session ids"
    )
    try expect(scan.runs.first?.message == "Thursday digest: extreme heat.", "budgeted scan still parses the heartbeat run")
}

private func automationDeliveryTestPaths() -> RuntimePaths {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("MessagesCodexBridgeTests")
        .appendingPathComponent(UUID().uuidString)
    return RuntimePaths.current(
        projectRoot: root,
        environment: [
            "MESSAGES_LLM_BRIDGE_HOME": root.appendingPathComponent("app-support").path,
            "MESSAGES_LLM_BRIDGE_LOG_DIR": root.appendingPathComponent("logs").path,
            "MESSAGES_LLM_BRIDGE_LAUNCH_AGENTS_DIR": root.appendingPathComponent("launch-agents").path,
            "CODEX_HOME": root.appendingPathComponent(".codex").path
        ]
    )
}

private func automationDeliveryRoute(automationId: String, recipient: String = "+15550100") -> CodexAutomationRoute {
    CodexAutomationRoute(
        automationId: automationId,
        name: automationId,
        recipient: recipient,
        service: "iMessage",
        createdFromGuid: nil,
        createdFromRowId: nil,
        createdAt: "2026-05-12T00:00:00.000Z"
    )
}

private func automationDeliveryState(routes: [CodexAutomationRoute]) -> BridgeState {
    BridgeState(
        lastProcessedGuid: nil,
        lastProcessedRowId: 0,
        pendingBatch: nil,
        activeJob: nil,
        codexSession: CodexSessionState(),
        automationRoutes: routes
    )
}

private func writeAutomationDeliverySessionFixture(
    paths: RuntimePaths,
    automationId: String,
    sessionId: String,
    fileStamp: String,
    completedAt: String,
    message: String
) throws {
    let dir = paths.codexSessionsDir.appendingPathComponent("2026/05/13")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("rollout-\(fileStamp)-\(sessionId).jsonl")
    let data = Data("""
    {"timestamp":"2026-05-13T11:01:03.218Z","type":"session_meta","payload":{"id":"\(sessionId)","cwd":"/Users/moss/Developer/Codex Misc"}}
    {"timestamp":"2026-05-13T11:01:07.737Z","type":"event_msg","payload":{"type":"user_message","message":"Automation: \(automationId)\\nAutomation ID: \(automationId)"}}
    {"timestamp":"\(completedAt)","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"\(message)"}}

    """.utf8)
    try data.write(to: file, options: .atomic)
}

/// Writes a heartbeat automation thread in the Codex 0.140+ layout: one
/// long-lived rollout file where each run is a `<heartbeat>` user message
/// (automation id carried in an `<automation_id>` tag) followed by a
/// turn-scoped `task_complete`. Rewriting with more turns models the scheduler
/// appending the next day's run to the same file.
@discardableResult
private func writeAutomationHeartbeatThreadFixture(
    paths: RuntimePaths,
    automationId: String,
    sessionId: String,
    turns: [(turnId: String, completedAt: String, message: String)]
) throws -> URL {
    let dir = paths.codexSessionsDir.appendingPathComponent("2026/06/04")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("rollout-2026-06-04T14-28-09-\(sessionId).jsonl")
    var lines = [
        #"{"timestamp":"2026-06-04T18:30:16.635Z","type":"session_meta","payload":{"id":"\#(sessionId)","cwd":"/Users/moss"}}"#,
        #"{"timestamp":"2026-06-04T18:51:14.672Z","type":"event_msg","payload":{"type":"user_message","message":"cool. I'll see you tomorrow morning at 7am!"}}"#,
        #"{"timestamp":"2026-06-04T18:51:20.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-setup","last_agent_message":"See you tomorrow."}}"#
    ]
    for turn in turns {
        let heartbeat = "<heartbeat>\\n  <automation_id>\(automationId)</automation_id>\\n  <current_time_iso>\(turn.completedAt)</current_time_iso>\\n  <instructions>Create a concise morning digest.</instructions>\\n</heartbeat>"
        lines.append(#"{"timestamp":"\#(turn.completedAt)","type":"event_msg","payload":{"type":"user_message","message":"\#(heartbeat)"}}"#)
        lines.append(#"{"timestamp":"\#(turn.completedAt)","type":"event_msg","payload":{"type":"task_complete","turn_id":"\#(turn.turnId)","last_agent_message":"\#(turn.message)"}}"#)
    }
    try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
    return file
}

/// Writes a rollout session where a user message quotes a bare
/// <automation_id> tag line with NO enclosing <heartbeat> envelope — the
/// spoof/paste case that must not attribute or advance the watermark.
private func writeAutomationBareTagSpoofFixture(paths: RuntimePaths, automationId: String, sessionId: String) throws -> URL {
    let dir = paths.codexSessionsDir.appendingPathComponent("2026/07/04")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("rollout-2026-07-04T09-00-00-\(sessionId).jsonl")
    let quoted = "hey look at this line I found:\\n<automation_id>\(automationId)</automation_id>"
    let data = Data("""
    {"timestamp":"2026-07-04T09:00:00.000Z","type":"session_meta","payload":{"id":"\(sessionId)","cwd":"/Users/moss"}}
    {"timestamp":"2026-07-04T09:00:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"\(quoted)"}}
    {"timestamp":"2026-07-04T09:00:02.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-spoof","last_agent_message":"That looks like a heartbeat marker."}}

    """.utf8)
    try data.write(to: file, options: .atomic)
    return file
}

/// Writes a rollout session with no automation content whose session id sorts
/// after the heartbeat thread's id.
private func writeAutomationDecoySessionFixture(paths: RuntimePaths, sessionId: String) throws -> URL {
    let dir = paths.codexSessionsDir.appendingPathComponent("2026/07/03")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("rollout-2026-07-03T01-00-00-\(sessionId).jsonl")
    let data = Data("""
    {"timestamp":"2026-07-03T01:00:00.000Z","type":"session_meta","payload":{"id":"\(sessionId)","cwd":"/Users/moss"}}
    {"timestamp":"2026-07-03T01:00:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"Ordinary bridge thread chatter."}}
    {"timestamp":"2026-07-03T01:00:02.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-ordinary","last_agent_message":"Ordinary reply"}}

    """.utf8)
    try data.write(to: file, options: .atomic)
    return file
}

private func setAutomationFixtureModificationDate(_ file: URL, to date: Date) throws {
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
}

private func expectAutomationRoute(_ stores: RuntimeStores, automationId: String) throws -> CodexAutomationRoute {
    guard let route = try stores.state.load().automationRoutes?.first(where: { $0.automationId == automationId }) else {
        throw TestFailure(description: "Expected automation route \(automationId) in bridge state")
    }
    return route
}

private struct AutomationDeliveryFailingSink: ReplySink {
    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        throw OutboundDeliveryFailure(message: "simulated automation send failure")
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        throw OutboundDeliveryFailure(message: "unexpected attachment send in automation delivery test")
    }
}

private final class AutomationDeliveryRecordingSink: ReplySink, @unchecked Sendable {
    struct Reply: Equatable {
        var recipient: String
        var service: String
        var text: String
    }

    private let lock = NSLock()
    private var replies: [Reply] = []

    func snapshot() -> [Reply] {
        lock.lock()
        defer { lock.unlock() }
        return replies
    }

    private func record(_ reply: Reply) {
        lock.lock()
        replies.append(reply)
        lock.unlock()
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        record(Reply(recipient: recipient, service: service, text: text))
        return OutboundDeliveryEvidence(transport: "test", detail: "recorded automation reply")
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        throw OutboundDeliveryFailure(message: "unexpected attachment send in automation delivery test")
    }
}

/// Reply sink that, when invoked, loads the bridge state store and records
/// whether the delivery watermark for the expected run was already persisted.
private final class AutomationDeliveryWatermarkProbeSink: ReplySink, @unchecked Sendable {
    private let stores: RuntimeStores
    private let automationId: String
    private let expectedSessionId: String
    private let lock = NSLock()
    private var observations: [Bool] = []

    init(stores: RuntimeStores, automationId: String, expectedSessionId: String) {
        self.stores = stores
        self.automationId = automationId
        self.expectedSessionId = expectedSessionId
    }

    func watermarkAdvancedObservations() -> [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return observations
    }

    private func record(_ advanced: Bool) {
        lock.lock()
        observations.append(advanced)
        lock.unlock()
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        let route = try stores.state.load().automationRoutes?.first { $0.automationId == automationId }
        record(route?.lastDeliveredSessionId == expectedSessionId)
        return OutboundDeliveryEvidence(transport: "test", detail: "probed automation reply")
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        throw OutboundDeliveryFailure(message: "unexpected attachment send in automation delivery test")
    }
}
