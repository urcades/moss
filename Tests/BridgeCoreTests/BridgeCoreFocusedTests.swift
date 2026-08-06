@testable import BridgeCore
import Foundation
import Testing

struct TestFailure: Error, CustomStringConvertible {
    var description: String
}
func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw TestFailure(description: message)
    }
}

/// Registry translation of the retired legacy "activeJob == nil" checks:
/// no thread in the registry holds a job.
func noThreadHasActiveJob(_ state: BridgeState) -> Bool {
    (state.threads ?? []).allSatisfy { $0.activeJob == nil }
}

@Suite("Focused compatibility checks", .serialized)
struct BridgeCoreFocusedTests {
@Suite("Prompt and attachment intake")
struct PromptAndAttachmentIntake {
    @Test
    static func focusedChecks() async throws {
        try testExactCodexCommandsBypassNormalPromptBatching()
        try testBridgeInstructionsAreTransportOnly()
        try testAutomationRequestsStayPlainPromptText()
        try testPromptBatchPreservesPluginIntentAndOrder()
        try testSwipeReplyQuotesTargetMessageInPrompt()
        try await testRecentMissingAttachmentDefersCursorUntilFileExists()
    }

    private static func testExactCodexCommandsBypassNormalPromptBatching() throws {
        try expect(bridgeLocalCommandName("/codex status") == "/codex", "exact codex status command")
        try expect(bridgeLocalCommandName("/codex status verbose") == "/codex", "exact codex verbose status command")
        try expect(bridgeLocalCommandName("  /codex open  ") == "/codex", "exact codex open command")
        try expect(bridgeLocalCommandName("/codex history") == "/codex", "exact codex history command")
        try expect(bridgeLocalCommandName("/codex automations") == "/codex", "exact codex automations command")
        try expect(bridgeLocalCommandName("/codex gates") == "/codex", "exact codex gates command")
        try expect(bridgeLocalCommandName("/codex gates verbose") == "/codex", "exact codex verbose gates command")
        try expect(bridgeLocalCommandName("/codex trusted-gates") == "/codex", "exact codex trusted-gates command")
        try expect(bridgeLocalCommandName("/codex trusted-gates runbook") == "/codex", "exact codex trusted-gates runbook command")
        try expect(bridgeLocalCommandName("/codex retry-last-send") == "/codex", "exact codex retry command")
        try expect(bridgeLocalCommandName("/codex smoke text") == "/codex", "codex text smoke command")
        try expect(bridgeLocalCommandName("/codex smoke attachment") == "/codex", "codex attachment smoke command")
        try expect(bridgeLocalCommandName("/codex smoke bridge-attach") == "/codex", "codex bridge-attach smoke command")
        try expect(bridgeLocalCommandName("/codex smoke generated-image") == "/codex", "codex generated-image smoke command")
        try expect(bridgeLocalCommandName("/codex smoke edit-image-check") == "/codex", "codex edit image smoke command")
        try expect(bridgeLocalCommandName("/codex smoke browser") == "/codex", "codex browser smoke command")
        try expect(bridgeLocalCommandName("/codex smoke chrome") == "/codex", "codex chrome smoke command")
        try expect(bridgeLocalCommandName("/codex smoke computer-use") == "/codex", "codex computer-use smoke command")
        try expect(bridgeLocalCommandName("/codex smoke automation") == "/codex", "codex automation smoke command")
        try expect(bridgeLocalCommandName("/codex smoke callback") == "/codex", "codex callback smoke command")
        try expect(bridgeLocalCommandName("/codex smoke app-server-callback") == "/codex", "codex app-server callback smoke command")
        try expect(bridgeLocalCommandName("/codex smoke mcp-elicitation-callback") == "/codex", "codex MCP elicitation callback smoke command")
        try expect(bridgeLocalCommandName("/codex smoke app-server") == "/codex", "codex app-server smoke command")
        try expect(bridgeLocalCommandName("/codex smoke inbound-image-check") == "/codex", "codex inbound image smoke command")
        try expect(bridgeLocalCommandName("/codex smoke outbound-image-check") == "/codex", "codex outbound image smoke command")
        try expect(bridgeLocalCommandName("/codex smoke unknown") == nil, "unsupported codex smoke command is prompt text")
        try expect(bridgeLocalCommandName("/codex status please") == nil, "non-exact codex command is prompt text")
        try expect(bridgeLocalCommandName("what does /codex status show?") == nil, "natural language codex mention is prompt text")
        try expect(bridgeLocalCommandName("/status please") == "/status", "existing command arguments still work")
    }

    private static func testBridgeInstructionsAreTransportOnly() throws {
        let instructions = BridgeConstants.baseBridgeInstructions
        try expect(instructions.contains("Return plain text only"), "bridge instructions preserve Messages-safe plain text contract")
        try expect(instructions.contains("BRIDGE_ATTACH:"), "bridge instructions preserve attachment handoff contract")
        try expect(!instructions.contains("remote control surface for Codex running on this Mac"), "bridge instructions do not describe a capability steering surface")
        try expect(!instructions.contains("use Codex automation tools"), "bridge instructions do not route automation requests")
        try expect(!instructions.contains("name plugins, skills, apps, or tools"), "bridge instructions do not route plugin and skill requests")
        try expect(!instructions.contains("Do not modify the Messages bridge itself unless the user explicitly asks"), "bridge instructions avoid bridge-specific source-code steering")
    }

    private static func testAutomationRequestsStayPlainPromptText() throws {
        let batch = PendingBatch(
            handleId: "+1",
            service: "iMessage",
            startedAt: "2026-05-12T00:00:00.000Z",
            deadlineAt: "2026-05-12T00:00:01.000Z",
            items: [
                MessageItem(rowId: 1, guid: "guarded", text: "Create an automation that sends me a daily digest every morning.", handleId: "+1", service: "iMessage", receivedAt: "2026-05-12T00:00:00.000Z", attachments: [])
            ]
        )
        let request = buildPromptRequest(from: batch)
        try expect(request.promptText.contains("Create an automation that sends me a daily digest every morning."), "automation request text is preserved")
        try expect(!request.promptText.contains("Bridge routing guard:"), "automation prompt does not get bridge routing guard")
        try expect(!request.promptText.contains("Do not implement, modify, inspect, or continue any Messages bridge scheduler"), "automation prompt does not get scheduler guard text")
        try expect(!request.promptText.contains("If a Codex automation tool is available, use it"), "automation prompt does not get tool-routing text")
    }

    private static func testPromptBatchPreservesPluginIntentAndOrder() throws {
        let attachmentPath = NSTemporaryDirectory() + "/bridge-prompt-batch-image.png"
        FileManager.default.createFile(atPath: attachmentPath, contents: Data(), attributes: nil)
        let batch = PendingBatch(
            handleId: "+1",
            service: "iMessage",
            startedAt: "2026-05-20T10:00:00.000Z",
            deadlineAt: "2026-05-20T10:00:01.000Z",
            items: [
                MessageItem(rowId: 10, guid: "first", text: "First, use @Chrome to inspect the page.", handleId: "+1", service: "iMessage", receivedAt: "2026-05-20T10:00:00.000Z", attachments: []),
                MessageItem(rowId: 11, guid: "second", text: "Then summarize this image.", handleId: "+1", service: "iMessage", receivedAt: "2026-05-20T10:00:01.000Z", attachments: [
                    AttachmentRef(attachmentId: 99, transferName: "page.png", mimeType: "image/png", uti: nil, absolutePath: attachmentPath, kind: "image", exists: false)
                ])
            ]
        )

        let request = buildPromptRequest(from: batch)
        try expect(request.promptText.contains("These Apple Messages arrived within one short window"), "batch preamble is preserved")
        try expect(request.promptText.contains("Message 1:\nFirst, use @Chrome to inspect the page.\n\nMessage 2:\nThen summarize this image."), "message order is preserved")
        try expect(request.promptText.contains("page.png (image/png) at \(attachmentPath)"), "attachment path is preserved")
        try expect(request.attachments.first?.absolutePath == attachmentPath, "image attachment is passed through")
        try expect(request.promptText.contains("@Chrome"), "capability intent remains plain prompt text")
    }

    private static func testSwipeReplyQuotesTargetMessageInPrompt() throws {
        let quoted = String(repeating: "Locale monitor probe digest content. ", count: 12)
        let batch = PendingBatch(
            handleId: "+1",
            service: "iMessage",
            startedAt: "2026-07-07T18:05:00.000Z",
            deadlineAt: "2026-07-07T18:05:01.000Z",
            items: [
                MessageItem(rowId: 20, guid: "swipe-reply", text: "Why hasn't this run yet?", handleId: "+1", service: "iMessage", receivedAt: "2026-07-07T18:05:00.000Z", attachments: [], threadOriginatorGuid: "target-guid", repliedToText: quoted, repliedToIsFromMe: true),
                MessageItem(rowId: 21, guid: "plain", text: "Also what's the weather?", handleId: "+1", service: "iMessage", receivedAt: "2026-07-07T18:05:00.500Z", attachments: [])
            ]
        )
        let request = buildPromptRequest(from: batch)
        try expect(request.promptText.contains("(This is a swipe-reply to a message you sent earlier in this chat: \"Locale monitor probe digest content."), "swipe-reply prompt quotes the target message")
        try expect(request.promptText.contains("…\")\nWhy hasn't this run yet?"), "quoted context is bounded and precedes the reply text")
        try expect(!request.promptText.contains("Message 2:\n(This is a swipe-reply"), "unanchored messages carry no reply context")

        let userTarget = MessageItem(rowId: 22, guid: "own", text: "see above", handleId: "+1", service: "iMessage", receivedAt: nil, attachments: [], repliedToText: "my earlier note", repliedToIsFromMe: false)
        try expect(repliedToContextLine(userTarget) == "(This is a swipe-reply to an earlier message of their own: \"my earlier note\")", "user-sent targets phrase attribution correctly")
        let blankTarget = MessageItem(rowId: 23, guid: "blank", text: "hi", handleId: "+1", service: "iMessage", receivedAt: nil, attachments: [], repliedToText: "   ")
        try expect(repliedToContextLine(blankTarget) == nil, "blank quoted text adds no context line")
    }

    private static func testRecentMissingAttachmentDefersCursorUntilFileExists() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.activeJobAckEnabled = false
        try stores.config.save(config)
        let attachmentPath = paths.tmpDir.appendingPathComponent("delayed-image.png")
        let receivedAt = Date(timeIntervalSince1970: 99)
        let message = MessageItem(
            rowId: 1,
            guid: "guid-delayed-attachment",
            text: "Please describe this image.",
            handleId: "+1",
            service: "iMessage",
            receivedAt: DateCodec.iso(receivedAt),
            attachments: [
                AttachmentRef(
                    attachmentId: 44,
                    transferName: "delayed-image.png",
                    mimeType: "image/png",
                    uti: nil,
                    absolutePath: attachmentPath.path,
                    kind: "image",
                    exists: false
                )
            ]
        )
        let source = PersistentMessageSource(messages: [message])
        let sink = CapturingReplySink()
        let backend = CapturingCodexBackend(response: "processed delayed attachment")
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: { Date(timeIntervalSince1970: 100) }
        )

        try await service.initialize()
        try await service.tick()
        var state = try stores.state.load()
        var replies = await sink.repliesSnapshot()
        try expect(state.lastProcessedRowId == 0, "recent missing attachment does not advance cursor")
        try expect(state.pendingBatches?.isEmpty != false, "recent missing attachment does not enter prompt batch")
        try expect(replies.isEmpty, "recent missing attachment does not start Codex")
        var staleMessage = message
        staleMessage.receivedAt = DateCodec.iso(Date(timeIntervalSince1970: 60))
        try expect(!shouldDeferMessageForMissingAttachments(staleMessage, now: Date(timeIntervalSince1970: 100)), "stale missing attachment does not defer forever")

        try Data("image".utf8).write(to: attachmentPath)
        try await service.tick()
        replies = try await waitForReplies(sink, count: 1)
        state = try await waitForState(stores, timeout: 3) { $0.lastProcessedRowId == 1 && noThreadHasActiveJob($0) }
        let request = await backend.requestSnapshot()

        try expect(state.lastProcessedRowId == 1, "ready delayed attachment advances cursor")
        try expect(replies.contains { $0.text.contains("processed delayed attachment") }, "ready delayed attachment starts Codex")
        try expect(request?.attachments.first?.absolutePath == attachmentPath.path, "ready delayed attachment reaches Codex request")
        try expect(request?.attachments.first?.exists == true, "ready delayed attachment is refreshed as existing")
    }

}
}
