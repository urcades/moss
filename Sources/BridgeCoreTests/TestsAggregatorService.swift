import BridgeCore
import Foundation

func runAggregatorServiceTests() async throws {
    try await testMessageSourceReadsReplyAndTapbackColumns()
    try testReplayPlanExcludesTapbackRows()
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
