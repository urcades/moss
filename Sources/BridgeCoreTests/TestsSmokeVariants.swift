import BridgeCore
import Foundation

func runSmokeVariantTests() async throws {
    try await testCodexSmokeMultithreadRunsTwoTaggedThreads()
    try await testCodexSmokeReplyAnchorSelfVerifies()
    try await testCodexSmokeReplyAnchorFailsWithoutDeliveryGuid()
    try await testCodexSmokeTapbackSelfVerifies()
    try await testCodexSmokeTapbackFailsWithoutDeliveryGuid()
}

// The tests drive `runCodexSmokeCommandForTesting`, which enters
// `runCodexSmokeCommand` exactly as `handleLocalCommand` does after dispatch.
// Messages-side routing of the new subcommand names is a one-line whitelist
// entry (`supportedBridgeCodexSmokeSubcommands` in BridgeService.swift) that
// is covered for sibling subcommands by the existing smoke-dispatch tests.

private func smokeVariantCommandMessage(guid: String, text: String) -> MessageItem {
    MessageItem(rowId: 1, guid: guid, text: text, handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [])
}

func testCodexSmokeMultithreadRunsTwoTaggedThreads() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    let sink = SmokeVariantCapturingReplySink()
    let backend = SmokeVariantRecordingCodexBackend(response: "SUCCESS probe done", sessionIdToReturn: "sess-smoke")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SmokeVariantEmptyMessageSource() },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    try await service.runCodexSmokeCommandForTesting(
        "/codex smoke multithread",
        message: smokeVariantCommandMessage(guid: "smoke-multithread-1", text: "/codex smoke multithread")
    )

    let replies = sink.repliesSnapshot()
    try expect(replies.count == 3, "multithread smoke sends two tagged job replies plus one summary, got \(replies.count)")
    try expect(replies.contains("【multithread-probe-one】 SUCCESS probe done"), "first probe reply is tagged with its thread name")
    try expect(replies.contains("【multithread-probe-two】 SUCCESS probe done"), "second probe reply is tagged with its thread name")
    let summary = replies.last ?? ""
    try expect(summary.contains("SMOKE multithread OK multithread-probe-one multithread-probe-two"), "summary reports the two distinct thread keys in the mandated OK shape")
    try expect(summary.contains("Smoke multithread passed: CODEX_BRIDGE_SMOKE_MULTITHREAD_"), "summary carries the sibling-style pass line with the marker")

    let invocations = backend.invocationsSnapshot()
    try expect(invocations.count == 2, "multithread smoke runs exactly two codex jobs")
    try expect(invocations.allSatisfy { $0.sessionId == nil }, "both probe threads are new destinations with no codex session to resume")
    try expect(invocations.contains { $0.promptText.contains("_ONE SUCCESS") }, "first probe prompt carries its ordinal marker")
    try expect(invocations.contains { $0.promptText.contains("_TWO SUCCESS") }, "second probe prompt carries its ordinal marker")

    let final = try stores.state.load()
    try expect(final.thread(forKey: "multithread-probe-one")?.closedAt != nil, "first probe thread is closed after the smoke")
    try expect(final.thread(forKey: "multithread-probe-two")?.closedAt != nil, "second probe thread is closed after the smoke")
    let smokeResult = final.liveSmokeResults?.first { $0.name == "messages-multithread" }
    try expect(smokeResult?.status == "passed", "multithread smoke records a passed live smoke result, got \(smokeResult?.status ?? "none")")
    try expect(smokeResult?.marker.hasPrefix("CODEX_BRIDGE_SMOKE_MULTITHREAD_") == true, "multithread smoke result keeps the marker")
}

func testCodexSmokeReplyAnchorSelfVerifies() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    let sink = SmokeVariantCapturingReplySink(guidPrefix: "probe-guid")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SmokeVariantEmptyMessageSource() },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SmokeVariantUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()
    try await service.runCodexSmokeCommandForTesting(
        "/codex smoke reply-anchor",
        message: smokeVariantCommandMessage(guid: "smoke-reply-anchor-1", text: "/codex smoke reply-anchor")
    )

    let replies = sink.repliesSnapshot()
    try expect(replies.count == 2, "reply-anchor smoke sends the probe text plus one summary, got \(replies.count)")
    try expect(replies.first?.contains("CODEX_BRIDGE_SMOKE_REPLY-ANCHOR_") == true, "probe text carries the smoke marker")
    let summary = replies.last ?? ""
    try expect(summary.contains("SMOKE reply-anchor OK reply-anchor-probe"), "summary reports the resolved thread key in the mandated OK shape")
    try expect(summary.contains("Smoke reply-anchor passed: CODEX_BRIDGE_SMOKE_REPLY-ANCHOR_"), "summary carries the sibling-style pass line with the marker")
    try expect(summary.contains("probe-guid-1"), "summary names the anchored probe guid")

    let final = try stores.state.load()
    try expect(final.threadKey(forSentGuid: "probe-guid-1") == "reply-anchor-probe", "the probe delivery guid is indexed to the probe thread")
    try expect(final.thread(forKey: "reply-anchor-probe")?.closedAt != nil, "the probe thread is closed after the smoke")
    let smokeResult = final.liveSmokeResults?.first { $0.name == "messages-reply-anchor" }
    try expect(smokeResult?.status == "passed", "reply-anchor smoke records a passed live smoke result, got \(smokeResult?.status ?? "none")")
}

func testCodexSmokeReplyAnchorFailsWithoutDeliveryGuid() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    let sink = SmokeVariantCapturingReplySink(guidPrefix: nil)
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SmokeVariantEmptyMessageSource() },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SmokeVariantUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()
    try await service.runCodexSmokeCommandForTesting(
        "/codex smoke reply-anchor",
        message: smokeVariantCommandMessage(guid: "smoke-reply-anchor-noguid", text: "/codex smoke reply-anchor")
    )

    let replies = sink.repliesSnapshot()
    let summary = replies.last ?? ""
    try expect(summary.contains("SMOKE reply-anchor FAILED"), "guid-less delivery evidence fails the smoke visibly")
    try expect(summary.contains("no delivery guid"), "failure detail explains the missing anchor entry")
    let final = try stores.state.load()
    try expect(final.thread(forKey: "reply-anchor-probe")?.closedAt != nil, "the probe thread is closed even when the smoke fails")
    let smokeResult = final.liveSmokeResults?.first { $0.name == "messages-reply-anchor" }
    try expect(smokeResult?.status == "failed", "reply-anchor smoke records a failed live smoke result, got \(smokeResult?.status ?? "none")")
}

func testCodexSmokeTapbackSelfVerifies() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    let sink = SmokeVariantCapturingReplySink(guidPrefix: "probe-guid")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SmokeVariantEmptyMessageSource() },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SmokeVariantUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()
    try await service.runCodexSmokeCommandForTesting(
        "/codex smoke tapback",
        message: smokeVariantCommandMessage(guid: "smoke-tapback-1", text: "/codex smoke tapback")
    )

    let replies = sink.repliesSnapshot()
    try expect(replies.count == 3, "tapback smoke sends the probe text, the ❓ status reply, plus one summary, got \(replies.count)")
    try expect(replies.first?.contains("CODEX_BRIDGE_SMOKE_TAPBACK_") == true, "probe text carries the smoke marker")
    let statusReply = replies.dropFirst().first ?? ""
    try expect(statusReply.hasPrefix("【tapback-probe】 is idle."), "the simulated ❓ tapback replies with the probe thread's plain-words status")
    try expect(statusReply.contains("Last activity: "), "the status reply includes the last activity timestamp")
    let summary = replies.last ?? ""
    try expect(summary.contains("SMOKE tapback OK tapback-probe"), "summary reports the probe thread key in the mandated OK shape")
    try expect(summary.contains("Smoke tapback passed: CODEX_BRIDGE_SMOKE_TAPBACK_"), "summary carries the sibling-style pass line with the marker")
    try expect(summary.contains("probe-guid-1"), "summary names the probe guid the tapback anchored to")

    let final = try stores.state.load()
    try expect(final.threadKey(forSentGuid: "probe-guid-1") == "tapback-probe", "the probe delivery guid is indexed to the probe thread")
    let statusRef = final.sentMessageIndex?.last { $0.guid == "probe-guid-2" }
    try expect(statusRef?.threadKey == "tapback-probe", "the ❓ status reply is indexed under the probe thread")
    try expect(statusRef?.messageKind == .progress, "the ❓ status reply is indexed with kind progress")
    try expect(final.thread(forKey: "tapback-probe")?.closedAt != nil, "the probe thread is closed after the smoke")
    let smokeResult = final.liveSmokeResults?.first { $0.name == "messages-tapback" }
    try expect(smokeResult?.status == "passed", "tapback smoke records a passed live smoke result, got \(smokeResult?.status ?? "none")")
}

func testCodexSmokeTapbackFailsWithoutDeliveryGuid() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    let sink = SmokeVariantCapturingReplySink(guidPrefix: nil)
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SmokeVariantEmptyMessageSource() },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SmokeVariantUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()
    try await service.runCodexSmokeCommandForTesting(
        "/codex smoke tapback",
        message: smokeVariantCommandMessage(guid: "smoke-tapback-noguid", text: "/codex smoke tapback")
    )

    let replies = sink.repliesSnapshot()
    let summary = replies.last ?? ""
    try expect(summary.contains("SMOKE tapback FAILED"), "guid-less delivery evidence fails the smoke visibly")
    try expect(summary.contains("no delivery guid"), "failure detail explains the missing tapback target")
    let final = try stores.state.load()
    try expect(final.thread(forKey: "tapback-probe")?.closedAt != nil, "the probe thread is closed even when the smoke fails")
    let smokeResult = final.liveSmokeResults?.first { $0.name == "messages-tapback" }
    try expect(smokeResult?.status == "failed", "tapback smoke records a failed live smoke result, got \(smokeResult?.status ?? "none")")
}

// MARK: - Fakes (private clones of the aggregator-suite fakes, which are file-private there)

private final class SmokeVariantEmptyMessageSource: MessageSource {
    func initializeCursor(state: inout BridgeState) async throws {}
    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] { [] }
}

/// Captures reply texts and, when `guidPrefix` is set, returns incrementing
/// delivery guids ("<prefix>-1", "<prefix>-2", …) so the recording path can
/// index sent messages the way the live Messages sink does.
private final class SmokeVariantCapturingReplySink: ReplySink, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String] = []
    private let guidPrefix: String?
    private var sendCount = 0

    init(guidPrefix: String? = nil) {
        self.guidPrefix = guidPrefix
    }

    func repliesSnapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return replies
    }

    private func recordAndNextGuid(_ text: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        replies.append(text)
        sendCount += 1
        return guidPrefix.map { "\($0)-\(sendCount)" }
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        let guid = recordAndNextGuid(text)
        return OutboundDeliveryEvidence(transport: "test", detail: "captured text reply", dbGuid: guid)
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        let guid = recordAndNextGuid("attachment:\(filePath)")
        return OutboundDeliveryEvidence(transport: "test", detail: "captured attachment", dbGuid: guid)
    }
}

private final class SmokeVariantRecordingCodexBackend: CodexBackend, @unchecked Sendable {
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

private final class SmokeVariantUnusedCodexBackend: CodexBackend {
    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        CodexResponse(text: "unused", sessionId: "thread-smoke-variant", stdout: "", stderr: "", args: [], outputPath: "")
    }
}
