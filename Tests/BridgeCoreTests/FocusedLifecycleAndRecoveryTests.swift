@testable import BridgeCore
import Foundation
import Testing

extension BridgeCoreFocusedTests {
@Suite("Lifecycle and recovery")
struct FocusedLifecycleAndRecoveryTests {
    @Test
    static func focusedChecks() async throws {
        try testOutgoingAttachmentIntentGate()
        try await testBridgeAttachDirectiveAlwaysSendsValidatedAttachment()
        try await testBridgeAttachDirectiveDoesNotSendSuccessTextWhenAttachmentFails()
        try await testProgressEventsUpdateStateWithoutSendingSms()
        try await testProgressEventsSendVisibleUpdatesAfterInterval()
        try await testDeadActiveJobOnStartupNotifiesAndClears()
        try await testBridgeRepairDryRunReportsStaleJobAndMissedAttributedRows()
        try await testBridgeRepairStagesRecoverableAndMissedRowsForReplay()
        try await testBridgeRepairNoReplayReportsAndAdvancesPastMissedRows()
        try await testTryAgainReplaysRecoveredActiveJobBatch()
        try await testPendingInteractiveCallbackCapturesNextReply()
        try await testPendingInteractiveCallbackCancelAndTimeout()
        try testCorruptedStateJsonBacksUpAndDefaults()
        try testStateRecoveryBackupDiagnosticsReportBackupPath()
        try testLaunchAgentProgramDiagnostics()
        try testLaunchAgentLoadStateFormatting()
        try testRuntimeExecutableIdentityDiagnostics()
        try testBridgeGateChecklistEnumeratesLocalAndTrustedGates()
        try testBridgeGateStrictReportFailsOnTrustedAndLiveBlockers()
        try testBridgeGateStrictReportAcceptsCapabilityBlockersWithEvidence()
        try await testAutomationRequestStartsNormalCodexJob()
        try await testCodexAutomationsReportsCreationInProgress()
        try await testCodexAutomationsReportsConfirmedCreationEvidence()
        try await testNormalTickForwardsCompletedAutomationSessions()
        try await testAutomationForwardOnceSidecar()
        try testCompletedAutomationScanUsesDeliveredSessionLowerBound()
        try testHeartbeatAutomationScanIgnoresLaterNormalTurns()
        try testTerminateProcessTreeIncludesRoot()
        try await testOrdinaryTextDuringActiveJobQueuesNextBatchWhileCodexStatusCutsThrough()
    }

    private static func testOutgoingAttachmentIntentGate() throws {
        try expect(!outgoingAttachmentsWereRequested(in: "Sending you an App Store Connect api key, can you move it over to your Developer folder?"), "incoming file transfer is not an outgoing attachment request")
        try expect(!outgoingAttachmentsWereRequested(in: "Create an article from this page and save it to disk"), "save-to-disk request is not an outgoing attachment request")
        try expect(outgoingAttachmentsWereRequested(in: "Can you send me the generated PNG when you're done?"), "send me asks for outgoing attachment")
        try expect(outgoingAttachmentsWereRequested(in: "Can you grab a random image and send it over to me?"), "send it over asks for outgoing attachment")
        try expect(outgoingAttachmentsWereRequested(in: "Please send over the image when it is ready."), "send over asks for outgoing attachment")
        try expect(outgoingAttachmentsWereRequested(in: "Please return the file as an attachment"), "return as attachment asks for outgoing attachment")
    }

    private static func testBridgeAttachDirectiveAlwaysSendsValidatedAttachment() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.outgoingAttachmentMode = "fullAccess"
        try stores.config.save(config)

        let attachment = paths.stateDir.appendingPathComponent("generated.png")
        try Data("image".utf8).write(to: attachment)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-attach", text: "make the picture", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "Done.\nBRIDGE_ATTACH: \(attachment.path)") },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        for _ in 0..<40 {
            if await sink.attachmentsSnapshot().count >= 1 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let replies = try await waitForReplies(sink, count: 1)
        let attachments = await sink.attachmentsSnapshot()
        let events = await sink.eventsSnapshot()
        try expect(replies.map(\.text) == ["Done."], "visible attachment directive is stripped from text")
        try expect(attachments.map(\.filePath) == [attachment.path], "validated BRIDGE_ATTACH path sends even without prompt heuristics")
        try expect(events == ["attachment:\(attachment.path)", "text:Done."], "attachment is sent before success text")
        let state = try stores.state.load()
        // The attachment is sent first (recorded as kind "attachment", status
        // "dbObserved"), then the trailing success text is sent through the
        // same recording path (Task 7 folds the previously-unrecorded direct
        // sendReply call into sendReplyRecording), so the last outbound send
        // reflects the text that went out afterward.
        try expect(state.lastOutboundSend?.kind == "text", "last outbound send records the trailing text kind, sent after the attachment")
        try expect(state.lastOutboundSend?.status == "sentToMessages", "last outbound send records the trailing text's delivery status")
        try expect(service.runLocalCommand("/status").contains("Last outbound send: text sentToMessages"), "status exposes outbound send evidence for the trailing text")
    }

    private static func testBridgeAttachDirectiveDoesNotSendSuccessTextWhenAttachmentFails() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.outgoingAttachmentMode = "fullAccess"
        try stores.config.save(config)

        let attachment = paths.stateDir.appendingPathComponent("generated.png")
        try Data("image".utf8).write(to: attachment)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-attach-fails", text: "make the picture", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink(failAttachments: true)
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "Done.\nBRIDGE_ATTACH: \(attachment.path)") },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        let replies = try await waitForReplies(sink, count: 1)
        let events = await sink.eventsSnapshot()

        try expect(!events.contains("text:Done."), "success text is not sent before a failed attachment")
        try expect(replies.first?.text.contains("Could not send attachment") == true, "failed attachment sends visible error instead of success")
    }

    private static func testProgressEventsUpdateStateWithoutSendingSms() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-1", text: "run a harmless probe", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in
                FakeProgressCodexBackend(
                    events: [
                        .sessionStarted("thread-progress"),
                        .turnStarted("turn-progress"),
                        .progress("LEAKY INTERNAL PROGRESS")
                    ],
                    response: "final answer only"
                )
            },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        for _ in 0..<40 {
            if await sink.repliesSnapshot().count >= 1 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let replies = await sink.repliesSnapshot()
        try expect(replies.map(\.text) == ["final answer only"], "progress events are state-only, not SMS replies")
        // The reply is sent before clearActiveJob runs in the detached job
        // task (see BridgeService.runActiveCodexJob), so poll for the
        // cleared state rather than asserting immediately after the reply.
        let state = try await waitForState(stores, timeout: 3) { noThreadHasActiveJob($0) }
        try expect(state.threads?.contains { $0.codexThreadId == "thread-progress" } == true, "progress test keeps app-server thread id on its fixed historical slice")
        try expect(noThreadHasActiveJob(state), "progress test clears completed active job")
    }

    private static func testProgressEventsSendVisibleUpdatesAfterInterval() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.longTaskProgressIntervalMs = 1
        try stores.config.save(config)
        let clock = IncrementingClock(start: Date(timeIntervalSince1970: 1_777_777_777), step: 1)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-progress-visible", text: "run a harmless probe", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in
                FakeProgressCodexBackend(
                    events: [
                        .sessionStarted("thread-progress-visible"),
                        .turnStarted("turn-progress-visible"),
                        .progress("Visible progress update")
                    ],
                    response: "final answer only"
                )
            },
            now: { clock.now() }
        )

        try await service.initialize()
        try await service.tick()
        let replies = try await waitForReplies(sink, count: 2)

        try expect(replies.map(\.text) == ["Visible progress update", "final answer only"], "progress sends a visible heartbeat once the interval has elapsed")
    }

    private static func testDeadActiveJobOnStartupNotifiesAndClears() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        try stores.state.save(BridgeState(
            lastProcessedGuid: nil,
            lastProcessedRowId: 0,
            pendingBatch: nil,
            activeJob: ActiveJob(
                jobId: "dead-job",
                guid: "dead-guid",
                rowId: 42,
                type: "promptBatch",
                receivedAt: "2026-05-22T04:58:29.095Z",
                promptPreview: "status question",
                recipient: "+1",
                service: "iMessage",
                startedAt: "2026-05-22T04:58:29.095Z",
                lastProgressAt: nil,
                lastUserUpdateAt: nil,
                lastEventAt: "2026-05-22T04:59:56.047Z",
                codexPid: 999_999,
                codexSessionId: "thread-dead",
                outputPath: nil,
                sessionLogPath: nil,
                status: "running",
                lastObservedSummary: "Started a command that was later interrupted.",
                permissionRecoveryAttempts: 0,
                waitingForPermissionSince: nil,
                lastPermissionEventId: nil
            ),
            codexSession: CodexSessionState(sessionId: "thread-dead", startedAt: nil, lastPromptAt: nil, lastCompletedAt: nil, expiresAt: nil, lastErrorAt: nil)
        ))
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in QueueMessageSource(messages: []) },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "unused") },
            now: { Date(timeIntervalSince1970: 1_779_426_100) }
        )

        try await service.initialize()
        try await service.tick()

        let replies = await sink.repliesSnapshot()
        try expect(replies.map(\.text) == ["That active job stopped before it could finish, so I cleared it. Please send the request again."], "dead startup job sends a visible recovery notice")
        let state = try stores.state.load()
        try expect(noThreadHasActiveJob(state), "dead startup job is cleared after notification")
    }

    private static func testBridgeRepairDryRunReportsStaleJobAndMissedAttributedRows() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        let db = try makeSmokeMessagesDb(paths: paths)
        config.messagesDbPath = db.path
        config.allowedSender = "+1-520-609-9095"
        try stores.config.save(config)
        try insertRepairMessages(db: db)
        try stores.state.save(repairIncidentState())

        let report = try await runBridgeRepair(
            paths: paths,
            stores: stores,
            options: BridgeRepairOptions(dryRun: true, replay: true, maxReplay: 10, reloadLaunchAgents: false),
            processIsRunning: { _ in false },
            launchAgentStateProvider: { (.notLoaded, .error("Bad request.")) },
            reloadLaunchAgents: {}
        )

        try expect(report.dryRun, "repair report records dry-run mode")
        try expect(report.staleJobRecovered, "dry run reports stale active job")
        try expect(report.missedMessageRowIds == [887, 888, 889], "dry run reports attributed-body missed rows")
        try expect(report.replayRowIds == [885, 887, 888, 889], "dry run plans recoverable plus missed replay rows")
        try expect(report.helperLaunchAgentState == .notLoaded, "dry run reports helper launch state")
        try expect(report.permissionBrokerLaunchAgentState == .error("Bad request."), "dry run reports broker launch state")
        let state = try stores.state.load()
        try expect(state.activeJob != nil, "dry run leaves active job untouched")
        try expect(state.pendingBatches?.isEmpty != false, "dry run does not stage replay")
        try expect(state.lastProcessedRowId == 885, "dry run does not advance cursor")
    }

    private static func testBridgeRepairStagesRecoverableAndMissedRowsForReplay() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        let db = try makeSmokeMessagesDb(paths: paths)
        config.messagesDbPath = db.path
        config.allowedSender = "+1-520-609-9095"
        try stores.config.save(config)
        try insertRepairMessages(db: db)
        try stores.state.save(repairIncidentState())

        let report = try await runBridgeRepair(
            paths: paths,
            stores: stores,
            options: BridgeRepairOptions(dryRun: false, replay: true, maxReplay: 10, reloadLaunchAgents: false),
            processIsRunning: { _ in false },
            launchAgentStateProvider: { (.notLoaded, .notLoaded) },
            reloadLaunchAgents: {}
        )

        try expect(report.staleJobRecovered, "repair recovers stale active job")
        try expect(report.replayStaged, "repair stages replay")
        try expect(report.replayRowIds == [885, 887, 888, 889], "repair stages original and missed rows in chronological order")
        let state = try stores.state.load()
        try expect(state.activeJob == nil, "repair clears stale active job")
        try expect(state.lastRecoverablePromptBatch == nil, "repair consumes recoverable batch into replay")
        try expect(state.pendingBatches?.first?.items.map(\.rowId) == [885, 887, 888, 889], "repair pending batch contains replay rows")
        try expect(state.pendingBatches?.first?.items.map(\.text).contains("Hello?") == true, "repair replay includes attributed-body text")
        try expect(state.lastProcessedRowId == 889, "repair advances cursor past staged missed rows")
    }

    private static func testBridgeRepairNoReplayReportsAndAdvancesPastMissedRows() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        let db = try makeSmokeMessagesDb(paths: paths)
        config.messagesDbPath = db.path
        config.allowedSender = "+1-520-609-9095"
        try stores.config.save(config)
        try insertRepairMessages(db: db)
        try stores.state.save(repairIncidentState())

        let report = try await runBridgeRepair(
            paths: paths,
            stores: stores,
            options: BridgeRepairOptions(dryRun: false, replay: false, maxReplay: 10, reloadLaunchAgents: false),
            processIsRunning: { _ in false },
            launchAgentStateProvider: { (.notLoaded, .notLoaded) },
            reloadLaunchAgents: {}
        )

        try expect(!report.replayStaged, "no-replay does not stage replay")
        try expect(report.missedMessageRowIds == [887, 888, 889], "no-replay reports missed rows")
        let state = try stores.state.load()
        try expect(state.activeJob == nil, "no-replay clears stale active job")
        try expect(state.pendingBatches?.isEmpty != false, "no-replay leaves no pending batch")
        try expect(state.lastRecoverablePromptBatch?.items.map(\.rowId) == [885], "no-replay preserves recoverable original batch for explicit retry")
        try expect(state.lastProcessedRowId == 889, "no-replay advances cursor so missed rows are report-only")
    }

    private static func testTryAgainReplaysRecoveredActiveJobBatch() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.activeJobAckEnabled = false
        try stores.config.save(config)
        let originalBatch = PendingBatch(
            handleId: "+1",
            service: "iMessage",
            startedAt: "2026-05-22T19:29:02.000Z",
            deadlineAt: "2026-05-22T19:29:03.000Z",
            items: [
                MessageItem(rowId: 42, guid: "dead-guid", text: "Use Computer Use to play Dungeon Crawl Stone Soup.", handleId: "+1", service: "iMessage", receivedAt: "2026-05-22T19:29:02.000Z", attachments: [])
            ]
        )
        try stores.state.save(BridgeState(
            lastProcessedGuid: nil,
            lastProcessedRowId: 42,
            pendingBatch: nil,
            activeJob: ActiveJob(
                jobId: "dead-job",
                guid: "dead-guid",
                rowId: 42,
                type: "promptBatch",
                receivedAt: "2026-05-22T19:29:02.000Z",
                promptPreview: "Use Computer Use to play Dungeon Crawl Stone Soup.",
                recipient: "+1",
                service: "iMessage",
                startedAt: "2026-05-22T19:29:02.000Z",
                lastProgressAt: nil,
                lastUserUpdateAt: nil,
                lastEventAt: "2026-05-22T19:29:15.000Z",
                codexPid: 999_999,
                codexSessionId: "thread-dead",
                outputPath: nil,
                sessionLogPath: nil,
                status: "running",
                lastObservedSummary: "Started Computer Use.",
                permissionRecoveryAttempts: 0,
                waitingForPermissionSince: nil,
                lastPermissionEventId: nil,
                recoverableBatch: originalBatch
            ),
            codexSession: CodexSessionState(sessionId: "thread-dead", startedAt: nil, lastPromptAt: nil, lastCompletedAt: nil, expiresAt: nil, lastErrorAt: nil)
        ))
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 43, guid: "retry-guid", text: "Ok try again", handleId: "+1", service: "iMessage", receivedAt: "2026-05-22T19:36:38.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let backend = CapturingCodexBackend(response: "replayed")
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: { Date(timeIntervalSince1970: 1_779_478_800) }
        )

        try await service.initialize()
        try await service.tick()
        try await service.tick()

        let replies = try await waitForReplies(sink, count: 2)
        try expect(replies.first?.text == "That active job stopped before it could finish, so I cleared it. Reply \"try again\" to rerun the original request.", "dead recoverable job sends retry hint")
        try expect(replies.map(\.text).contains { $0.contains("SUCCESS replayed") }, "retry follow-up replays the original request: \(replies.map(\.text))")
        let request = await backend.requestSnapshot()
        try expect(request?.promptText.contains("Use Computer Use to play Dungeon Crawl Stone Soup.") == true, "replayed prompt contains original request")
        try expect(request?.promptText.contains("Ok try again") == false, "replayed prompt does not replace original with retry text")
        // The reply is sent before clearActiveJob runs in the detached job
        // task (see BridgeService.runActiveCodexJob), so poll for the
        // cleared state rather than asserting immediately after the reply.
        let state = try await waitForState(stores, timeout: 3) { noThreadHasActiveJob($0) && $0.lastRecoverablePromptBatch == nil }
        try expect(state.lastRecoverablePromptBatch == nil, "successful retry clears recoverable batch")
        try expect(noThreadHasActiveJob(state), "successful retry clears active job")
    }

    private static func testPendingInteractiveCallbackCapturesNextReply() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        var state = defaultBridgeState()
        state.pendingInteractiveCallback = PendingInteractiveCallback(
            callbackId: "callback-1",
            jobId: "job-1",
            jsonRpcId: "70",
            method: "item/tool/requestUserInput",
            recipient: "+1",
            service: "iMessage",
            prompt: "Choose one",
            createdAt: "2026-01-01T00:00:00.000Z",
            expiresAt: "2026-01-01T00:05:00.000Z",
            status: "pending"
        )
        try stores.state.save(state)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "callback-answer", text: "Use option B", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:01.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            now: { Date(timeIntervalSince1970: 1_767_225_602) }
        )

        try await service.initialize()
        try await service.tick()

        let reloaded = try stores.state.load()
        try expect(reloaded.pendingInteractiveCallback?.status == "answered", "pending callback records answered status")
        try expect(reloaded.pendingInteractiveCallback?.responseText == "Use option B", "pending callback records Messages reply text")
        try expect(reloaded.pendingInteractiveCallback?.responseRowId == 1, "pending callback records reply row")
        try expect(reloaded.pendingBatches?.isEmpty != false, "callback reply is not queued as a new prompt batch")
        let replies = await sink.repliesSnapshot()
        try expect(replies.map(\.text) == ["Got it. I captured that reply for the pending Codex prompt."], "callback reply sends visible acknowledgement")
    }

    private static func testPendingInteractiveCallbackCancelAndTimeout() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        var state = defaultBridgeState()
        state.pendingInteractiveCallback = PendingInteractiveCallback(
            callbackId: "callback-cancel",
            method: "item/tool/requestUserInput",
            recipient: "+1",
            service: "iMessage",
            prompt: "Choose one",
            createdAt: "2026-01-01T00:00:00.000Z",
            expiresAt: "2026-01-01T00:05:00.000Z",
            status: "pending"
        )
        try stores.state.save(state)
        let cancelSink = CapturingReplySink()
        let cancelService = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in QueueMessageSource(messages: [
                MessageItem(rowId: 1, guid: "cancel", text: "/cancel", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:01.000Z", attachments: [])
            ]) },
            makeReplySink: { _ in cancelSink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            now: { Date(timeIntervalSince1970: 1_767_225_602) }
        )
        try await cancelService.initialize()
        try await cancelService.tick()
        let canceledState = try stores.state.load()
        try expect(canceledState.pendingInteractiveCallback == nil, "cancel clears pending callback")
        let cancelReplies = await cancelSink.repliesSnapshot()
        try expect(cancelReplies.map(\.text) == ["Canceled the pending Codex prompt."], "cancel callback sends visible reply")

        var timeoutState = canceledState
        timeoutState.lastProcessedRowId = 1
        timeoutState.pendingInteractiveCallback = PendingInteractiveCallback(
            callbackId: "callback-timeout",
            method: "mcpServer/elicitation/request",
            recipient: "+1",
            service: "iMessage",
            prompt: "Confirm",
            createdAt: "2026-01-01T00:00:00.000Z",
            expiresAt: "2026-01-01T00:00:01.000Z",
            status: "pending"
        )
        try stores.state.save(timeoutState)
        let timeoutSink = CapturingReplySink()
        let timeoutService = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in QueueMessageSource(messages: []) },
            makeReplySink: { _ in timeoutSink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            now: { Date(timeIntervalSince1970: 1_767_225_610) }
        )
        try await timeoutService.initialize()
        try await timeoutService.tick()
        let timedOutState = try stores.state.load()
        try expect(timedOutState.pendingInteractiveCallback == nil, "timeout clears pending callback")
        let timeoutReplies = await timeoutSink.repliesSnapshot()
        try expect(timeoutReplies.map(\.text) == ["The pending Codex prompt timed out waiting for your reply."], "timeout sends visible reply")
    }

    private static func testCorruptedStateJsonBacksUpAndDefaults() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        try "{".write(to: paths.statePath, atomically: true, encoding: .utf8)
        let stores = RuntimeStores(paths: paths)

        let state = try stores.state.load()

        try expect(state.lastProcessedRowId == 0, "corrupted state falls back to default state")
        let backups = try FileManager.default.contentsOfDirectory(atPath: paths.stateDir.path)
            .filter { $0.hasPrefix("state.json.corrupt-") }
        try expect(!backups.isEmpty, "corrupted state is backed up for diagnosis")
    }

    private static func testStateRecoveryBackupDiagnosticsReportBackupPath() throws {
        let paths = testPaths()
        try FileManager.default.createDirectory(at: paths.stateDir, withIntermediateDirectories: true)
        let older = paths.stateDir.appendingPathComponent("state.json.corrupt-1000")
        let newer = paths.stateDir.appendingPathComponent("state.json.corrupt-2000")
        try Data("older".utf8).write(to: older)
        try Data("newer".utf8).write(to: newer)

        let backups = recentStateRecoveryBackups(paths: paths, limit: 1)

        try expect(stateRecoveryBackupCount(paths: paths) == 2, "state recovery backup count")
        try expect(backups.map(\.path) == [newer.path], "state recovery diagnostics report latest backup path")
    }

    private static func testLaunchAgentProgramDiagnostics() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let helperPath = paths.tmpDir.appendingPathComponent("Helper With Spaces")
        try Data("#!/bin/sh\n".utf8).write(to: helperPath)
        let plistData = try helperLaunchAgentPlistData(paths: paths, helperExecutable: helperPath)
        try FileManager.default.createDirectory(at: paths.launchAgentsDir, withIntermediateDirectories: true)
        try plistData.write(to: paths.helperLaunchAgentPath)
        let launchctlOutput = """
        gui/501/com.moss.MessagesCodexBridge.Helper = {
            state = running

            program = \(helperPath.path)
            arguments = {
                \(helperPath.path)
            }
        }
        """

        try expect(launchAgentProgramArgument(at: paths.helperLaunchAgentPath) == helperPath.path, "launchagent plist program argument")
        try expect(launchctlProgram(from: launchctlOutput) == helperPath.path, "launchctl loaded program parser")
    }

    private static func testLaunchAgentLoadStateFormatting() throws {
        try expect(LaunchAgentLoadState.loaded.statusText == "loaded", "loaded launch state text")
        try expect(LaunchAgentLoadState.notLoaded.statusText == "not loaded", "not loaded launch state text")
        try expect(LaunchAgentLoadState.error("Bad request.").statusText == "error: Bad request.", "error launch state text includes detail")
        try expect(LaunchAgentLoadState.notLoaded.isLoaded == false, "not loaded launch state is not loaded")
        try expect(LaunchAgentLoadState.loaded.isLoaded, "loaded launch state is loaded")
    }

    private static func testRuntimeExecutableIdentityDiagnostics() throws {
        let paths = testPaths()
        try FileManager.default.createDirectory(at: paths.builtHelperExecutablePath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.installedHelperExecutablePath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("same helper".utf8).write(to: paths.builtHelperExecutablePath)
        try Data("same helper".utf8).write(to: paths.installedHelperExecutablePath)

        let matching = runtimeExecutableIdentityCheck(
            name: "Helper built-vs-installed identity",
            built: paths.builtHelperExecutablePath,
            installed: paths.installedHelperExecutablePath
        )
        try expect(matching.ok, "runtime identity passes for matching executables")
        try expect(matching.detail.contains("match"), "runtime identity reports match")

        try Data("different helper".utf8).write(to: paths.installedHelperExecutablePath)
        let mismatched = runtimeExecutableIdentityCheck(
            name: "Helper built-vs-installed identity",
            built: paths.builtHelperExecutablePath,
            installed: paths.installedHelperExecutablePath
        )
        try expect(!mismatched.ok, "runtime identity fails for mismatched executables")
        try expect(mismatched.detail.contains("mismatch"), "runtime identity reports mismatch")

        try FileManager.default.removeItem(at: paths.builtHelperExecutablePath)
        let notComparable = runtimeExecutableIdentityCheck(
            name: "Helper built-vs-installed identity",
            built: paths.builtHelperExecutablePath,
            installed: paths.installedHelperExecutablePath
        )
        try expect(!notComparable.ok, "runtime identity fails when required built artifact is absent")
        try expect(notComparable.detail.contains("Required comparison executable missing"), "runtime identity explains missing built artifact")
    }

    private static func testBridgeGateChecklistEnumeratesLocalAndTrustedGates() throws {
        let text = bridgeGateChecklistText(context: BridgeGateChecklistContext(
            allowedSender: "+1",
            service: "iMessage",
            hasActiveJob: false,
            hasPendingInteractiveCallback: false,
            hasRecentInboundImage: false,
            hasRecentOutboundImage: false,
            activeBridgeSmokeAutomations: [
                CodexAutomationFileSummary(
                    id: "bridge-smoke-test-active",
                    name: "Bridge Smoke Test Active",
                    status: "ACTIVE",
                    path: "/tmp/bridge-smoke-test-active/automation.toml"
                )
            ],
            liveSmokeResults: [
                LiveSmokeResult(
                    name: "mcp-elicitation-callback",
                    marker: "CODEXMSGCTL_SMOKE_MCP_ELICITATION_CALLBACK_TEST",
                    status: "blocked",
                    detail: "BLOCKED request_user_input is unavailable in Default mode",
                    threadId: "thread-1",
                    turnId: "turn-1",
                    updatedAt: "2026-05-22T13:00:00.000Z"
                )
            ]
        ))
        try expect(text.contains("swift test"), "gate checklist includes authoritative discovered tests")
        try expect(!text.contains("swift run BridgeCoreTests"), "gate checklist does not reference the retired runner")
        try expect(text.contains("swift run codexmsgctl-swift doctor --probe-computer-use"), "gate checklist includes doctor probe")
        try expect(text.contains("swift run codexmsgctl-swift trusted-gates"), "gate checklist includes trusted gate observer")
        try expect(text.contains("swift run codexmsgctl-swift gates --strict"), "gate checklist includes strict gate command")
        try expect(text.contains("swift run codexmsgctl-swift smoke outbound-image-check --recipient +1 --service iMessage"), "gate checklist includes outbound image smoke")
        try expect(text.contains("swift run codexmsgctl-swift smoke bridge-attach --recipient +1 --service iMessage"), "gate checklist includes bridge attach smoke")
        try expect(text.contains("swift run codexmsgctl-swift smoke generated-image --recipient +1 --service iMessage"), "gate checklist includes CLI generated image smoke")
        try expect(text.contains("swift run codexmsgctl-swift smoke edit-image-check --recipient +1 --service iMessage"), "gate checklist includes CLI edit image smoke")
        try expect(text.contains("swift run codexmsgctl-swift smoke app-server-callback"), "gate checklist includes CLI app-server callback smoke")
        try expect(text.contains("swift run codexmsgctl-swift smoke mcp-elicitation-callback"), "gate checklist includes CLI MCP elicitation callback smoke")
        try expect(text.contains("swift run codexmsgctl-swift smoke automation --deactivate-active --dry-run"), "gate checklist includes active smoke automation cleanup dry-run")
        try expect(text.contains("/codex smoke generated-image"), "gate checklist includes generated image smoke")
        try expect(text.contains("/codex smoke edit-image-check"), "gate checklist includes trusted edit image smoke")
        try expect(text.contains("Trusted evidence observer:"), "gate checklist separates trusted evidence observer")
        try expect(text.contains("swift run codexmsgctl-swift trusted-gates --runbook"), "gate checklist includes trusted gate runbook")
        try expect(text.contains("/codex smoke callback, then reply with any short text"), "gate checklist includes two-step trusted callback smoke")
        try expect(text.contains("/codex smoke app-server-callback, then reply to the app-server prompt"), "gate checklist includes real app-server callback smoke")
        try expect(text.contains("/codex smoke mcp-elicitation-callback, then reply to the MCP elicitation prompt"), "gate checklist includes real MCP elicitation callback smoke")
        try expect(text.contains("Live smoke evidence: 1 result(s); latest: mcp-elicitation-callback blocked"), "gate checklist includes live smoke blocker evidence")
        try expect(text.contains("Bridge smoke automations: warning: 1 active bridge smoke automation(s): bridge-smoke-test-active"), "gate checklist includes active smoke automation warning")
        try expect(text.contains("needs trusted inbound image first"), "gate checklist reports inbound image readiness")
        try expect(text.contains("will create a marked outbound image"), "gate checklist reports outbound image readiness")
    }

    private static func testBridgeGateStrictReportFailsOnTrustedAndLiveBlockers() throws {
        let context = BridgeGateChecklistContext(
            allowedSender: "+1",
            service: "iMessage",
            hasActiveJob: false,
            hasPendingInteractiveCallback: false,
            hasRecentInboundImage: true,
            hasRecentOutboundImage: true,
            activeBridgeSmokeAutomations: [
                CodexAutomationFileSummary(
                    id: "bridge-smoke-test-active",
                    name: "Bridge Smoke Test Active",
                    status: "ACTIVE",
                    path: "/tmp/bridge-smoke-test-active/automation.toml"
                )
            ],
            liveSmokeResults: [
                LiveSmokeResult(
                    name: "mcp-elicitation-callback",
                    marker: "MARKER",
                    status: "blocked",
                    detail: "request_user_input is unavailable in Default mode",
                    updatedAt: "2026-05-22T13:00:00.000Z"
                ),
                LiveSmokeResult(
                    name: "chrome",
                    marker: "CHROME_MARKER",
                    status: "blocked",
                    detail: "privileged native pipe bridge is not available; browser-client is not trusted",
                    updatedAt: "2026-05-22T13:01:00.000Z"
                )
            ]
        )
        let report = bridgeGateStrictReport(
            context: context,
            trustedGateEvidence: [
                TrustedGateEvidence(command: "/codex status"),
                TrustedGateEvidence(command: "/codex gates", inboundRowId: 1, outboundRowId: 2, outboundError: 0)
            ]
        )

        try expect(!report.ok, "strict gate report fails while trusted gates or live smokes are open")
        try expect(report.text.contains("Strict gate check failed."), "strict gate report has failure header")
        try expect(report.text.contains("Trusted Messages gates: 1/2 observed; 1 missing inbound; next /codex status (missing-inbound)"), "strict gate report includes trusted gate summary")
        try expect(report.text.contains("Live smoke blockers: mcp-elicitation-callback blocked MARKER request_user_input is unavailable in Default mode"), "strict gate report includes hard live smoke blocker with detail")
        try expect(report.text.contains("Accepted live capability blockers: chrome blocked CHROME_MARKER privileged native pipe bridge is not available"), "strict gate report keeps accepted capability blocker visible")
        try expect(report.text.contains("Bridge smoke automations: warning: 1 active bridge smoke automation(s): bridge-smoke-test-active"), "strict gate report includes active smoke automation warning")
        try expect(report.text.contains("Bridge smoke automation cleanup: swift run codexmsgctl-swift smoke automation --deactivate-active --dry-run"), "strict gate report includes smoke automation cleanup command")
    }

    private static func testBridgeGateStrictReportAcceptsCapabilityBlockersWithEvidence() throws {
        let context = BridgeGateChecklistContext(
            allowedSender: "+1",
            service: "iMessage",
            hasActiveJob: false,
            hasPendingInteractiveCallback: false,
            hasRecentInboundImage: true,
            hasRecentOutboundImage: true,
            liveSmokeResults: [
                LiveSmokeResult(
                    name: "messages-browser",
                    marker: "BROWSER_MARKER",
                    status: "blocked",
                    detail: "Browser is not available: iab",
                    updatedAt: "2026-05-22T13:00:00.000Z"
                ),
                LiveSmokeResult(
                    name: "computer-use-doctor",
                    marker: "CU_MARKER",
                    status: "blocked",
                    detail: "Computer Use server error -10005: cgWindowNotFound",
                    updatedAt: "2026-05-22T13:01:00.000Z"
                )
            ]
        )
        let report = bridgeGateStrictReport(
            context: context,
            trustedGateEvidence: [
                TrustedGateEvidence(command: "/codex status", inboundRowId: 1, outboundRowId: 2, outboundError: 0),
                TrustedGateEvidence(command: "/codex gates", inboundRowId: 3, outboundRowId: 4, outboundError: 0)
            ]
        )

        try expect(report.ok, "strict gate accepts capability blockers when exact blocker evidence is present")
        try expect(report.text.contains("Strict gate check passed."), "strict report passes when only exact capability blockers remain")
        try expect(report.text.contains("Accepted live capability blockers: computer-use-doctor blocked CU_MARKER Computer Use server error -10005: cgWindowNotFound; messages-browser blocked BROWSER_MARKER Browser is not available: iab"), "strict report lists accepted capability blockers")
    }

    private static func testAutomationRequestStartsNormalCodexJob() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-auto", text: "Can we create a new automation? Every morning at 7am, send a small morning digest.", handleId: "+1", service: "iMessage", receivedAt: "2026-05-12T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let backend = CapturingCodexBackend(response: "I'll create that with Codex.")
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: { Date(timeIntervalSince1970: 1_778_640_000) }
        )

        try await service.initialize()
        try await service.tick()
        let replies = try await waitForReplies(sink, count: 1)
        let request = await backend.requestSnapshot()
        let state = try await waitForState(stores, timeout: 3) { noThreadHasActiveJob($0) }

        try expect(replies.first?.text.contains("I'll create that with Codex.") == true, "automation-looking request is answered by normal Codex job")
        try expect(request?.promptText.contains("Can we create a new automation?") == true, "automation-looking request reaches Codex unchanged")
        try expect(request?.promptText.contains("Bridge routing guard:") == false, "automation-looking request has no routing guard")
        try expect(!FileManager.default.fileExists(atPath: paths.codexAutomationsDir.appendingPathComponent("morning-news-and-weather-digest/automation.toml").path), "normal message flow does not create native automation files")
        try expect(state.threads?.contains { $0.codexThreadId == "thread-smoke" } == true, "normal Codex job persists its Codex thread id on the receipt-time slice")
        try expect(state.automationCreationStatus == nil, "normal message flow does not record automation creation status")
        try expect((state.automationRoutes ?? []).isEmpty, "normal message flow does not create automation routes")
    }

    private static func testCodexAutomationsReportsCreationInProgress() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        var state = defaultBridgeState()
        state.automationCreationStatus = AutomationCreationStatus(
            name: "Bridge Smoke Test",
            sourceRowId: 725,
            sourceGuid: "guid-smoke",
            phase: "creating",
            updatedAt: "2026-05-22T00:00:00.000Z"
        )
        try stores.state.save(state)
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in QueueMessageSource(messages: []) },
            makeReplySink: { _ in CapturingReplySink() },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "unused") }
        )

        try await service.initialize()
        let text = service.runLocalCommand("/codex automations")

        try expect(text.contains("Automation creation creating: Bridge Smoke Test"), "/codex automations reports in-flight creation")
        try expect(text.contains("Source row: 725"), "/codex automations includes source row")
    }

    private static func testCodexAutomationsReportsConfirmedCreationEvidence() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        var state = defaultBridgeState()
        state.automationCreationStatus = AutomationCreationStatus(
            automationId: "bridge-smoke-test",
            name: "Bridge Smoke Test",
            sourceRowId: 725,
            sourceGuid: "guid-smoke",
            phase: "confirmed",
            createdFilePath: "/Users/moss/.codex/automations/bridge-smoke-test/automation.toml",
            routeStatus: "route persisted",
            confirmationSendStatus: "text dbObserved; db row 999",
            updatedAt: "2026-05-22T00:00:00.000Z"
        )
        state.automationRoutes = [
            CodexAutomationRoute(
                automationId: "bridge-smoke-test",
                name: "Bridge Smoke Test",
                recipient: "+1",
                service: "iMessage",
                createdFromGuid: "guid-smoke",
                createdFromRowId: 725,
                createdAt: "2026-05-22T00:00:00.000Z"
            )
        ]
        try writeAutomationToml(
            id: "bridge-smoke-test",
            name: "Bridge Smoke Test",
            status: "ACTIVE",
            paths: paths
        )
        try stores.state.save(state)
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in QueueMessageSource(messages: []) },
            makeReplySink: { _ in CapturingReplySink() },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "unused") }
        )

        try await service.initialize()
        let text = service.runLocalCommand("/codex automations")

        try expect(text.contains("Automation creation confirmed: Bridge Smoke Test"), "/codex automations reports confirmed creation")
        try expect(text.contains("Created file: /Users/moss/.codex/automations/bridge-smoke-test/automation.toml"), "/codex automations includes confirmed file")
        try expect(text.contains("Confirmation send: text dbObserved; db row 999"), "/codex automations includes confirmation send evidence")
        try expect(text.contains("Bridge smoke automations: warning: 1 active bridge smoke automation(s): bridge-smoke-test"), "/codex automations includes active smoke automation warning")
        try expect(text.contains("Codex automation routes:"), "/codex automations still lists routes")
    }

    private static func testNormalTickForwardsCompletedAutomationSessions() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        try stores.state.save(BridgeState(
            lastProcessedGuid: nil,
            lastProcessedRowId: 0,
            pendingBatch: nil,
            activeJob: nil,
            codexSession: CodexSessionState(),
            automationRoutes: [
                CodexAutomationRoute(
                    automationId: "morning-news-and-weather-digest",
                    name: "Morning News and Weather Digest",
                    recipient: "+1",
                    service: "iMessage",
                    createdFromGuid: "guid-auto",
                    createdFromRowId: 1,
                    createdAt: "2026-05-12T00:00:00.000Z"
                )
            ]
        ))
        try writeAutomationSessionFixture(paths: paths)
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in QueueMessageSource(messages: []) },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "unused") },
            now: { Date(timeIntervalSince1970: 1_778_650_000) }
        )

        try await service.initialize()
        try await service.tick()
        try await service.tick()

        let replies = await sink.repliesSnapshot()
        // v0.9.1: pinned automation threads are always tagged (provenance).
        try expect(replies.map(\.text) == ["【morning-news-and-weather-digest】 Morning Digest\nBring an umbrella."], "normal tick forwards completed routed automation sessions")
        let state = try stores.state.load()
        let route = try expectRoute(state.automationRoutes?.first)
        try expect(route.lastSeenSessionId == "019e20ff-4dca-7571-9425-0713bddb0d73", "normal tick records seen automation session")
        try expect(route.lastDeliveredSessionId == "019e20ff-4dca-7571-9425-0713bddb0d73", "normal tick records delivered automation session")
    }

    private static func testAutomationForwardOnceSidecar() async throws {
        let emptyPaths = testPaths()
        try ensureRuntimeDirectories(emptyPaths)
        let emptyStores = RuntimeStores(paths: emptyPaths)
        try emptyStores.config.save(defaultBridgeConfig(paths: emptyPaths, codexCommand: "/bin/echo"))
        let emptySink = CapturingReplySink()
        let emptyResult = try await forwardCompletedAutomationRunsOnce(
            paths: emptyPaths,
            stores: emptyStores,
            replySink: emptySink,
            now: Date(timeIntervalSince1970: 1_778_650_000),
            maximumFilesToRead: 10
        )
        try expect(emptyResult.forwardedCount == 0, "sidecar forwards nothing when no routes exist")
        try expect(emptyResult.scan.readFileCount == 0, "sidecar does not scan sessions when no routes exist")

        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        try stores.state.save(BridgeState(
            lastProcessedGuid: nil,
            lastProcessedRowId: 0,
            pendingBatch: nil,
            activeJob: nil,
            codexSession: CodexSessionState(),
            automationRoutes: [
                CodexAutomationRoute(
                    automationId: "morning-news-and-weather-digest",
                    name: "Morning News and Weather Digest",
                    recipient: "+1",
                    service: "iMessage",
                    createdFromGuid: "guid-auto",
                    createdFromRowId: 1,
                    createdAt: "2026-05-12T00:00:00.000Z"
                )
            ]
        ))
        try writeAutomationSessionFixture(paths: paths)

        let cappedSink = CapturingReplySink()
        let cappedResult = try await forwardCompletedAutomationRunsOnce(
            paths: paths,
            stores: stores,
            replySink: cappedSink,
            now: Date(timeIntervalSince1970: 1_778_650_000),
            maximumFilesToRead: 0
        )
        try expect(cappedResult.forwardedCount == 0, "sidecar honors max-files cap")
        try expect(cappedResult.scan.readFileCount == 0, "sidecar reads no files when capped at zero")
        let cappedReplies = await cappedSink.repliesSnapshot()
        try expect(cappedReplies.isEmpty, "sidecar sends no replies when capped before reading")

        let sink = CapturingReplySink()
        let result = try await forwardCompletedAutomationRunsOnce(
            paths: paths,
            stores: stores,
            replySink: sink,
            now: Date(timeIntervalSince1970: 1_778_650_000),
            maximumFilesToRead: 10
        )
        let replies = await sink.repliesSnapshot()
        try expect(result.forwardedCount == 1, "sidecar forwards one completed automation run")
        try expect(result.scan.readFileCount == 1, "sidecar scans within bounded file limit")
        try expect(replies.map(\.text) == ["Morning Digest\nBring an umbrella."], "sidecar forwards completed automation final answer")
        let state = try stores.state.load()
        let route = try expectRoute(state.automationRoutes?.first)
        try expect(route.lastSeenSessionId == "019e20ff-4dca-7571-9425-0713bddb0d73", "sidecar records seen session")
        try expect(route.lastDeliveredSessionId == "019e20ff-4dca-7571-9425-0713bddb0d73", "sidecar records delivered session")

        let repeatSink = CapturingReplySink()
        let repeatResult = try await forwardCompletedAutomationRunsOnce(
            paths: paths,
            stores: stores,
            replySink: repeatSink,
            now: Date(timeIntervalSince1970: 1_778_650_010),
            maximumFilesToRead: 10
        )
        try expect(repeatResult.forwardedCount == 0, "sidecar does not redeliver an already delivered route")
        let repeatReplies = await repeatSink.repliesSnapshot()
        try expect(repeatReplies.isEmpty, "already delivered route produces no sidecar reply")
    }

    private static func testCompletedAutomationScanUsesDeliveredSessionLowerBound() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let route = CodexAutomationRoute(
            automationId: "morning-news-and-weather-digest",
            name: "Morning News and Weather Digest",
            recipient: "+1",
            service: "iMessage",
            createdFromGuid: "guid-auto",
            createdFromRowId: 1,
            createdAt: "2026-05-12T00:00:00.000Z",
            lastSeenSessionId: "019e20ff-4dca-7571-9425-0713bddb0d73",
            lastDeliveredSessionId: "019e20ff-4dca-7571-9425-0713bddb0d73",
            lastDeliveredAt: "2026-05-13T11:05:16.869Z"
        )
        let dir = paths.codexSessionsDir.appendingPathComponent("2026/05/13")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let oldPayload = Data(repeating: 120, count: 64 * 1024)
        for index in 0..<80 {
            let sessionId = String(format: "019e20fe-0000-7000-8000-%012x", index)
            let file = dir.appendingPathComponent("rollout-2026-05-13T06-59-\(String(format: "%02d", index % 60))-\(sessionId).jsonl")
            try oldPayload.write(to: file, options: .atomic)
        }

        let newSessionId = "019e2100-0000-7000-8000-000000000001"
        let newFile = dir.appendingPathComponent("rollout-2026-05-13T07-06-00-\(newSessionId).jsonl")
        let newPayload = Data("""
        {"timestamp":"2026-05-13T11:06:00.000Z","type":"session_meta","payload":{"id":"\(newSessionId)"}}
        {"timestamp":"2026-05-13T11:06:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"Automation ID: morning-news-and-weather-digest"}}
        {"timestamp":"2026-05-13T11:06:02.000Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Fresh digest"}}

        """.utf8)
        try newPayload.write(to: newFile, options: .atomic)

        let scan = completedCodexAutomationRunScan(
            in: paths.codexSessionsDir,
            routes: [route],
            options: CodexAutomationScanOptions(
                maximumFilesToRead: 1
            )
        )

        try expect(scan.candidateFileCount == 81, "scan sees all candidate rollout files")
        try expect(scan.skippedFileCount == 80, "scan skips delivered historical sessions without reading them")
        try expect(scan.readFileCount == 1, "scan reads only the new session inside the read budget")
        try expect(scan.runs.map(\.sessionId) == [newSessionId], "scan finds new automation result after lower bound")
        try expect(scan.runs.first?.message == "Fresh digest", "scan parses fresh automation message")
    }

    private static func testHeartbeatAutomationScanIgnoresLaterNormalTurns() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let route = CodexAutomationRoute(
            automationId: "morning-news-and-weather-digest",
            name: "Morning News and Weather Digest",
            recipient: "+1",
            service: "iMessage",
            createdFromGuid: nil,
            createdFromRowId: nil,
            createdAt: "2026-06-04T00:00:00.000Z"
        )
        let sessionId = "019e93e4-8d75-7ad3-aef7-0d7610c25fdf"
        let dir = paths.codexSessionsDir.appendingPathComponent("2026/06/04")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("rollout-2026-06-04T14-28-09-\(sessionId).jsonl")
        let data = Data("""
        {"timestamp":"2026-06-04T18:00:00.000Z","type":"session_meta","payload":{"id":"\(sessionId)"}}
        {"timestamp":"2026-06-04T18:00:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"Can you change the automation?"}}
        {"timestamp":"2026-06-04T18:00:02.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-normal-before","last_agent_message":"Normal setup reply"}}
        {"timestamp":"2026-06-04T18:01:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"Automation: Morning News and Weather Digest\\nAutomation ID: morning-news-and-weather-digest"}}
        {"timestamp":"2026-06-04T18:01:02.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-digest","last_agent_message":"Morning Digest\\nBring sunglasses.\\n::inbox-item{title=\\"Morning digest\\" summary=\\"Review highlights\\"}"}}
        {"timestamp":"2026-06-04T18:02:01.000Z","type":"event_msg","payload":{"type":"user_message","message":"Thanks, and one more normal question."}}
        {"timestamp":"2026-06-04T18:02:02.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-normal-after","last_agent_message":"Normal follow-up reply"}}

        """.utf8)
        try data.write(to: file, options: .atomic)

        let scan = completedCodexAutomationRunScan(
            in: paths.codexSessionsDir,
            routes: [route],
            options: CodexAutomationScanOptions(maximumFilesToRead: 10)
        )

        try expect(scan.runs.count == 1, "heartbeat scan finds only the automation turn")
        try expect(scan.runs.first?.sessionId == "\(sessionId)#turn-digest", "heartbeat scan records a turn-scoped delivery id")
        try expect(scan.runs.first?.message == "Morning Digest\nBring sunglasses.", "heartbeat scan forwards the digest text only")

        let deliveredRoute = CodexAutomationRoute(
            automationId: "morning-news-and-weather-digest",
            name: "Morning News and Weather Digest",
            recipient: "+1",
            service: "iMessage",
            createdFromGuid: nil,
            createdFromRowId: nil,
            createdAt: "2026-06-04T00:00:00.000Z",
            lastSeenSessionId: "\(sessionId)#turn-previous",
            lastDeliveredSessionId: "\(sessionId)#turn-previous",
            lastDeliveredAt: "2026-06-03T11:00:00.000Z"
        )
        let scanAfterSameSessionDelivery = completedCodexAutomationRunScan(
            in: paths.codexSessionsDir,
            routes: [deliveredRoute],
            options: CodexAutomationScanOptions(maximumFilesToRead: 1)
        )
        try expect(scanAfterSameSessionDelivery.readFileCount == 1, "heartbeat scan rereads current session after a prior turn delivery")
        try expect(scanAfterSameSessionDelivery.runs.first?.sessionId == "\(sessionId)#turn-digest", "heartbeat scan can find a later turn in the same session")
    }

    private static func testTerminateProcessTreeIncludesRoot() throws {
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let process = Process()
        let childPidFile = FileManager.default.temporaryDirectory.appendingPathComponent("BridgeFocusedProcess-\(UUID().uuidString).pid")
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "/bin/sleep 60 & echo $! > '\(childPidFile.path)'; wait"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        janitor.register(process.processIdentifier)
        defer {
            if process.isRunning { process.terminate() }
        }
        Thread.sleep(forTimeInterval: 0.2)
        if let childText = try? String(contentsOf: childPidFile, encoding: .utf8),
           let childPid = Int32(childText.trimmingCharacters(in: .whitespacesAndNewlines)) {
            janitor.register(childPid)
        }

        let result = terminateProcessTree(rootPid: process.processIdentifier)

        try expect(result.rootPid == process.processIdentifier, "process cleanup records root pid")
        try expect(result.terminatedPids.contains(process.processIdentifier), "process cleanup terminates root pid")
    }

    private static func testOrdinaryTextDuringActiveJobQueuesNextBatchWhileCodexStatusCutsThrough() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        let db = try makeSmokeMessagesDb(paths: paths)
        config.messagesDbPath = db.path
        config.batchWindowMs = 10_000
        config.allowedSender = "+1"
        try stores.config.save(config)
        try writeCapabilityCache(paths: paths)
        try stores.state.save(BridgeState(
            lastProcessedGuid: nil,
            lastProcessedRowId: 0,
            pendingBatch: nil,
            activeJob: ActiveJob(
                jobId: "job-1",
                guid: "active",
                rowId: 1,
                type: "promptBatch",
                receivedAt: "2026-05-09T00:00:00.000Z",
                promptPreview: "active work",
                recipient: "+1",
                service: "iMessage",
                startedAt: "2026-05-09T00:00:00.000Z",
                lastProgressAt: "2026-05-09T00:00:02.000Z",
                lastUserUpdateAt: nil,
                lastEventAt: nil,
                codexPid: ProcessInfo.processInfo.processIdentifier,
                codexSessionId: "thread-active",
                outputPath: nil,
                sessionLogPath: nil,
                status: "running",
                lastObservedSummary: "Running command.",
                permissionRecoveryAttempts: 0,
                waitingForPermissionSince: nil,
                lastPermissionEventId: nil
            ),
            codexSession: CodexSessionState(sessionId: "thread-active", startedAt: nil, lastPromptAt: "2026-05-09T00:00:00.000Z", lastCompletedAt: nil, expiresAt: nil, lastErrorAt: nil)
        ))

        let source = QueueMessageSource(messages: [
            message(rowId: 10, text: "ordinary follow up"),
            message(rowId: 11, text: "/codex status")
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "unused") },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()

        let state = try stores.state.load()
        // The command finalizes the pending batch into the job queue. Fixed
        // receipt-time routing creates its own slice, which may run beside a
        // legacy active task under the existing concurrency ceiling.
        try expect(state.pendingBatches?.isEmpty != false, "ordinary active-job text leaves no sticky re-queued batch")
        try expect(state.thread(forKey: "slice-2026-05-08-night") != nil, "ordinary text creates its deterministic receipt-time slice")
        try expect((state.threads ?? []).count == 2, "the slice starts independently while the legacy job runs")
        try expect(state.thread(forKey: "main")?.activeJob?.jobId == "job-1", "running job is untouched by the queued follow-up")
        let replies = await sink.repliesSnapshot()
        try expect(replies.contains { $0.text.contains("Codex bridge status:") }, "status command cuts through the active job")
        try expect(!replies.contains { $0.text.contains(steeringQueuedAckText) }, "an independent slice does not emit a same-thread queue ack")
        let reply = try expectReply(replies.first { $0.text.contains("Codex bridge status:") })
        try expect(reply.text.contains("Codex bridge status:"), "status reply header")
        try expect(reply.text.contains("Active job: running"), "status reply active job")
        try expect(reply.text.contains("Recent media: 0 ref(s)"), "status reply summarizes media instead of dumping refs")
        try expect(reply.text.contains("Use /codex status verbose for full diagnostics."), "status reply points to verbose diagnostics")
        try expect(!reply.text.contains("Latest Codex progress: Running command."), "status reply is concise by default")
        try expect(reply.text.contains("Trusted Messages gates: 0/17 observed; 17 missing inbound; next /codex status (missing-inbound)"), "status reply summarizes trusted gate evidence")
    }

    private static func expectReply(_ reply: CapturingReplySink.Reply?) throws -> CapturingReplySink.Reply {
        guard let reply else {
            throw TestFailure(description: "Expected captured reply")
        }
        return reply
    }

    private static func expectRoute(_ route: CodexAutomationRoute?) throws -> CodexAutomationRoute {
        guard let route else {
            throw TestFailure(description: "Expected automation route")
        }
        return route
    }
}
}
