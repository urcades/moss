import BridgeCore
import Foundation

func runBridgeServiceLifecycleTests() async throws {
    try testShouldWarnEmptyTrustedSendersDecision()
    try await testInitializeWithEmptyTrustedSendersWarnsWithoutThrowing()
    try testNextPollIntervalMsDisabledFlagAndPendingWorkPinToBase()
    try testNextPollIntervalMsThresholdGrowthCapAndReset()
    try testPrunedStreamPublishLedgerCases()
    try await testTickWithoutMessagesReportsNoMeaningfulWork()
    try await testTickWithQueuedLocalCommandReportsWork()
    try await testTickPrunesExpiredTerminalLedgerEntries()
}

func testShouldWarnEmptyTrustedSendersDecision() throws {
    let paths = lifecycleTestPaths()
    var config = defaultBridgeConfig(paths: paths)
    try expect(shouldWarnEmptyTrustedSenders(config: config), "default config without senders warns")
    config.allowedSender = "+15551234567"
    config.trustedSenders = nil
    try expect(!shouldWarnEmptyTrustedSenders(config: config), "allowed sender fallback suppresses the warning")
    config.allowedSender = ""
    config.trustedSenders = ["+15551234567"]
    try expect(!shouldWarnEmptyTrustedSenders(config: config), "explicit trusted sender suppresses the warning")
    config.trustedSenders = ["   "]
    try expect(shouldWarnEmptyTrustedSenders(config: config), "whitespace-only trusted senders still warn")
    try expect(emptyTrustedSendersWarningText.contains("No trusted senders configured"), "warning text names the missing configuration")
}

func testInitializeWithEmptyTrustedSendersWarnsWithoutThrowing() async throws {
    let paths = lifecycleTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    let defaultConfig = try stores.config.ensureExists()
    try expect(defaultConfig.effectiveTrustedSenders.isEmpty, "default test config has no trusted senders")
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in LifecycleQueueMessageSource(messages: []) },
        makeReplySink: { _ in LifecycleCapturingReplySink() },
        makeCodex: { _ in LifecycleFixedCodexBackend(response: "unused") }
    )
    // Must not throw even though no trusted sender is configured.
    try await service.initialize()
    let logURL = paths.logsDir.appendingPathComponent("swift-helper.log")
    let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    try expect(log.contains(emptyTrustedSendersWarningText), "initialize logs the empty trusted senders warning")
}

func testNextPollIntervalMsDisabledFlagAndPendingWorkPinToBase() throws {
    let paths = lifecycleTestPaths()
    var config = defaultBridgeConfig(paths: paths)
    config.pollIntervalMs = 2_000
    config.pollIdleMaxIntervalMs = 10_000

    var disabled = config
    disabled.pollIdleBackoffEnabled = false
    try expect(
        nextPollIntervalMs(currentMs: 9_000, idleTicks: 100, config: disabled, hasPendingWork: false) == 2_000,
        "disabled backoff pins the interval to pollIntervalMs"
    )
    try expect(
        nextPollIntervalMs(currentMs: 9_000, idleTicks: 100, config: config, hasPendingWork: true) == 2_000,
        "pending work pins the interval to pollIntervalMs"
    )
}

func testNextPollIntervalMsThresholdGrowthCapAndReset() throws {
    let paths = lifecycleTestPaths()
    var config = defaultBridgeConfig(paths: paths)
    config.pollIntervalMs = 2_000
    config.pollIdleMaxIntervalMs = 10_000
    let base = config.pollIntervalMs

    try expect(nextPollIntervalMs(currentMs: base, idleTicks: 0, config: config, hasPendingWork: false) == base, "zero idle ticks stays at pollIntervalMs")
    try expect(nextPollIntervalMs(currentMs: base, idleTicks: 15, config: config, hasPendingWork: false) == base, "below-threshold idle ticks stay at pollIntervalMs")
    try expect(nextPollIntervalMs(currentMs: base, idleTicks: 30, config: config, hasPendingWork: false) == base, "threshold idle ticks stay at pollIntervalMs")
    try expect(nextPollIntervalMs(currentMs: base, idleTicks: 31, config: config, hasPendingWork: false) == 3_000, "first idle tick beyond threshold grows 1.5x from pollIntervalMs")
    try expect(nextPollIntervalMs(currentMs: 3_000, idleTicks: 32, config: config, hasPendingWork: false) == 4_500, "each idle tick beyond threshold grows 1.5x")
    try expect(nextPollIntervalMs(currentMs: 4_500, idleTicks: 33, config: config, hasPendingWork: false) == 6_750, "growth keeps compounding while idle")
    try expect(nextPollIntervalMs(currentMs: 6_750, idleTicks: 34, config: config, hasPendingWork: false) == 10_000, "growth is capped at pollIdleMaxIntervalMs")
    try expect(nextPollIntervalMs(currentMs: 10_000, idleTicks: 35, config: config, hasPendingWork: false) == 10_000, "interval holds at the cap while idle")

    // Monotonic growth across a sustained idle streak, always within [base, cap].
    var current = base
    var previous = base
    for idleTicks in 1...60 {
        current = nextPollIntervalMs(currentMs: current, idleTicks: idleTicks, config: config, hasPendingWork: false)
        try expect(current >= previous || current == base, "idle interval never shrinks while the streak continues")
        try expect(current >= base, "idle interval never drops below pollIntervalMs")
        try expect(current <= config.effectivePollIdleMaxIntervalMs, "idle interval never exceeds the cap")
        previous = current
    }
    try expect(current == config.effectivePollIdleMaxIntervalMs, "a sustained idle streak reaches the cap")

    // Never below base, even for a bogus low current interval.
    try expect(nextPollIntervalMs(currentMs: 1, idleTicks: 40, config: config, hasPendingWork: false) >= base, "a low current interval snaps back to at least pollIntervalMs")

    // Reset semantics: work resets the streak, so the next interval is base again.
    try expect(nextPollIntervalMs(currentMs: 10_000, idleTicks: 0, config: config, hasPendingWork: false) == base, "a reset idle counter returns to pollIntervalMs")
    try expect(nextPollIntervalMs(currentMs: 10_000, idleTicks: 50, config: config, hasPendingWork: true) == base, "pending work returns to pollIntervalMs even mid-streak")
}

func testPrunedStreamPublishLedgerCases() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let eightDaysAgo = DateCodec.iso(now.addingTimeInterval(-8 * 24 * 60 * 60))
    let sevenDaysAgo = DateCodec.iso(now.addingTimeInterval(-7 * 24 * 60 * 60))
    let oneDayAgo = DateCodec.iso(now.addingTimeInterval(-24 * 60 * 60))
    let ledger: [String: StreamPublishRecord] = [
        "old-succeeded": lifecycleStreamPublishRecord(guid: "old-succeeded", status: StreamPublishStatus.succeeded, receivedAt: eightDaysAgo, finishedAt: eightDaysAgo),
        "old-failed": lifecycleStreamPublishRecord(guid: "old-failed", status: StreamPublishStatus.failed, receivedAt: eightDaysAgo, finishedAt: eightDaysAgo),
        "old-claimed": lifecycleStreamPublishRecord(guid: "old-claimed", status: StreamPublishStatus.claimed, receivedAt: eightDaysAgo, finishedAt: nil),
        "old-waiting": lifecycleStreamPublishRecord(guid: "old-waiting", status: StreamPublishStatus.waitingMedia, receivedAt: eightDaysAgo, finishedAt: nil),
        "old-running": lifecycleStreamPublishRecord(guid: "old-running", status: StreamPublishStatus.running, receivedAt: eightDaysAgo, finishedAt: nil),
        "recent-succeeded": lifecycleStreamPublishRecord(guid: "recent-succeeded", status: StreamPublishStatus.succeeded, receivedAt: oneDayAgo, finishedAt: oneDayAgo),
        "boundary-succeeded": lifecycleStreamPublishRecord(guid: "boundary-succeeded", status: StreamPublishStatus.succeeded, receivedAt: sevenDaysAgo, finishedAt: sevenDaysAgo),
        "unparsable-terminal": lifecycleStreamPublishRecord(guid: "unparsable-terminal", status: StreamPublishStatus.failed, receivedAt: "not-a-date", finishedAt: nil)
    ]
    let pruned = prunedStreamPublishLedger(ledger, now: now)
    try expect(pruned["old-succeeded"] == nil, "old succeeded ledger record is pruned")
    try expect(pruned["old-failed"] == nil, "old failed ledger record is pruned")
    try expect(pruned["old-claimed"] != nil, "old claimed (non-terminal) ledger record is kept")
    try expect(pruned["old-waiting"] != nil, "old waiting-media (non-terminal) ledger record is kept")
    try expect(pruned["old-running"] != nil, "old running (non-terminal) ledger record is kept")
    try expect(pruned["recent-succeeded"] != nil, "recent terminal ledger record is kept")
    try expect(pruned["boundary-succeeded"] != nil, "terminal ledger record exactly at the TTL boundary is kept")
    try expect(pruned["unparsable-terminal"] != nil, "terminal ledger record without a parsable timestamp is kept")
    // Terminal record older than the TTL by only its receivedAt fallback is pruned too.
    let fallbackOnly = [
        "old-no-finish": lifecycleStreamPublishRecord(guid: "old-no-finish", status: StreamPublishStatus.failed, receivedAt: eightDaysAgo, finishedAt: nil)
    ]
    try expect(prunedStreamPublishLedger(fallbackOnly, now: now)["old-no-finish"] == nil, "terminal ledger record falls back to receivedAt for the TTL check")
}

func testTickWithoutMessagesReportsNoMeaningfulWork() async throws {
    let paths = lifecycleTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15551230000"
    try stores.config.save(config)
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in LifecycleQueueMessageSource(messages: []) },
        makeReplySink: { _ in LifecycleCapturingReplySink() },
        makeCodex: { _ in LifecycleFixedCodexBackend(response: "unused") }
    )
    try await service.initialize()
    let didWork = try await service.tick()
    try expect(!didWork, "tick with no messages reports no meaningful work")
}

func testTickWithQueuedLocalCommandReportsWork() async throws {
    let paths = lifecycleTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15551230000"
    try stores.config.save(config)
    let source = LifecycleQueueMessageSource(messages: [
        MessageItem(rowId: 1, guid: "guid-1", text: "/status", handleId: "+15551230000", service: "iMessage", receivedAt: "2026-07-03T00:00:00.000Z", attachments: [])
    ])
    let sink = LifecycleCapturingReplySink()
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in LifecycleFixedCodexBackend(response: "unused") }
    )
    try await service.initialize()
    let didWork = try await service.tick()
    try expect(didWork, "tick with a queued local command reports meaningful work")
    try expect(sink.repliesSnapshot().contains { $0.contains("Messages Codex Bridge status:") }, "queued /status command produced a reply")
    let secondTick = try await service.tick()
    try expect(!secondTick, "tick after the command drains returns to idle")
}

func testTickPrunesExpiredTerminalLedgerEntries() async throws {
    let paths = lifecycleTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15551230000"
    try stores.config.save(config)
    let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
    let eightDaysAgo = DateCodec.iso(fixedNow.addingTimeInterval(-8 * 24 * 60 * 60))
    let oneDayAgo = DateCodec.iso(fixedNow.addingTimeInterval(-24 * 60 * 60))
    var seeded = defaultBridgeState()
    seeded.streamPublishLedger = [
        "old-terminal": lifecycleStreamPublishRecord(guid: "old-terminal", status: StreamPublishStatus.succeeded, receivedAt: eightDaysAgo, finishedAt: eightDaysAgo),
        "old-claimed": lifecycleStreamPublishRecord(guid: "old-claimed", status: StreamPublishStatus.claimed, receivedAt: eightDaysAgo, finishedAt: nil),
        "recent-terminal": lifecycleStreamPublishRecord(guid: "recent-terminal", status: StreamPublishStatus.succeeded, receivedAt: oneDayAgo, finishedAt: oneDayAgo)
    ]
    try stores.state.save(seeded)
    let source = LifecycleQueueMessageSource(messages: [])
    let sink = LifecycleCapturingReplySink()
    let publisher = LifecycleCapturingStreamPublisher()
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in LifecycleFixedCodexBackend(response: "unused") },
        streamPublisher: publisher.run,
        resolveStreamPublisherNPM: { .success("/usr/local/bin/npm") },
        now: { fixedNow }
    )
    try await service.initialize()
    // First tick prunes the expired terminal record from the ledger.
    _ = try await service.tick()
    // A pruned guid can be claimed again; kept guids still deduplicate. (The on-disk
    // state file merge unions ledgers, so pruning is observed through claim behavior.)
    source.append(MessageItem(rowId: 11, guid: "old-terminal", text: "🎡 replay old terminal", handleId: "+15551230000", service: "iMessage", receivedAt: DateCodec.iso(fixedNow), attachments: []))
    source.append(MessageItem(rowId: 12, guid: "old-claimed", text: "🎡 replay old claimed", handleId: "+15551230000", service: "iMessage", receivedAt: DateCodec.iso(fixedNow), attachments: []))
    source.append(MessageItem(rowId: 13, guid: "recent-terminal", text: "🎡 replay recent terminal", handleId: "+15551230000", service: "iMessage", receivedAt: DateCodec.iso(fixedNow), attachments: []))
    _ = try await service.tick()
    let invocations = publisher.invocationsSnapshot()
    try expect(invocations.count == 1, "only the pruned old terminal entry republishes")
    try expect(invocations.first?.eventJsonPath.contains("old-terminal") == true, "the republished event belongs to the pruned old terminal guid")
    try expect(sink.repliesSnapshot().contains { $0.hasPrefix("Published:") }, "the republished stream publish replied with a publish confirmation")
}

private func lifecycleTestPaths() -> RuntimePaths {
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

private func lifecycleStreamPublishRecord(guid: String, status: String, receivedAt: String, finishedAt: String?) -> StreamPublishRecord {
    StreamPublishRecord(
        rowId: 1,
        guid: guid,
        receivedAt: receivedAt,
        rawTextHash: "hash-\(guid)",
        attachmentIds: [],
        eventJsonPath: nil,
        resultJsonPath: nil,
        status: status,
        startedAt: nil,
        finishedAt: finishedAt,
        exitCode: nil,
        stdoutTail: nil,
        stderrTail: nil,
        publicUrl: nil,
        commitHash: nil,
        failureReason: nil,
        rawText: "stream: \(guid)",
        sender: "+15551230000",
        service: "iMessage",
        mediaWaitExpiresAt: nil,
        eventId: guid
    )
}

private final class LifecycleQueueMessageSource: MessageSource {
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

private final class LifecycleCapturingStreamPublisher: @unchecked Sendable {
    private let lock = NSLock()
    private var invocations: [StreamPublishInvocation] = []

    func invocationsSnapshot() -> [StreamPublishInvocation] {
        lock.lock()
        defer { lock.unlock() }
        return invocations
    }

    private func record(_ invocation: StreamPublishInvocation) {
        lock.lock()
        invocations.append(invocation)
        lock.unlock()
    }

    @Sendable func run(_ invocation: StreamPublishInvocation) async -> StreamPublishProcessResult {
        record(invocation)
        let json = #"{"success":true,"phase":"verify","publicUrl":"https://example.invalid/republished","commitHash":"1234567"}"#
        try? Data(json.utf8).write(to: URL(fileURLWithPath: invocation.resultJsonPath))
        return StreamPublishProcessResult(stdout: "", stderr: "", exitCode: 0)
    }
}

private final class LifecycleCapturingReplySink: ReplySink, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String] = []

    func repliesSnapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return replies
    }

    private func record(_ text: String) {
        lock.lock()
        replies.append(text)
        lock.unlock()
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        record(text)
        return OutboundDeliveryEvidence(transport: "test", detail: "captured text reply")
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        record("attachment:\(filePath)")
        return OutboundDeliveryEvidence(transport: "test", detail: "captured attachment")
    }
}

private final class LifecycleFixedCodexBackend: CodexBackend {
    private let response: String

    init(response: String) {
        self.response = response
    }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        CodexResponse(text: response, sessionId: "thread-lifecycle", stdout: "", stderr: "", args: [], outputPath: "")
    }
}
