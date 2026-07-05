import BridgeCore
import Foundation

func runDispatcherTests() async throws {
    try testDispatchModelConfigDefaultsNilAndValidatesNonEmpty()
    try testDispatchPromptListsRegistryDigestAndBatchText()
    try testParseThreadDispatchDecisionAcceptsCleanFencedAndProseJSON()
    try testParseThreadDispatchDecisionRejectsUnknownKeysActionsAndEmpty()
    try testNewThreadEscapeHatchTextIsNotALocalCommand()
    try await testDispatcherDisabledUnroutedBatchSticksToLiveThread()
    try await testStickyContinuityExcludesPinnedAutomationThreads()
    try await testDispatcherContinueRoutesBatchToExistingThreadSession()
    try await testDispatcherContinueAtRunningThreadQueuesAndAcksOnce()
    try await testDispatcherFailureFallsBackToStickyContinuity()
    try await testNewThreadEscapeHatchSkipsDispatcherAndNamesThread()
    try await testNewThreadEscapeHatchBypassesPendingCallback()
    try await testDispatcherDigestScopedToBatchSender()
}

// MARK: - Task 1: config knob + dispatch decision engine

func testDispatchModelConfigDefaultsNilAndValidatesNonEmpty() throws {
    let paths = testPaths()
    var config = defaultBridgeConfig(paths: paths)
    try expect(config.codex.dispatchModel == nil, "the dispatcher is opt-in: dispatchModel defaults to nil")
    try expect(config.codex.effectiveDispatchModel == nil, "the effective accessor mirrors the nil default")
    try validateConfig(config)

    config.codex.dispatchModel = " gpt-5.2 "
    try expect(config.codex.effectiveDispatchModel == "gpt-5.2", "a configured model is exposed trimmed")
    try validateConfig(config)

    config.codex.dispatchModel = "   "
    try expect(config.codex.effectiveDispatchModel == nil, "a blank model reads as disabled")
    try expect((try? validateConfig(config)) == nil, "a blank dispatchModel is rejected by validation")
}

func testDispatchPromptListsRegistryDigestAndBatchText() throws {
    var blog = BridgeThread.forTesting(key: "blog")
    blog.status = ThreadStatus.running.rawValue
    blog.summary = "Writing the launch post"
    blog.lastActivityAt = "2026-07-04T10:00:00.000Z"
    var docs = BridgeThread.forTesting(key: "docs")
    docs.lastActivityAt = "2026-07-04T09:00:00.000Z"

    let prompt = dispatchPrompt(registryDigest: [blog, docs], batchText: "tighten the intro paragraph")

    try expect(prompt.contains("blog | running | Writing the launch post | 2026-07-04T10:00:00.000Z"), "the digest line carries key | status | summary | last activity")
    try expect(prompt.contains("docs | idle | (no summary) | 2026-07-04T09:00:00.000Z"), "a summary-less thread renders a placeholder instead of dropping columns")
    try expect(prompt.contains("tighten the intro paragraph"), "the batch text is embedded in the prompt")
    try expect(prompt.contains("exactly one JSON object"), "the prompt demands strict JSON only")
    try expect(prompt.contains(#"Prefer "new""#), "the tie-break rule prefers a new thread over a doubtful continue")
}

func testParseThreadDispatchDecisionAcceptsCleanFencedAndProseJSON() throws {
    let live: Set<String> = ["blog", "docs"]

    try expect(
        parseThreadDispatchDecision(#"{"action":"continue","threadKey":"blog"}"#, liveKeys: live)
            == ThreadDispatchDecision(action: .continueThread(key: "blog")),
        "clean continue JSON parses"
    )
    let fenced = """
    ```json
    {"action":"new","name":"parser work"}
    ```
    """
    try expect(
        parseThreadDispatchDecision(fenced, liveKeys: live)
            == ThreadDispatchDecision(action: .newThread(name: "parser work")),
        "fenced JSON parses and the proposed name passes through"
    )
    let prose = #"Sure — here is my routing decision: {"action":"continue","threadKey":"docs"} because it matches."#
    try expect(
        parseThreadDispatchDecision(prose, liveKeys: live)
            == ThreadDispatchDecision(action: .continueThread(key: "docs")),
        "prose-wrapped JSON parses by extracting the first JSON object"
    )
    let bracesInValues = #"{"action":"new","name":"fix {weird} braces"}"#
    try expect(
        parseThreadDispatchDecision(bracesInValues, liveKeys: live)
            == ThreadDispatchDecision(action: .newThread(name: "fix {weird} braces")),
        "braces inside string values do not unbalance extraction"
    )
    try expect(
        parseThreadDispatchDecision(#"{"action":"new"}"#, liveKeys: live)
            == ThreadDispatchDecision(action: .newThread(name: nil)),
        "new without a name passes nil through"
    )
    try expect(
        parseThreadDispatchDecision(#"{"action":"new","name":"   "}"#, liveKeys: live)
            == ThreadDispatchDecision(action: .newThread(name: nil)),
        "a blank proposed name normalizes to nil"
    )
}

func testParseThreadDispatchDecisionRejectsUnknownKeysActionsAndEmpty() throws {
    let live: Set<String> = ["blog"]

    try expect(parseThreadDispatchDecision(#"{"action":"continue","threadKey":"ghost"}"#, liveKeys: live) == nil, "continue with a key that is not live falls back")
    try expect(parseThreadDispatchDecision(#"{"action":"continue"}"#, liveKeys: live) == nil, "continue without a threadKey falls back")
    try expect(parseThreadDispatchDecision(#"{"action":"continue","threadKey":""}"#, liveKeys: live) == nil, "continue with an empty threadKey falls back")
    try expect(parseThreadDispatchDecision(#"{"action":"merge","threadKey":"blog"}"#, liveKeys: live) == nil, "an unknown action falls back")
    try expect(parseThreadDispatchDecision(#"{"threadKey":"blog"}"#, liveKeys: live) == nil, "a missing action falls back")
    try expect(parseThreadDispatchDecision("", liveKeys: live) == nil, "empty output falls back")
    try expect(parseThreadDispatchDecision("no json here at all", liveKeys: live) == nil, "output without any JSON falls back")
    try expect(parseThreadDispatchDecision("{broken json", liveKeys: live) == nil, "malformed JSON falls back")
}

// MARK: - Task 2: model-based routing of unanchored batches

func testNewThreadEscapeHatchTextIsNotALocalCommand() throws {
    try expect(bridgeLocalCommandName("/new build me a parser") == nil, "\"/new <text>\" routes as a prompt batch (escape hatch), not a local command")
    try expect(bridgeLocalCommandName("/NEW Build Me A Parser") == nil, "the escape hatch is case-insensitive")
    try expect(bridgeLocalCommandName("/new") == "/new", "bare /new keeps its legacy reset behavior")
    try expect(bridgeLocalCommandName("  /New  ") == "/new", "bare /new with whitespace still resets")
    try expect(bridgeLocalCommandName("/reset everything") == "/reset", "other commands keep their argument-tolerant behavior")
}

/// Pins sticky continuity as the shipped default: with `codex.dispatchModel`
/// unset, an unanchored batch never takes a dispatcher round-trip and
/// continues the sender's live thread instead of forking a new one.
func testDispatcherDisabledUnroutedBatchSticksToLiveThread() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread.forTesting(key: "blog"))
    try stores.state.save(seeded)
    let source = SteeringQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "plain-1", text: "Fix the sticky header",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-01-01T00:00:00.000Z", attachments: []
        )
    ])
    let sink = SteeringCapturingReplySink()
    let backend = DispatcherScriptedCodexBackend(steps: [
        .init(response: "header fixed", sessionIdToReturn: "sess-new")
    ])
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: Date.init
    )
    try await service.initialize()

    _ = try await service.tick()
    let final = try await waitForSteeringState(stores) { state in
        state.thread(forKey: "blog")?.activeJob == nil
            && state.thread(forKey: "blog")?.summary == "Fix the sticky header"
    }
    try expect(final.threads?.count == 1, "sticky continuity continues the live thread instead of forking a new one")
    try expect(final.thread(forKey: "fix-the-sticky-header") == nil, "no slug thread is created while a live thread exists")
    let invocations = backend.invocationsSnapshot()
    try expect(invocations.count == 1, "no dispatch round-trip happens while dispatchModel is nil")
    try expect(invocations.first?.promptText.contains(dispatchPromptMarker) == false, "the only invocation is the job itself, not a routing call")
}

/// Sticky continuity never targets pinned automation threads: with only an
/// automation thread live, an unanchored message opens a fresh thread
/// instead of resuming the automation's own Codex session.
func testStickyContinuityExcludesPinnedAutomationThreads() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var digest = BridgeThread.forTesting(key: "morning-digest")
    digest.pinned = true
    digest.codexThreadId = "sess-heartbeat"
    seeded.upsertThread(digest)
    try stores.state.save(seeded)
    let source = SteeringQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "plain-1", text: "Fix the sticky header",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-01-01T00:00:00.000Z", attachments: []
        )
    ])
    let sink = SteeringCapturingReplySink()
    let backend = DispatcherScriptedCodexBackend(steps: [
        .init(response: "header fixed", sessionIdToReturn: "sess-new")
    ])
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: Date.init
    )
    try await service.initialize()

    _ = try await service.tick()
    let final = try await waitForSteeringState(stores) { state in
        state.thread(forKey: "fix-the-sticky-header") != nil
            && state.thread(forKey: "fix-the-sticky-header")?.activeJob == nil
    }
    try expect(backend.invocationsSnapshot().first?.sessionId == nil, "the new thread never resumes the automation's heartbeat session")
    try expect(final.thread(forKey: "morning-digest")?.activeJob == nil, "the pinned automation thread never receives the batch")
    try expect(final.threads?.count == 2, "an unanchored message beside only a pinned thread opens a fresh thread")
}

/// The dispatcher returns `continue` for an idle live thread: the batch runs
/// on that thread's Codex session, no new thread is created, and the
/// bridge-side summary is refreshed from the completed batch's preview.
func testDispatcherContinueRoutesBatchToExistingThreadSession() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    config.codex.dispatchModel = "dispatch-mini"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var blog = BridgeThread.forTesting(key: "blog")
    blog.codexThreadId = "sess-blog"
    blog.summary = "Writing the launch post"
    seeded.upsertThread(blog)
    try stores.state.save(seeded)
    let source = SteeringQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "continue-1", text: "more work on the launch post",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-01-01T00:00:00.000Z", attachments: []
        )
    ])
    let sink = SteeringCapturingReplySink()
    let backend = DispatcherScriptedCodexBackend(steps: [
        .init(response: #"{"action":"continue","threadKey":"blog"}"#, sessionIdToReturn: nil),
        .init(response: "continued in blog", sessionIdToReturn: "sess-blog-2")
    ])
    let configRecorder = DispatcherBackendConfigRecorder()
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { config in
            configRecorder.record(config)
            return backend
        },
        now: Date.init
    )
    try await service.initialize()

    _ = try await service.tick()
    let final = try await waitForSteeringState(stores) { state in
        backend.invocationsSnapshot().count == 2
            && state.thread(forKey: "blog")?.activeJob == nil
            && state.thread(forKey: "blog")?.codexThreadId == "sess-blog-2"
    }
    try expect(final.threads?.count == 1, "a continue decision reuses the existing thread instead of creating a new one")
    let invocations = backend.invocationsSnapshot()
    let dispatch = invocations.first
    try expect(dispatch?.sessionId == nil, "the dispatch call is one-shot with no session to resume")
    try expect(dispatch?.promptText.contains(dispatchPromptMarker) == true, "the first invocation is the routing call")
    try expect(dispatch?.promptText.contains("blog | idle | Writing the launch post |") == true, "the routing prompt carries the live-thread digest")
    try expect(dispatch?.promptText.contains("more work on the launch post") == true, "the routing prompt carries the batch text")
    let job = invocations.last
    try expect(job?.sessionId == "sess-blog", "the continued batch resumes blog's Codex session")
    try expect(job?.promptText.contains("more work on the launch post") == true, "the job runs the batch prompt")
    let dispatchConfig = configRecorder.snapshot().first
    try expect(dispatchConfig?.codex.model == "dispatch-mini", "the dispatch call swaps in the configured dispatch model")
    try expect(dispatchConfig?.timeoutMs == threadDispatchTimeoutCapMs, "the dispatch call caps its timeout at \(threadDispatchTimeoutCapMs)ms")
    try expect(final.thread(forKey: "blog")?.summary == "more work on the launch post", "job completion refreshes the thread summary from the batch preview")
    let replies = try await waitForSteeringReplies(sink, count: 1)
    try expect(replies.first?.text == "continued in blog", "the continued turn's reply reaches the sender")
}

/// The dispatcher continues a batch into a RUNNING thread: the items land in
/// that thread's keyed pending batch (no second concurrent job), the sender
/// gets exactly one queued ack, and the batch runs after the job finishes.
func testDispatcherContinueAtRunningThreadQueuesAndAcksOnce() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    config.codex.dispatchModel = "dispatch-mini"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var blog = BridgeThread.forTesting(key: "blog")
    blog.codexThreadId = "sess-blog"
    seeded.upsertThread(blog)
    // A second live thread so taggedText actually prefixes 【blog】.
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "blog-guid", threadKey: "blog", sentAt: "2026-07-03T11:58:00.000Z", kind: .reply))
    try stores.state.save(seeded)
    let source = SteeringQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "job-1", text: "start the first task",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-01-01T00:00:00.000Z", attachments: [],
            threadOriginatorGuid: "blog-guid"
        )
    ])
    let sink = SteeringCapturingReplySink()
    let backend = DispatcherScriptedCodexBackend(steps: [
        .init(response: "first task done", sessionIdToReturn: "sess-blog-2", gated: true),
        .init(response: #"{"action":"continue","threadKey":"blog"}"#, sessionIdToReturn: nil),
        .init(response: "queued batch done", sessionIdToReturn: "sess-blog-3")
    ])
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: Date.init
    )
    try await service.initialize()

    _ = try await service.tick()
    try await waitForDispatcherInvocations(backend, count: 1)

    source.append(MessageItem(
        rowId: 2, guid: "steer-2", text: "also update the header",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-01-01T00:00:01.000Z", attachments: []
    ))
    _ = try await service.tick()
    try await waitForDispatcherInvocations(backend, count: 2)
    let queued = try await waitForSteeringState(stores) { state in
        state.pendingBatches?.contains { batch in
            batch.threadKey == "blog" && batch.items.contains { $0.text == "also update the header" }
        } == true
    }
    try expect(queued.thread(forKey: "blog")?.activeJob != nil, "the running job is untouched by the re-queued batch")
    let acks = sink.repliesSnapshot().filter { $0.text.contains(steeringQueuedAckText) }
    try expect(acks.count == 1, "the re-queued batch acks exactly once, got \(acks.count)")
    try expect(acks.first?.text == "【blog】 \(steeringQueuedAckText)", "the ack is tagged with the running thread's name")

    // Another tick before release: the finalized batch stays gated behind
    // the running job — no third invocation yet.
    _ = try await service.tick()
    try expect(backend.invocationsSnapshot().count == 2, "no second concurrent job starts while blog is running")

    backend.release()
    _ = try await waitForSteeringState(stores) { state in
        state.thread(forKey: "blog")?.activeJob == nil
    }
    _ = try await service.tick()
    let final = try await waitForSteeringState(stores) { state in
        backend.invocationsSnapshot().count == 3 && state.thread(forKey: "blog")?.activeJob == nil
    }
    let queuedJob = backend.invocationsSnapshot().last
    try expect(queuedJob?.promptText.contains("also update the header") == true, "the queued batch runs after the job finishes and carries the routed text")
    try expect(queuedJob?.promptText.contains(dispatchPromptMarker) == false, "the queued batch is a normal job, not a second dispatch call")
    try expect(queuedJob?.sessionId == "sess-blog-2", "the queued batch resumes blog's updated Codex session")
    try expect(final.threads?.count == 2, "no new thread is created by continue-at-running routing")
    try expect(sink.repliesSnapshot().filter { $0.text.contains(steeringQueuedAckText) }.count == 1, "running the queued batch never re-acks")
    try expect(final.thread(forKey: "blog")?.summary == "also update the header", "completion of the queued batch refreshes the summary")
}

/// ANY unusable dispatcher response — prose without JSON or a continue key
/// that is not live — falls back to Phase 1: a new slug-named thread.
func testDispatcherFailureFallsBackToStickyContinuity() async throws {
    for (label, dispatchResponse) in [
        ("malformed", "I think this should go to blog probably"),
        ("unknown-key", #"{"action":"continue","threadKey":"ghost"}"#)
    ] {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths)
        config.allowedSender = "+15206099095"
        config.batchWindowMs = 1
        config.codex.dispatchModel = "dispatch-mini"
        try stores.config.save(config)
        var seeded = defaultBridgeState()
        seeded.upsertThread(BridgeThread.forTesting(key: "blog"))
        try stores.state.save(seeded)
        let source = SteeringQueueMessageSource(messages: [
            MessageItem(
                rowId: 1, guid: "fallback-1", text: "fix the footer",
                handleId: "+15206099095", service: "iMessage",
                receivedAt: "2026-01-01T00:00:00.000Z", attachments: []
            )
        ])
        let sink = SteeringCapturingReplySink()
        let backend = DispatcherScriptedCodexBackend(steps: [
            .init(response: dispatchResponse, sessionIdToReturn: nil),
            .init(response: "footer fixed", sessionIdToReturn: "sess-footer")
        ])
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: Date.init
        )
        try await service.initialize()

        _ = try await service.tick()
        let final = try await waitForSteeringState(stores) { state in
            state.thread(forKey: "blog")?.activeJob == nil
                && state.thread(forKey: "blog")?.codexThreadId == "sess-footer"
        }
        try expect(final.threads?.count == 1, "a \(label) dispatch response falls back to sticky continuity, not a fork")
        try expect(final.thread(forKey: "fix-the-footer") == nil, "the \(label) fallback creates no new thread while one is live")
        try expect(backend.invocationsSnapshot().count == 2, "the \(label) fallback still runs the job after the dispatch call")
    }
}

/// "/new <text>" forces a fresh thread named from the remainder and never
/// invokes the dispatcher, even though it is enabled and a live thread
/// exists to continue into.
func testNewThreadEscapeHatchSkipsDispatcherAndNamesThread() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    config.codex.dispatchModel = "dispatch-mini"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread.forTesting(key: "blog"))
    try stores.state.save(seeded)
    let source = SteeringQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "escape-1", text: "/new build me a parser",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-01-01T00:00:00.000Z", attachments: []
        )
    ])
    let sink = SteeringCapturingReplySink()
    let backend = DispatcherScriptedCodexBackend(steps: [
        .init(response: "parser thread started", sessionIdToReturn: "sess-parser")
    ])
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: Date.init
    )
    try await service.initialize()

    _ = try await service.tick()
    let final = try await waitForSteeringState(stores) { state in
        state.thread(forKey: "build-me-a-parser") != nil
            && state.thread(forKey: "build-me-a-parser")?.activeJob == nil
    }
    let invocations = backend.invocationsSnapshot()
    try expect(invocations.count == 1, "the escape hatch never invokes the dispatcher: zero dispatch calls")
    try expect(invocations.first?.promptText.contains(dispatchPromptMarker) == false, "the only invocation is the job itself")
    try expect(invocations.first?.promptText.contains("build me a parser") == true, "the job prompt carries the remainder text")
    try expect(invocations.first?.promptText.contains("/new") == false, "the /new prefix is stripped from the prompt")
    let created = final.thread(forKey: "build-me-a-parser")
    try expect(created?.displayName == "build-me-a-parser", "the new thread is named from the remainder")
    try expect(created?.summary == "build me a parser", "the seeded summary is the stripped preview")
    try expect(final.thread(forKey: "blog")?.closedAt == nil, "the existing thread is untouched")
}

/// "/new <text>" must reach startPromptBatch even while an interactive
/// callback is pending: the escape hatch is exempt from callback capture,
/// the callback stays pending, and the remainder-named thread is created.
func testNewThreadEscapeHatchBypassesPendingCallback() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    // nil expiresAt: the callback can never expire mid-test under the real
    // clock, so a consumed answer is the only way it stops being pending.
    seeded.pendingInteractiveCallback = PendingInteractiveCallback(
        callbackId: "cb-pending",
        method: "item/tool/requestUserInput",
        recipient: "+15206099095",
        service: "iMessage",
        prompt: "Pick an option",
        createdAt: "2026-07-04T12:00:00.000Z",
        status: "pending"
    )
    try stores.state.save(seeded)
    let source = SteeringQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "escape-callback-1", text: "/new build a parser",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-04T12:00:05.000Z", attachments: []
        )
    ])
    let sink = SteeringCapturingReplySink()
    let backend = DispatcherScriptedCodexBackend(steps: [
        .init(response: "parser thread started", sessionIdToReturn: "sess-parser")
    ])
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: Date.init
    )
    try await service.initialize()

    try expect(
        !service.shouldRouteToPendingInteractiveCallback(MessageItem(
            rowId: 99, guid: "escape-probe", text: "  /NEW build a parser",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-04T12:00:04.000Z", attachments: []
        )),
        "the escape hatch exemption trims whitespace and ignores case"
    )
    try expect(
        service.shouldRouteToPendingInteractiveCallback(MessageItem(
            rowId: 100, guid: "plain-answer-probe", text: "option two please",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-04T12:00:04.500Z", attachments: []
        )),
        "an ordinary text is still consumed as the callback's answer"
    )

    _ = try await service.tick()
    let final = try await waitForSteeringState(stores) { state in
        state.thread(forKey: "build-a-parser") != nil
            && state.thread(forKey: "build-a-parser")?.activeJob == nil
    }
    try expect(final.pendingInteractiveCallback?.status == "pending", "the pending callback is not consumed by the escape hatch")
    try expect(final.pendingInteractiveCallback?.responseText == nil, "no answer text is captured for the callback")
    try expect(final.thread(forKey: "build-a-parser")?.displayName == "build-a-parser", "the escape hatch still creates the remainder-named thread")
    let invocations = backend.invocationsSnapshot()
    try expect(invocations.count == 1, "exactly one job runs for the escape-hatch batch")
    try expect(invocations.first?.promptText.contains("build a parser") == true, "the job prompt carries the remainder text")
}

/// The dispatcher digest is scoped to the batch's sender: another
/// recipient's live thread is never offered to the model, and a stray
/// `continue` decision naming it is rejected (its key is outside the scoped
/// liveKeys), falling back to a new thread instead of landing the batch in
/// someone else's thread.
func testDispatcherDigestScopedToBatchSender() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    config.codex.dispatchModel = "dispatch-mini"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var blog = BridgeThread.forTesting(key: "blog")
    blog.summary = "Writing the launch post"
    seeded.upsertThread(blog)
    var foreign = BridgeThread.forTesting(key: "family-recap", recipient: "+15550123")
    foreign.codexThreadId = "sess-family"
    foreign.summary = "Weekend recap for the family chat"
    seeded.upsertThread(foreign)
    try stores.state.save(seeded)
    let source = SteeringQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "scoped-1", text: "add a weekend recap section",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-01-01T00:00:00.000Z", attachments: []
        )
    ])
    let sink = SteeringCapturingReplySink()
    let backend = DispatcherScriptedCodexBackend(steps: [
        .init(response: #"{"action":"continue","threadKey":"family-recap"}"#, sessionIdToReturn: nil),
        .init(response: "recap section drafted", sessionIdToReturn: "sess-recap")
    ])
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: Date.init
    )
    try await service.initialize()

    _ = try await service.tick()
    let final = try await waitForSteeringState(stores) { state in
        state.thread(forKey: "blog")?.activeJob == nil
            && state.thread(forKey: "blog")?.codexThreadId == "sess-recap"
    }
    let invocations = backend.invocationsSnapshot()
    let dispatch = invocations.first
    try expect(dispatch?.promptText.contains(dispatchPromptMarker) == true, "the first invocation is the routing call")
    try expect(dispatch?.promptText.contains("blog |") == true, "the sender's own live thread is offered in the digest")
    try expect(dispatch?.promptText.contains("family-recap") == false, "another recipient's thread never appears in the digest")
    let job = invocations.last
    try expect(job?.sessionId == nil, "the rejected foreign continue never resumes the foreign thread's session")
    try expect(final.thread(forKey: "family-recap")?.activeJob == nil, "the foreign thread never receives the batch")
    try expect(final.thread(forKey: "family-recap")?.summary == "Weekend recap for the family chat", "the foreign thread is untouched")
    try expect(final.thread(forKey: "add-a-weekend-recap-section") == nil, "the rejected foreign continue falls back to sticky continuity, not a fork")
    try expect(final.threads?.count == 2, "only blog and the foreign thread remain — the batch stuck to blog")
}

// MARK: - Fixtures

/// A distinctive line from dispatchPrompt used to tell routing calls apart
/// from ordinary job invocations in assertions.
let dispatchPromptMarker = "Route this Apple Messages text"

/// Scripted per-invocation backend: each invocation consumes the next step
/// in arrival order (recording sessionId + prompt); a gated step holds its
/// turn open until `release()`. Steps past the script answer "unscripted".
final class DispatcherScriptedCodexBackend: CodexBackend, @unchecked Sendable {
    struct Step {
        var response: String
        var sessionIdToReturn: String?
        var gated = false
    }

    struct Invocation {
        var sessionId: String?
        var promptText: String
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var invocations: [Invocation] = []
    private var released = false

    init(steps: [Step]) {
        self.steps = steps
    }

    func invocationsSnapshot() -> [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return invocations
    }

    func release() {
        lock.lock()
        released = true
        lock.unlock()
    }

    private func isReleased() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return released
    }

    private func takeStep(recording invocation: Invocation) -> Step {
        lock.lock()
        defer { lock.unlock() }
        invocations.append(invocation)
        guard !steps.isEmpty else { return Step(response: "unscripted", sessionIdToReturn: nil) }
        return steps.removeFirst()
    }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        let step = takeStep(recording: Invocation(sessionId: sessionId, promptText: request.promptText))
        while step.gated, !isReleased() {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return CodexResponse(text: step.response, sessionId: step.sessionIdToReturn, stdout: "", stderr: "", args: [], outputPath: "")
    }
}

/// Records every BridgeConfig handed to the makeCodex factory so tests can
/// assert the dispatch call's model swap and timeout cap.
final class DispatcherBackendConfigRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var configs: [BridgeConfig] = []

    func record(_ config: BridgeConfig) {
        lock.lock()
        configs.append(config)
        lock.unlock()
    }

    func snapshot() -> [BridgeConfig] {
        lock.lock()
        defer { lock.unlock() }
        return configs
    }
}

func waitForDispatcherInvocations(_ backend: DispatcherScriptedCodexBackend, count: Int, timeout: TimeInterval = 10) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if backend.invocationsSnapshot().count >= count { return }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw TestFailure(description: "Timed out waiting for \(count) backend invocations; have \(backend.invocationsSnapshot().count)")
}
