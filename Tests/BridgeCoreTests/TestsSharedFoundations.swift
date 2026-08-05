@testable import BridgeCore
import Foundation

func runSharedFoundationsTests() throws {
    try expect(sqlQuotedLiteral("it's") == "'it''s'", "sqlQuotedLiteral escapes embedded quotes")
    try expect(sqlQuotedLiteral("plain") == "'plain'", "sqlQuotedLiteral wraps plain values")

    let parsed = parseJSONObjectLine(" {\"method\":\"turn/started\",\"id\":3} \n")
    try expect(parsed?["method"] as? String == "turn/started", "parseJSONObjectLine reads method")
    try expect(parseJSONObjectLine("not json") == nil, "parseJSONObjectLine rejects non-JSON")
    try expect(parseJSONObjectLine("") == nil, "parseJSONObjectLine rejects empty lines")
    try expect(parseJSONObjectLine("[1,2]") == nil, "parseJSONObjectLine rejects non-object JSON")

    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("MessagesCodexBridgeTests")
        .appendingPathComponent(UUID().uuidString)
    let paths = RuntimePaths.current(
        projectRoot: root,
        environment: [
            "MESSAGES_LLM_BRIDGE_HOME": root.appendingPathComponent("app-support").path,
            "MESSAGES_LLM_BRIDGE_LOG_DIR": root.appendingPathComponent("logs").path,
            "MESSAGES_LLM_BRIDGE_LAUNCH_AGENTS_DIR": root.appendingPathComponent("launch-agents").path,
            "CODEX_HOME": root.appendingPathComponent(".codex").path
        ]
    )
    var config = defaultBridgeConfig(paths: paths)
    try expect(config.codex.effectiveSandboxPolicy == "danger-full-access", "sandbox policy defaults to danger-full-access")
    try expect(config.codex.effectiveApprovalPolicy == "never", "approval policy defaults to never")
    try expect(config.codex.rpcTimeoutMs == nil, "rpc timeout is unset by default so requests follow the turn timeout")
    try expect(config.effectivePollIdleBackoffEnabled, "poll idle backoff defaults to enabled")
    try expect(config.effectivePollIdleMaxIntervalMs == 10_000, "poll idle max interval defaults to 10s")
    try validateConfig(config)

    config.codex.sandboxPolicy = "workspace-write"
    try validateConfig(config)
    config.codex.sandboxPolicy = "danger full access"
    try expect((try? validateConfig(config)) == nil, "invalid sandbox policy is rejected")
    config.codex.sandboxPolicy = nil

    config.codex.approvalPolicy = "sometimes"
    try expect((try? validateConfig(config)) == nil, "invalid approval policy is rejected")
    config.codex.approvalPolicy = nil

    config.pollIdleMaxIntervalMs = config.pollIntervalMs - 1
    try expect((try? validateConfig(config)) == nil, "explicit pollIdleMaxIntervalMs below pollIntervalMs is rejected")
    config.pollIdleMaxIntervalMs = nil

    config.pollIntervalMs = 15_000
    try validateConfig(config)
    config.pollIntervalMs = BridgeConstants.defaultPollIntervalMs

    try expect(!BridgeVersion.current.isEmpty, "bridge version constant is set")

    try testNotesToSelfPrefixClassification()
    try testConcurrentSaveMergeDoesNotResurrectPrunedLedgerEntries()
}

func testNotesToSelfPrefixClassification() throws {
    func batch(_ texts: [String]) -> PendingBatch {
        PendingBatch(
            handleId: "+15206099095",
            service: "iMessage",
            startedAt: "2026-07-17T12:00:00.000Z",
            deadlineAt: "2026-07-17T12:00:01.000Z",
            items: texts.enumerated().map { index, text in
                MessageItem.forTesting(rowId: Int64(index + 1), guid: "note-\(index)", text: text)
            }
        )
    }

    try expect(isNotesToSelfBatch(batch(["Note to self: bog pattern library"])), "singular prefix routes")
    try expect(isNotesToSelfBatch(batch(["Notes to self: bogkits"])), "plural prefix routes")
    try expect(isNotesToSelfBatch(batch(["nOtE tO SeLf: bog box"])), "prefix matching is case-insensitive")
    try expect(isNotesToSelfBatch(batch(["  \n Note to self: preserve leading whitespace"])), "leading whitespace is accepted")
    try expect(isNotesToSelfBatch(batch(["", "Notes to self: first textual item"])), "the first non-empty textual item controls routing")
    try expect(!isNotesToSelfBatch(batch(["I wrote a Note to self: later in this message"])), "mid-message phrase does not route")
    try expect(!isNotesToSelfBatch(batch(["Notebook to self: near match"])), "near-match does not route")
    try expect(!isNotesToSelfBatch(batch(["Note to self without a colon"])), "the colon is required")
    try expect(!isNotesToSelfBatch(batch(["", " \n "])), "an empty textual batch does not route")
}

private func ledgerRecord(guid: String, status: String, finishedAt: String?) -> StreamPublishRecord {
    StreamPublishRecord(
        rowId: 1,
        guid: guid,
        receivedAt: "2026-01-01T00:00:00.000Z",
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
        failureReason: nil
    )
}

func testConcurrentSaveMergeDoesNotResurrectPrunedLedgerEntries() throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("MessagesCodexBridgeTests")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = JSONFileStore<BridgeState>(url: root.appendingPathComponent("state.json")) {
        BridgeState(lastProcessedGuid: nil, lastProcessedRowId: 0, pendingBatch: nil, activeJob: nil, codexSession: CodexSessionState())
    }

    let oldFinished = DateCodec.iso(Date().addingTimeInterval(-30 * 24 * 3600))
    let recentFinished = DateCodec.iso(Date().addingTimeInterval(-3600))
    var state = try store.load()
    state.streamPublishLedger = [
        "old-guid": ledgerRecord(guid: "old-guid", status: StreamPublishStatus.succeeded, finishedAt: oldFinished),
        "recent-guid": ledgerRecord(guid: "recent-guid", status: StreamPublishStatus.succeeded, finishedAt: recentFinished)
    ]
    try store.save(state)

    var pruned = try store.load()
    pruned.streamPublishLedger = prunedStreamPublishLedger(pruned.streamPublishLedger ?? [:], now: Date())
    try expect(pruned.streamPublishLedger?["old-guid"] == nil, "in-memory pruning drops the old terminal entry")
    try store.save(pruned)

    let reloaded = try store.load()
    try expect(reloaded.streamPublishLedger?["old-guid"] == nil, "pruned terminal entry stays pruned on disk after merge")
    try expect(reloaded.streamPublishLedger?["recent-guid"] != nil, "recent terminal entry survives the merge")
}
