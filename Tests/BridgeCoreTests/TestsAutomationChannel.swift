@testable import BridgeCore
import Foundation

/// Phase 4 automation-channel suite: automation routes anchored to pinned
/// registry threads, indexed delivery sends, and reply-to-digest routing.
func runAutomationChannelTests() async throws {
    try await testAutomationDeliveryCreatesPinnedRegistryThreadOnce()
    try await testAutomationDeliveryHonorsPersistedThreadKey()
    try await testAutomationDeliveryNonHeartbeatRouteThreadHasNilCodexThreadId()
    try await testAutomationDeliverySendIndexedAsAutomationKind()
    try await testReplyToDigestRoutesConversationSliceWithQuotedContext()
    try testAutomationRouteThreadKeyMergeRoundTrip()
    try await testStaleAutomationWarningFiresOnceAndOnlyOnce()
    try await testDeliveryClearsStaleWarningAndReArms()
    try await testNeverDeliveredRouteMeasuresStalenessFromCreatedAt()
    try await testTickSendsStaleWarningThroughRecordingPath()
    try await testStatusAndAutomationsSurfaceStaleRoutes()
    try testAutomationStaleAfterMsConfigValidation()
    try await testOutOfBandAutomationAdoptedAnnouncedAndForwardedSamePass()
    try await testInactivePausedAndSmokeAutomationsAreNotAdopted()
}

/// First delivery slugs the route name into a stable pinned thread; later
/// deliveries reuse the persisted key instead of re-slugging, update
/// activity, and never create a second thread.
func testAutomationDeliveryCreatesPinnedRegistryThreadOnce() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
    let automationId = "morning-news-and-weather-digest"
    let heartbeatThreadId = "019e93e4-8d75-7ad3-aef7-0d7610c25fdf"
    var seeded = automationDeliveryState(routes: [
        automationChannelRoute(automationId: automationId, name: "Morning News and Weather Digest")
    ])
    seeded.threads = []
    try stores.state.save(seeded)
    try writeAutomationChannelToml(paths: paths, automationId: automationId, name: "Morning News and Weather Digest", targetThreadId: heartbeatThreadId)
    try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: heartbeatThreadId,
        turns: [(turnId: "turn-day-1", completedAt: "2026-07-03T11:03:57.242Z", message: "Thursday digest: extreme heat.")]
    )

    let firstResult = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: AutomationDeliveryRecordingSink(),
        now: Date(timeIntervalSince1970: 1_782_000_000),
        maximumFilesToRead: 10
    )
    try expect(firstResult.forwardedCount == 1, "first heartbeat run forwards")
    let afterFirst = try stores.state.load()
    let expectedKey = "morning-news-and-weather-digest"
    let firstThread = afterFirst.thread(forKey: expectedKey)
    try expect(firstThread != nil, "delivery creates the route's registry thread keyed by the name slug")
    try expect(firstThread?.pinned == true, "the automation thread is pinned")
    try expect(firstThread?.displayName == expectedKey, "the automation thread display name is the slug")
    try expect(firstThread?.recipient == "+15550100" && firstThread?.service == "iMessage", "the automation thread carries the route's recipient and service")
    try expect(firstThread?.codexThreadId == heartbeatThreadId, "the automation thread anchors the heartbeat target thread id")
    try expect(afterFirst.automationRoutes?.first?.threadKey == expectedKey, "the chosen thread key is persisted on the route")
    let firstCreatedAt = firstThread?.createdAt

    // The scheduler appends the next day's run to the same heartbeat file.
    try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: heartbeatThreadId,
        turns: [
            (turnId: "turn-day-1", completedAt: "2026-07-03T11:03:57.242Z", message: "Thursday digest: extreme heat."),
            (turnId: "turn-day-2", completedAt: "2026-07-04T11:01:58.411Z", message: "Friday digest: rain later.")
        ]
    )
    let secondResult = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: AutomationDeliveryRecordingSink(),
        now: Date(timeIntervalSince1970: 1_782_086_400),
        maximumFilesToRead: 10
    )
    try expect(secondResult.forwardedCount == 1, "the next heartbeat turn forwards once")
    let afterSecond = try stores.state.load()
    try expect(afterSecond.threads?.count == 1, "later deliveries reuse the pinned thread instead of creating another")
    let secondThread = afterSecond.thread(forKey: expectedKey)
    try expect(secondThread?.createdAt == firstCreatedAt, "the pinned thread keeps its original createdAt")
    try expect((secondThread?.lastActivityAt ?? "") > (firstThread?.lastActivityAt ?? ""), "a later delivery stamps fresh activity")
    try expect(afterSecond.automationRoutes?.first?.threadKey == expectedKey, "the persisted thread key is stable across runs")
}

/// A route with a persisted threadKey never re-slugs — delivery reuses the
/// exact key, revives a closed thread, and refreshes its Codex session to
/// the declared heartbeat target.
func testAutomationDeliveryHonorsPersistedThreadKey() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
    let automationId = "morning-news-and-weather-digest"
    let heartbeatThreadId = "019e93e4-8d75-7ad3-aef7-0d7610c25fdf"
    var route = automationChannelRoute(automationId: automationId, name: "Morning News and Weather Digest")
    route.threadKey = "digest-legacy"
    var seeded = automationDeliveryState(routes: [route])
    seeded.threads = [BridgeThread(
        key: "digest-legacy",
        displayName: "digest-legacy",
        recipient: "+15550100",
        service: "iMessage",
        codexThreadId: "stale-session",
        createdAt: "2026-06-01T00:00:00.000Z",
        lastActivityAt: "2026-06-01T00:00:00.000Z",
        closedAt: "2026-06-02T00:00:00.000Z"
    )]
    try stores.state.save(seeded)
    try writeAutomationChannelToml(paths: paths, automationId: automationId, name: "Morning News and Weather Digest", targetThreadId: heartbeatThreadId)
    try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: heartbeatThreadId,
        turns: [(turnId: "turn-day-1", completedAt: "2026-07-03T11:03:57.242Z", message: "Thursday digest: extreme heat.")]
    )

    let result = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: AutomationDeliveryRecordingSink(),
        now: Date(timeIntervalSince1970: 1_782_000_000),
        maximumFilesToRead: 10
    )

    try expect(result.forwardedCount == 1, "run forwards for a route with a persisted thread key")
    let state = try stores.state.load()
    try expect(state.threads?.count == 1, "the persisted key is reused instead of slugging a second thread")
    let thread = state.thread(forKey: "digest-legacy")
    try expect(thread?.closedAt == nil, "a new delivery revives the closed automation thread")
    try expect(thread?.pinned == true, "the revived thread is pinned")
    try expect(thread?.codexThreadId == heartbeatThreadId, "the declared heartbeat target overrides a stale session id")
    try expect(state.automationRoutes?.first?.threadKey == "digest-legacy", "the persisted thread key never re-slugs")
}

/// Routes whose automation.toml declares no target_thread_id (legacy cron
/// automations) still get a pinned thread, but with no Codex session bound.
func testAutomationDeliveryNonHeartbeatRouteThreadHasNilCodexThreadId() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
    let automationId = "alpha-daily-digest"
    var seeded = automationDeliveryState(routes: [automationDeliveryRoute(automationId: automationId)])
    seeded.threads = []
    try stores.state.save(seeded)
    try writeAutomationChannelToml(paths: paths, automationId: automationId, name: automationId, targetThreadId: nil)
    try writeAutomationDeliverySessionFixture(
        paths: paths,
        automationId: automationId,
        sessionId: "019e20ff-4dca-7571-9425-0713bddb0d73",
        fileStamp: "2026-05-13T07-01-03",
        completedAt: "2026-05-13T11:05:16.869Z",
        message: "Alpha digest ready."
    )

    let result = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: AutomationDeliveryRecordingSink(),
        now: Date(timeIntervalSince1970: 1_778_650_000),
        maximumFilesToRead: 10
    )

    try expect(result.forwardedCount == 1, "non-heartbeat run forwards")
    let state = try stores.state.load()
    let thread = state.thread(forKey: "alpha-daily-digest")
    try expect(thread != nil, "non-heartbeat routes still get a pinned registry thread")
    try expect(thread?.pinned == true, "non-heartbeat automation thread is pinned")
    try expect(thread?.codexThreadId == nil, "a route without a declared heartbeat target binds no Codex session")
}

/// Through the bridge tick, the delivery send is recorded and indexed under
/// the route's thread with kind .automation so anchors and tapbacks resolve.
func testAutomationDeliverySendIndexedAsAutomationKind() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    let automationId = "morning-news-and-weather-digest"
    let heartbeatThreadId = "019e93e4-8d75-7ad3-aef7-0d7610c25fdf"
    try stores.state.save(automationDeliveryState(routes: [
        automationChannelRoute(automationId: automationId, name: "Morning News and Weather Digest", recipient: "+15206099095")
    ]))
    try writeAutomationChannelToml(paths: paths, automationId: automationId, name: "Morning News and Weather Digest", targetThreadId: heartbeatThreadId)
    try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: heartbeatThreadId,
        turns: [(turnId: "turn-day-1", completedAt: "2026-07-03T11:03:57.242Z", message: "Thursday digest: extreme heat.")]
    )
    let sink = AutomationChannelSequencedSink(guidPrefix: "automation-sent")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AutomationChannelStagedSource(stages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AutomationChannelRecordingBackend(response: "unused", sessionIdToReturn: "sess-unused") },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()

    let replies = sink.snapshot()
    // v0.9.1: pinned automation deliveries are always tagged (provenance),
    // regardless of how many threads are live.
    try expect(replies.map(\.text) == ["【morning-news-and-weather-digest】 Thursday digest: extreme heat."], "the tick forwards the digest once, tagged with its automation thread name")
    let state = try stores.state.load()
    let expectedKey = "morning-news-and-weather-digest"
    try expect(state.threadKey(forSentGuid: "automation-sent-1") == expectedKey, "the delivery guid is indexed under the automation thread")
    let ref = state.sentMessageIndex?.first { $0.guid == "automation-sent-1" }
    try expect(ref?.messageKind == .automation, "the delivery send is indexed with kind automation")
    try expect(state.thread(forKey: expectedKey)?.pinned == true, "the tick-created automation thread is pinned")
    try expect(state.thread(forKey: expectedKey)?.codexThreadId == heartbeatThreadId, "the tick-created automation thread binds the heartbeat session")
}

/// An inline reply to a delivered digest carries the quoted delivery into the
/// receipt-time conversation slice without resuming the automation session.
func testReplyToDigestRoutesConversationSliceWithQuotedContext() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let automationId = "morning-news-and-weather-digest"
    let heartbeatThreadId = "019e93e4-8d75-7ad3-aef7-0d7610c25fdf"
    try stores.state.save(automationDeliveryState(routes: [
        automationChannelRoute(automationId: automationId, name: "Morning News and Weather Digest", recipient: "+15206099095")
    ]))
    try writeAutomationChannelToml(paths: paths, automationId: automationId, name: "Morning News and Weather Digest", targetThreadId: heartbeatThreadId)
    try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: heartbeatThreadId,
        turns: [(turnId: "turn-day-1", completedAt: "2026-07-03T11:03:57.242Z", message: "Thursday digest: extreme heat.")]
    )
    let sink = AutomationChannelSequencedSink(guidPrefix: "digest-sent")
    let reply = MessageItem(
        rowId: 1, guid: "user-reply-1", text: "tell me more about the heat warning",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T11:59:00.000Z", attachments: [],
        threadOriginatorGuid: "digest-sent-1",
        repliedToText: "Thursday digest: extreme heat.",
        repliedToIsFromMe: true
    )
    let source = AutomationChannelStagedSource(stages: [[], [reply]])
    let backend = AutomationChannelRecordingBackend(response: "The heat warning runs through Saturday.", sessionIdToReturn: "sess-after-reply")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()

    let expectedKey = "morning-news-and-weather-digest"
    let afterDigest = try stores.state.load()
    try expect(afterDigest.threadKey(forSentGuid: "digest-sent-1") == expectedKey, "the digest guid anchors the automation thread")

    _ = try await service.tick()
    let sliceKey = "slice-2026-07-03-day"
    let final = try await waitForAutomationChannelState(stores) { state in
        state.thread(forKey: sliceKey)?.activeJob == nil && state.thread(forKey: sliceKey)?.codexThreadId == "sess-after-reply"
    }
    let invocations = backend.invocationsSnapshot()
    try expect(invocations.count == 1, "the digest reply runs exactly one codex job")
    try expect(invocations.first?.sessionId == nil, "the human follow-up never resumes the automation heartbeat session")
    try expect(invocations.first?.promptText.contains("Thursday digest: extreme heat.") == true, "the delivered digest is retained as quoted reply context")
    try expect(final.threads?.count == 2, "the digest reply opens its receipt-time slice beside the pinned automation thread")
    try expect(final.thread(forKey: expectedKey)?.codexThreadId == heartbeatThreadId, "the automation heartbeat UUID remains unchanged")
    try expect(final.thread(forKey: expectedKey)?.pinned == true, "the automation thread remains pinned")
    let texts = sink.snapshot().map(\.text)
    try expect(texts.contains { $0.contains("The heat warning runs through Saturday.") }, "the follow-up answer is sent back to the chat")
}

/// The concurrent-save merge backfills a missing threadKey and lets a newer
/// save win, so the persisted key survives stale writers.
func testAutomationRouteThreadKeyMergeRoundTrip() throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var keyed = automationChannelRoute(automationId: "alpha-daily-digest", name: "Alpha Daily Digest")
    keyed.threadKey = "alpha-daily-digest"
    try stores.state.save(automationDeliveryState(routes: [keyed]))

    // A stale writer that never saw the delivery saves the route without a key.
    var stale = keyed
    stale.threadKey = nil
    try stores.state.save(automationDeliveryState(routes: [stale]))
    let afterStaleSave = try stores.state.load()
    try expect(afterStaleSave.automationRoutes?.first?.threadKey == "alpha-daily-digest", "a stale save without a thread key cannot erase the persisted key")

    // A newer save carrying a key wins over the stored one.
    var renamed = keyed
    renamed.threadKey = "alpha-renamed"
    try stores.state.save(automationDeliveryState(routes: [renamed]))
    let afterRename = try stores.state.load()
    try expect(afterRename.automationRoutes?.first?.threadKey == "alpha-renamed", "an incoming save with a thread key wins the merge")
}

// MARK: - Out-of-band adoption (Phase 5 Task 3)

/// An agent-created automation.toml with no route gets adopted mid-flight
/// (no helper restart): the same tick announces the new route once and
/// forwards its already-completed run — the reconcile writes through the
/// state box so the same-pass scan sees the route.
func testOutOfBandAutomationAdoptedAnnouncedAndForwardedSamePass() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = automationDeliveryState(routes: [])
    seeded.threads = []
    try stores.state.save(seeded)
    let sink = AutomationChannelSequencedSink(guidPrefix: "adopted-sent")
    let fixedNow = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AutomationChannelStagedSource(stages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AutomationChannelRecordingBackend(response: "unused", sessionIdToReturn: "sess-unused") },
        now: { fixedNow }
    )
    try await service.initialize()
    let routesAfterInit = try stores.state.load().automationRoutes
    try expect(routesAfterInit?.isEmpty != false, "no routes exist before the out-of-band automation appears")

    // The agent creates the automation out-of-band AFTER the helper started.
    let automationId = "evening-stock-check"
    let heartbeatThreadId = "019e93e4-8d75-7ad3-aef7-0d7610c25aaa"
    try writeAutomationChannelToml(paths: paths, automationId: automationId, name: "Evening Stock Check", targetThreadId: heartbeatThreadId)
    try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: heartbeatThreadId,
        turns: [(turnId: "turn-run-1", completedAt: "2026-07-05T11:30:00.000Z", message: "Stocks closed up.")]
    )

    _ = try await service.tick()
    let replies = sink.snapshot()
    try expect(
        replies.map(\.text) == [
            "Watching new automation 【Evening Stock Check】 — results will arrive here.",
            // v0.9.1: pinned automation deliveries are always tagged.
            "【evening-stock-check】 Stocks closed up."
        ],
        "the same tick announces the adopted route once and forwards its completed run (got \(replies.map(\.text)))"
    )
    try expect(replies.allSatisfy { $0.recipient == "+15206099095" }, "adoption routes to the primary trusted sender")
    let route = try expectAutomationRoute(stores, automationId: automationId)
    try expect(route.name == "Evening Stock Check", "the adopted route carries the automation's name")
    try expect(route.lastDeliveredSessionId == "\(heartbeatThreadId)#turn-run-1", "the same-pass forward advanced the delivery watermark")

    _ = try await service.tick()
    try expect(sink.snapshot().count == 2, "later ticks neither re-announce nor re-forward")
}

/// INACTIVE/PAUSED automations and bridge-smoke artifacts are never adopted.
func testInactivePausedAndSmokeAutomationsAreNotAdopted() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    try FileManager.default.createDirectory(at: paths.codexAutomationsDir, withIntermediateDirectories: true)
    func writeToml(id: String, name: String, status: String) throws {
        let dir = paths.codexAutomationsDir.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let toml = """
        version = 1
        id = "\(id)"
        name = "\(name)"
        status = "\(status)"
        """
        try Data((toml + "\n").utf8).write(to: dir.appendingPathComponent("automation.toml"), options: .atomic)
    }
    try writeToml(id: "paused-report", name: "Paused Report", status: "PAUSED")
    try writeToml(id: "inactive-report", name: "Inactive Report", status: "INACTIVE")
    try writeToml(id: "bridge-smoke-test-123", name: "Bridge Smoke Test", status: "ACTIVE")
    try writeToml(id: "live-report", name: "Live Report", status: "ACTIVE")
    try stores.state.save(automationDeliveryState(routes: []))

    let adopted = try adoptOutOfBandAutomationRoutes(
        automationsDir: paths.codexAutomationsDir,
        stores: stores,
        recipient: "+15550100",
        now: DateCodec.parse("2026-07-05T12:00:00.000Z")!
    )
    try expect(adopted.map(\.automationId) == ["live-report"], "only the ACTIVE non-smoke automation is adopted (got \(adopted.map(\.automationId)))")
    let routes = try stores.state.load().automationRoutes ?? []
    try expect(routes.map(\.automationId) == ["live-report"], "no route is persisted for paused/inactive/smoke automations")

    // A second reconcile adopts nothing new.
    let again = try adoptOutOfBandAutomationRoutes(
        automationsDir: paths.codexAutomationsDir,
        stores: stores,
        recipient: "+15550100",
        now: DateCodec.parse("2026-07-05T12:05:00.000Z")!
    )
    try expect(again.isEmpty, "an already-routed automation is not re-adopted")
}

// MARK: - Fixtures and fakes

func automationChannelRoute(automationId: String, name: String, recipient: String = "+15550100") -> CodexAutomationRoute {
    CodexAutomationRoute(
        automationId: automationId,
        name: name,
        recipient: recipient,
        service: "iMessage",
        createdFromGuid: nil,
        createdFromRowId: nil,
        createdAt: "2026-05-12T00:00:00.000Z"
    )
}

/// Writes an automation.toml in the Codex layout; a nil targetThreadId
/// models a legacy cron automation without a heartbeat thread.
func writeAutomationChannelToml(paths: RuntimePaths, automationId: String, name: String, targetThreadId: String?) throws {
    let dir = paths.codexAutomationsDir.appendingPathComponent(automationId)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var lines = [
        "version = 1",
        "id = \"\(automationId)\"",
        "kind = \"\(targetThreadId == nil ? "cron" : "heartbeat")\"",
        "name = \"\(name)\"",
        "status = \"ACTIVE\""
    ]
    if let targetThreadId {
        lines.append("target_thread_id = \"\(targetThreadId)\"")
    }
    try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: dir.appendingPathComponent("automation.toml"), options: .atomic)
}

func waitForAutomationChannelState(_ stores: RuntimeStores, timeout: TimeInterval = 10, condition: (BridgeState) -> Bool) async throws -> BridgeState {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let state = try stores.state.load()
        if condition(state) { return state }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw TestFailure(description: "Timed out waiting for automation channel state condition")
}

/// Returns one stage of messages per fetch so ticks can interleave the
/// digest delivery and the user's anchored reply.
final class AutomationChannelStagedSource: MessageSource {
    private var stages: [[MessageItem]]

    init(stages: [[MessageItem]]) {
        self.stages = stages
    }

    func initializeCursor(state: inout BridgeState) async throws {}

    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] {
        guard !stages.isEmpty else { return [] }
        return stages.removeFirst().filter { $0.rowId > afterRowId }
    }
}

/// Recording sink whose text sends return sequential delivery guids so
/// sent-message indexing is observable.
final class AutomationChannelSequencedSink: ReplySink, @unchecked Sendable {
    struct Reply: Equatable {
        var recipient: String
        var service: String
        var text: String
    }

    private let lock = NSLock()
    private let guidPrefix: String
    private var replies: [Reply] = []

    init(guidPrefix: String) {
        self.guidPrefix = guidPrefix
    }

    func snapshot() -> [Reply] {
        lock.lock()
        defer { lock.unlock() }
        return replies
    }

    private func record(_ reply: Reply) -> String {
        lock.lock()
        defer { lock.unlock() }
        replies.append(reply)
        return "\(guidPrefix)-\(replies.count)"
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        let guid = record(Reply(recipient: recipient, service: service, text: text))
        return OutboundDeliveryEvidence(transport: "test", detail: "recorded automation channel reply", dbGuid: guid)
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        throw OutboundDeliveryFailure(message: "unexpected attachment send in automation channel test")
    }
}

final class AutomationChannelRecordingBackend: CodexBackend, @unchecked Sendable {
    struct Invocation {
        var sessionId: String?
        var promptText: String
    }

    private let lock = NSLock()
    private var invocations: [Invocation] = []
    private let response: String
    private let sessionIdToReturn: String

    init(response: String, sessionIdToReturn: String) {
        self.response = response
        self.sessionIdToReturn = sessionIdToReturn
    }

    func invocationsSnapshot() -> [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return invocations
    }

    private func record(_ invocation: Invocation) {
        lock.lock()
        invocations.append(invocation)
        lock.unlock()
    }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        record(Invocation(sessionId: sessionId, promptText: request.promptText))
        return CodexResponse(text: response, sessionId: sessionIdToReturn, stdout: "", stderr: "", args: [], outputPath: "")
    }
}

// MARK: - Staleness alarm (Task 2)

/// The staleness warning fires exactly once per episode: the second pass
/// sees the persisted staleWarnedAt stamp and stays silent.
func testStaleAutomationWarningFiresOnceAndOnlyOnce() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var route = automationChannelRoute(automationId: "morning-news-and-weather-digest", name: "Morning News and Weather Digest")
    route.lastDeliveredSessionId = "019e0000-0000-7000-8000-000000000001"
    route.lastDeliveredAt = "2026-07-01T00:00:00.000Z"
    try stores.state.save(automationDeliveryState(routes: [route]))
    let now = DateCodec.parse("2026-07-03T00:00:00.000Z")!
    let staleAfterMs = 36 * 60 * 60 * 1_000

    var warnings: [String] = []
    let first = try await warnStaleAutomationRoutesOnce(stores: stores, staleAfterMs: staleAfterMs, now: now) { _, text in
        warnings.append(text)
    }
    try expect(first == 1, "a route 48h past its last run warns once")
    try expect(
        warnings == ["⚠️ 【Morning News and Weather Digest】 hasn't produced a run since 2d ago. Check /codex automations or the Codex app."],
        "the warning text names the route and the plain-words age"
    )
    let warned = try expectAutomationRoute(stores, automationId: "morning-news-and-weather-digest")
    try expect(warned.staleWarnedAt == DateCodec.iso(now), "the warning stamp is persisted")

    let second = try await warnStaleAutomationRoutesOnce(stores: stores, staleAfterMs: staleAfterMs, now: now.addingTimeInterval(3_600)) { _, text in
        warnings.append(text)
    }
    try expect(second == 0 && warnings.count == 1, "the warning does not repeat while the episode is open")
}

/// A successful delivery clears staleWarnedAt inside the delivery mutation
/// (and the clear survives the concurrent-save merge), re-arming the alarm
/// for the next episode.
func testDeliveryClearsStaleWarningAndReArms() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    let automationId = "morning-news-and-weather-digest"
    let heartbeatThreadId = "019e93e4-8d75-7ad3-aef7-0d7610c25fdf"
    var route = automationChannelRoute(automationId: automationId, name: "Morning News and Weather Digest")
    route.lastDeliveredSessionId = "019e0000-0000-7000-8000-000000000001"
    route.lastDeliveredAt = "2026-07-01T00:00:00.000Z"
    route.staleWarnedAt = "2026-07-03T00:00:00.000Z"
    var seeded = automationDeliveryState(routes: [route])
    seeded.threads = []
    try stores.state.save(seeded)
    try writeAutomationChannelToml(paths: paths, automationId: automationId, name: "Morning News and Weather Digest", targetThreadId: heartbeatThreadId)
    try writeAutomationHeartbeatThreadFixture(
        paths: paths,
        automationId: automationId,
        sessionId: heartbeatThreadId,
        turns: [(turnId: "turn-recovered", completedAt: "2026-07-03T06:00:00.000Z", message: "Recovered digest.")]
    )

    let result = try await forwardCompletedAutomationRunsOnce(
        paths: paths,
        stores: stores,
        replySink: AutomationDeliveryRecordingSink(),
        now: DateCodec.parse("2026-07-03T06:00:10.000Z")!,
        maximumFilesToRead: 10
    )
    try expect(result.forwardedCount == 1, "the recovered run forwards")
    let delivered = try expectAutomationRoute(stores, automationId: automationId)
    try expect(delivered.staleWarnedAt == nil, "a successful delivery clears the warning stamp through the save merge")

    // 42h after the recovered run the route goes stale again and re-warns.
    var warnings: [String] = []
    let rewarned = try await warnStaleAutomationRoutesOnce(
        stores: stores,
        staleAfterMs: 36 * 60 * 60 * 1_000,
        now: DateCodec.parse("2026-07-05T00:00:00.000Z")!
    ) { _, text in
        warnings.append(text)
    }
    try expect(rewarned == 1, "the alarm re-arms after a delivery and fires for the next episode")
    try expect(warnings.first?.contains("since 1d ago") == true, "the re-warn measures from the recovered delivery")
}

/// Routes that never delivered measure staleness from createdAt; a recently
/// created route stays quiet.
func testNeverDeliveredRouteMeasuresStalenessFromCreatedAt() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var old = automationChannelRoute(automationId: "old-never-delivered", name: "Old Never Delivered")
    old.createdAt = "2026-05-12T00:00:00.000Z"
    var fresh = automationChannelRoute(automationId: "fresh-never-delivered", name: "Fresh Never Delivered")
    fresh.createdAt = "2026-05-13T23:00:00.000Z"
    try stores.state.save(automationDeliveryState(routes: [old, fresh]))

    var warnings: [(automationId: String, text: String)] = []
    let warned = try await warnStaleAutomationRoutesOnce(
        stores: stores,
        staleAfterMs: 36 * 60 * 60 * 1_000,
        now: DateCodec.parse("2026-05-14T00:00:00.000Z")!
    ) { route, text in
        warnings.append((route.automationId, text))
    }
    try expect(warned == 1, "only the route past the threshold warns")
    try expect(warnings.first?.automationId == "old-never-delivered", "the never-delivered route measures from createdAt")
    try expect(warnings.first?.text.contains("since 2d ago") == true, "the age is measured from creation")
    let freshRoute = try expectAutomationRoute(stores, automationId: "fresh-never-delivered")
    try expect(freshRoute.staleWarnedAt == nil, "a recently created route is not warned")
}

/// Through the bridge tick, the warning is sent once via the recording path,
/// indexed under the route's thread with kind .automation, and not repeated
/// on later ticks.
func testTickSendsStaleWarningThroughRecordingPath() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var route = automationChannelRoute(automationId: "morning-news-and-weather-digest", name: "Morning News and Weather Digest", recipient: "+15206099095")
    route.lastDeliveredSessionId = "019e0000-0000-7000-8000-000000000001"
    route.lastDeliveredAt = "2026-07-01T12:00:00.000Z"
    route.threadKey = "morning-news-and-weather-digest"
    var seeded = automationDeliveryState(routes: [route])
    seeded.threads = []
    seeded.upsertThread(BridgeThread(
        key: "morning-news-and-weather-digest",
        displayName: "morning-news-and-weather-digest",
        recipient: "+15206099095",
        service: "iMessage",
        createdAt: "2026-06-01T00:00:00.000Z",
        lastActivityAt: "2026-07-01T12:00:00.000Z",
        pinned: true
    ))
    try stores.state.save(seeded)
    let sink = AutomationChannelSequencedSink(guidPrefix: "warning-sent")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AutomationChannelStagedSource(stages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AutomationChannelRecordingBackend(response: "unused", sessionIdToReturn: "sess-unused") },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    _ = try await service.tick()

    let replies = sink.snapshot()
    try expect(
        replies.map(\.text) == ["⚠️ 【Morning News and Weather Digest】 hasn't produced a run since 2d ago. Check /codex automations or the Codex app."],
        "the tick sends exactly one staleness warning"
    )
    try expect(replies.first?.recipient == "+15206099095", "the warning goes to the route's recipient")
    let state = try stores.state.load()
    try expect(state.threadKey(forSentGuid: "warning-sent-1") == "morning-news-and-weather-digest", "the warning is anchored to the route's thread")
    let ref = state.sentMessageIndex?.first { $0.guid == "warning-sent-1" }
    try expect(ref?.messageKind == .automation, "the warning send is indexed with kind automation")
    try expect(state.automationRoutes?.first?.staleWarnedAt == DateCodec.iso(fixedNow), "the tick stamps staleWarnedAt")
}

/// /status appends the automation summary when routes exist and /codex
/// automations marks stale routes with a warning and plain-words age.
func testStatusAndAutomationsSurfaceStaleRoutes() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var stale = automationChannelRoute(automationId: "morning-news-and-weather-digest", name: "Morning News and Weather Digest", recipient: "+15206099095")
    stale.lastDeliveredSessionId = "019e0000-0000-7000-8000-000000000001"
    stale.lastDeliveredAt = "2026-07-01T12:00:00.000Z"
    var fresh = automationChannelRoute(automationId: "evening-summary", name: "Evening Summary", recipient: "+15206099095")
    fresh.lastDeliveredSessionId = "019e0000-0000-7000-8000-000000000002"
    fresh.lastDeliveredAt = "2026-07-03T11:00:00.000Z"
    try stores.state.save(automationDeliveryState(routes: [stale, fresh]))
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AutomationChannelStagedSource(stages: []) },
        makeReplySink: { _ in AutomationChannelSequencedSink(guidPrefix: "unused") },
        makeCodex: { _ in AutomationChannelRecordingBackend(response: "unused", sessionIdToReturn: "sess-unused") },
        now: { fixedNow }
    )
    try await service.initialize()

    let status = service.runLocalCommand("/status")
    try expect(status.contains("Automations: 2 routes (1 stale)"), "/status appends the automation route summary with the stale count")

    let automations = service.runLocalCommand("/codex automations")
    try expect(
        automations.contains("- Morning News and Weather Digest (morning-news-and-weather-digest) -> +15206099095 via iMessage; last delivered: 2026-07-01T12:00:00.000Z ⚠️ stale — no run since 2d ago"),
        "/codex automations marks the stale route with a warning and plain-words age"
    )
    try expect(
        automations.contains("- Evening Summary (evening-summary) -> +15206099095 via iMessage; last delivered: 2026-07-03T11:00:00.000Z\n") ||
            automations.hasSuffix("- Evening Summary (evening-summary) -> +15206099095 via iMessage; last delivered: 2026-07-03T11:00:00.000Z"),
        "a fresh route keeps its unmarked line"
    )
    try expect(!automations.contains("Evening Summary (evening-summary) -> +15206099095 via iMessage; last delivered: 2026-07-03T11:00:00.000Z ⚠️"), "the fresh route is not marked stale")
}

/// The config knob validates like the other interval fields and defaults to
/// 36 hours.
func testAutomationStaleAfterMsConfigValidation() throws {
    let paths = automationDeliveryTestPaths()
    var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
    try validateConfig(config)
    try expect(config.effectiveAutomationStaleAfterMs == 36 * 60 * 60 * 1_000, "the effective staleness threshold defaults to 36 hours")

    config.automationStaleAfterMs = 5 * 60 * 1_000
    try validateConfig(config)
    try expect(config.effectiveAutomationStaleAfterMs == 5 * 60 * 1_000, "an explicit threshold overrides the default")

    for invalid in [0, -1] {
        config.automationStaleAfterMs = invalid
        var rejected = false
        do {
            try validateConfig(config)
        } catch {
            rejected = true
        }
        try expect(rejected, "automationStaleAfterMs \(invalid) is rejected as non-positive")
    }
}
