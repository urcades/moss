import BridgeCore
import Foundation

func runAutomationDeliveryTests() async throws {
    try await testAutomationDeliveryPersistsWatermarkBeforeSinkSend()
    try await testAutomationDeliverySinkFailureRollsBackWatermarkForRetry()
    try await testAutomationDeliveryHappyPathForwardsEachRunOnce()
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
