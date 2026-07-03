import BridgeCore
import Foundation

func runAggregatorServiceTests() async throws {
    try await testMessageSourceReadsReplyAndTapbackColumns()
    try testReplayPlanExcludesTapbackRows()
    try await testTextDeliveryEvidenceCapturesGuid()
    try await testAttachmentDeliveryEvidenceCapturesGuid()
    try await testSendReplyRecordingIndexesSentGuidByThread()
    try testPendingBatchesKeyedByThread()
    try testLegacyPendingBatchFoldsIntoKeyedBatches()
    try testAppendAfterDeadlineFinalizesAndReopens()
    try testLegacyFoldParsesTimestampsForMergeDecisions()
}

func testPendingBatchesKeyedByThread() throws {
    var state = defaultBridgeState()
    let base = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let m1 = MessageItem.forTesting(rowId: 1, guid: "g1", text: "anchored msg")
    let m2 = MessageItem.forTesting(rowId: 2, guid: "g2", text: "unrouted msg")
    var finalized = state.appendPendingBatchMessage(m1, threadKey: "blog", batchWindowMs: 11_000, messageDate: base)
    try expect(finalized == nil, "first message opens a batch")
    finalized = state.appendPendingBatchMessage(m2, threadKey: nil, batchWindowMs: 11_000, messageDate: base)
    try expect(finalized == nil, "different destination opens a second batch, does not finalize the first")
    try expect(state.pendingBatches?.count == 2, "two concurrent destination batches")
    let expired = state.finalizeExpiredPendingBatches(now: base.addingTimeInterval(12))
    try expect(expired.count == 2, "past-deadline batches finalize")
    try expect(state.pendingBatches?.isEmpty != false, "finalized batches leave the pending set")
}

func testLegacyPendingBatchFoldsIntoKeyedBatches() throws {
    var state = defaultBridgeState()
    let base = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let legacyItem = MessageItem.forTesting(rowId: 5, guid: "legacy-5", text: "old message")
    state.pendingBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:59:50.000Z", deadlineAt: "2026-07-03T12:00:01.000Z",
        items: [legacyItem]
    )
    let m = MessageItem.forTesting(rowId: 6, guid: "g6", text: "new message")
    _ = state.appendPendingBatchMessage(m, threadKey: nil, batchWindowMs: 11_000, messageDate: base)
    try expect(state.pendingBatch == nil, "legacy singular batch is folded on first touch")
    try expect(state.pendingBatches?.count == 1, "legacy batch and new message share the unrouted destination batch")
    try expect(state.pendingBatches?.first?.items.map(\.guid) == ["legacy-5", "g6"], "legacy items precede new ones")
}

func testMessageSourceReadsReplyAndTapbackColumns() async throws {
    let paths = testPaths()
    let db = try makeSmokeMessagesDb(paths: paths)

    try runSQLite(db, """
    INSERT INTO handle (ROWID, id, service)
    VALUES (1, '+15206099095', 'iMessage');
    INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id)
    VALUES (10, 'guid-10', 'plain message', 0, 1000000009, 'iMessage', 1);
    INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id, thread_originator_guid)
    VALUES (11, 'guid-11', 'continue with the sticky header', 0, 1000000010, 'iMessage', 1, 'bridge-sent-1');
    INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id, associated_message_guid, associated_message_type)
    VALUES (12, 'guid-12', '', 0, 1000000011, 'iMessage', 1, 'p:0/bridge-sent-1', 2001);
    INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id, associated_message_type)
    VALUES (13, 'guid-13', 'normal message with explicit zero type', 0, 1000000012, 'iMessage', 1, 0);
    """)

    let source = SQLiteMessageSource(dbPath: db.path, trustedSenders: ["+15206099095"])
    let messages = try await source.fetchNewMessages(afterRowId: 0)

    try expect(messages.count == 4, "plain, reply, tapback, and zero-type rows all come back (tapback despite empty text)")
    try expect(messages.first { $0.guid == "guid-13" }?.associatedMessageType == nil, "associated_message_type 0 (real chat.db default) normalizes to nil so normal messages are never treated as tapbacks")
    let reply = messages.first { $0.guid == "guid-11" }
    try expect(reply?.threadOriginatorGuid == "bridge-sent-1", "inline reply carries its originator guid")
    let tapback = messages.first { $0.guid == "guid-12" }
    try expect(tapback?.associatedMessageType == 2001, "tapback type is read")
    try expect(normalizedAssociatedMessageGuid(tapback?.associatedMessageGuid) == "bridge-sent-1", "p:0/ prefix is stripped")
    try expect(messages.first { $0.guid == "guid-10" }?.threadOriginatorGuid == nil, "plain message has no originator")
}

func testReplayPlanExcludesTapbackRows() throws {
    var tapback = MessageItem(
        rowId: 20,
        guid: "tapback-20",
        text: "",
        handleId: "+15206099095",
        service: "iMessage",
        receivedAt: "2026-07-03T12:00:00.000Z",
        attachments: []
    )
    tapback.associatedMessageType = 2001
    tapback.associatedMessageGuid = "p:0/bridge-sent-1"
    let normal = MessageItem(
        rowId: 21,
        guid: "normal-21",
        text: "please continue",
        handleId: "+15206099095",
        service: "iMessage",
        receivedAt: "2026-07-03T12:00:01.000Z",
        attachments: []
    )
    let plan = buildMissedMessageReplayPlan(recoverableBatch: nil, missedMessages: [tapback, normal], maxMissedRows: 10)
    try expect(plan.replayRows == [21], "replay plans never stage tapback rows as prompt material")
}

func testAppendAfterDeadlineFinalizesAndReopens() throws {
    var state = defaultBridgeState()
    let base = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    _ = state.appendPendingBatchMessage(MessageItem.forTesting(rowId: 1, guid: "g1", text: "first"), threadKey: nil, batchWindowMs: 11_000, messageDate: base)
    let finalized = state.appendPendingBatchMessage(MessageItem.forTesting(rowId: 2, guid: "g2", text: "late"), threadKey: nil, batchWindowMs: 11_000, messageDate: base.addingTimeInterval(12))
    try expect(finalized?.items.map(\.guid) == ["g1"], "append past the deadline finalizes the old batch")
    try expect(state.pendingBatches?.count == 1, "and opens a fresh batch for the late message")
    try expect(state.pendingBatches?.first?.items.map(\.guid) == ["g2"], "fresh batch holds only the late message")
}

func testLegacyFoldParsesTimestampsForMergeDecisions() throws {
    var state = defaultBridgeState()
    // Keyed batch whose deadline has fractional seconds: 12:00:01.999Z.
    let base = DateCodec.parse("2026-07-03T12:00:00.999Z")!
    _ = state.appendPendingBatchMessage(MessageItem.forTesting(rowId: 1, guid: "g1", text: "current"), threadKey: nil, batchWindowMs: 1_000, messageDate: base)
    let fractionalDeadline = state.pendingBatches?.first?.deadlineAt ?? ""
    // Legacy batch with non-fractional stamps: its deadline is 0.999s EARLIER
    // in real time but lexicographically "greater" ('Z' > '.'). Earlier start.
    state.pendingBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:59:00Z", deadlineAt: "2026-07-03T12:00:01Z",
        items: [MessageItem.forTesting(rowId: 0, guid: "legacy-0", text: "older")]
    )
    let batches = state.finalizeAllPendingBatches()
    try expect(batches.count == 1, "legacy folds into the matching unrouted batch")
    try expect(batches.first?.items.map(\.guid) == ["legacy-0", "g1"], "legacy items precede current ones")
    try expect(batches.first?.deadlineAt == fractionalDeadline, "parsed comparison keeps the truly-later deadline despite lexicographic order")
    try expect(batches.first?.startedAt == "2026-07-03T11:59:00Z", "earlier legacy startedAt wins")
}

func testTextDeliveryEvidenceCapturesGuid() async throws {
    let paths = testPaths()
    let db = try makeSmokeMessagesDb(paths: paths)
    try runSQLite(db, """
    INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
    VALUES (50, 'bridge-sent-guid-50', 'the reply text', 1, 0, 0, 1000000050, 'iMessage', 1);
    """)
    let evidence = try await messagesTextDeliveryEvidence(messagesDbPath: db.path, afterRowId: 0, text: "the reply text")
    try expect(evidence.dbRowId == 50, "row id still captured")
    try expect(evidence.dbGuid == "bridge-sent-guid-50", "outgoing message guid captured for the sent-message index")
}

func testAttachmentDeliveryEvidenceCapturesGuid() async throws {
    let paths = testPaths()
    let db = try makeSmokeMessagesDb(paths: paths)
    let file = paths.tmpDir.appendingPathComponent("guid-probe.txt")
    try FileManager.default.createDirectory(at: paths.tmpDir, withIntermediateDirectories: true)
    try Data("probe".utf8).write(to: file)
    let script = paths.tmpDir.appendingPathComponent("fake-guid-osascript.sh")
    try Data("""
    #!/bin/sh
    /usr/bin/sqlite3 "\(db.path)" "INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered) VALUES (70, 'bridge-sent-attachment-guid-70', '', 1, 0, 0); INSERT INTO attachment (ROWID, transfer_name, transfer_state) VALUES (15, 'guid-probe.txt', 5); INSERT INTO message_attachment_join (message_id, attachment_id) VALUES (70, 15);"
    exit 0
    """.utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let sink = AppleMessagesReplySink(
        osascriptCommand: script.path,
        messagesDbPath: db.path,
        attachmentVerificationTimeoutMs: 1_000
    )

    let evidence = try await sink.sendAttachment(recipient: "+1", service: "iMessage", filePath: file.path)

    try expect(evidence.dbRowId == 70, "attachment row id still captured")
    try expect(evidence.dbGuid == "bridge-sent-attachment-guid-70", "outgoing attachment message guid captured for the sent-message index")
}

func testSendReplyRecordingIndexesSentGuidByThread() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    let sink = AggregatorCannedReplySink(
        textEvidence: OutboundDeliveryEvidence(transport: "fake", dbRowId: 99, detail: "ok", dbGuid: "bridge-sent-guid-99"),
        attachmentEvidence: OutboundDeliveryEvidence(transport: "fake", dbRowId: 100, detail: "ok", dbGuid: "bridge-sent-guid-100")
    )
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AggregatorEmptyMessageSource() },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AggregatorUnusedCodexBackend() }
    )
    try await service.initialize()

    try await service.sendReplyRecording(sink, recipient: "+15206099095", service: "iMessage", text: "hello", threadKey: "blog", kind: .reply)
    sink.setNextGuid("bridge-sent-guid-unindexed")
    try await service.sendReplyRecording(sink, recipient: "+15206099095", service: "iMessage", text: "hello again")

    let persisted = try stores.state.load()
    try expect(persisted.threadKey(forSentGuid: "bridge-sent-guid-99") == "blog", "sending with a threadKey indexes the bridge-sent guid under that thread")
    try expect(persisted.threadKey(forSentGuid: "bridge-sent-guid-unindexed") == nil, "sending without a threadKey does not index the guid")
}

private final class AggregatorEmptyMessageSource: MessageSource {
    func initializeCursor(state: inout BridgeState) async throws {}
    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] { [] }
}

private final class AggregatorUnusedCodexBackend: CodexBackend {
    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        CodexResponse(text: "unused", sessionId: "thread-aggregator", stdout: "", stderr: "", args: [], outputPath: "")
    }
}

private final class AggregatorCannedReplySink: ReplySink, @unchecked Sendable {
    private let lock = NSLock()
    private var textEvidence: OutboundDeliveryEvidence
    private var attachmentEvidence: OutboundDeliveryEvidence

    init(textEvidence: OutboundDeliveryEvidence, attachmentEvidence: OutboundDeliveryEvidence) {
        self.textEvidence = textEvidence
        self.attachmentEvidence = attachmentEvidence
    }

    func setNextGuid(_ guid: String) {
        lock.lock()
        textEvidence.dbGuid = guid
        lock.unlock()
    }

    private func currentTextEvidence() -> OutboundDeliveryEvidence {
        lock.lock()
        defer { lock.unlock() }
        return textEvidence
    }

    private func currentAttachmentEvidence() -> OutboundDeliveryEvidence {
        lock.lock()
        defer { lock.unlock() }
        return attachmentEvidence
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        currentTextEvidence()
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        currentAttachmentEvidence()
    }
}
