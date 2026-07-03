import BridgeCore
import Foundation

func runAggregatorServiceTests() async throws {
    try await testMessageSourceReadsReplyAndTapbackColumns()
    try testReplayPlanExcludesTapbackRows()
    try await testTextDeliveryEvidenceCapturesGuid()
    try await testAttachmentDeliveryEvidenceCapturesGuid()
    try await testSendReplyRecordingIndexesSentGuidByThread()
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
