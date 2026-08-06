@testable import BridgeCore
import Foundation
import Testing

extension BridgeCoreFocusedTests {
@Suite("State ownership and scheduling")
struct FocusedStateOwnershipTests {
    @Test
    static func focusedChecks() async throws {
        try testBridgeStateSavePreservesConcurrentAutomationFields()
        try testBridgeStateSaveKeepsAutomationDeliveryCursorPaired()
        try testBridgeStateSaveMergesSameActiveJobDetails()
        try testBridgeStateUpdateSerializesSeparateStoreInstances()
        try testBridgeStateBoxSerializesConcurrentMutations()
        try testBridgeServiceSessionAndJobStartMutationsUseStateOwner()
        try testBridgeServiceAutomationMutationsUseStateOwner()
        try testBridgeServiceBatchAndCallbackMutationsUseStateOwner()
        try testBridgeJobQueuePrioritizesCutThroughJobs()
        try testBridgeServiceUsesJobQueueOwner()
    }

    private static func expectRoute(_ route: CodexAutomationRoute?) throws -> CodexAutomationRoute {
        guard let route else {
            throw TestFailure(description: "Expected automation route")
        }
        return route
    }

    private static func testBridgeStateSavePreservesConcurrentAutomationFields() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var existing = defaultBridgeState()
        existing.automationRoutes = [
            CodexAutomationRoute(
                automationId: "bridge-smoke-test",
                name: "Bridge Smoke Test",
                recipient: "+1",
                service: "iMessage",
                createdFromGuid: "guid-1",
                createdFromRowId: 42,
                createdAt: "2026-05-22T07:00:00.000Z"
            )
        ]
        existing.automationCreationStatus = AutomationCreationStatus(
            automationId: "bridge-smoke-test",
            name: "Bridge Smoke Test",
            phase: "confirmed",
            createdFilePath: "/tmp/automation.toml",
            routeStatus: "route persisted",
            confirmationSendStatus: "verified",
            updatedAt: "2026-05-22T07:00:00.000Z"
        )
        existing.recentMediaRefs = [
            RecentMediaRef(
                direction: "inbound",
                rowId: 43,
                handleId: "+1",
                service: "iMessage",
                path: "/tmp/source.png",
                transferName: "source.png",
                kind: "image",
                createdAt: "2026-05-22T07:01:00.000Z",
                exists: true
            )
        ]
        existing.liveSmokeResults = [
            LiveSmokeResult(
                name: "chrome",
                marker: "SMOKE_CHROME",
                status: "blocked",
                detail: "browser-client is not trusted",
                threadId: "thread-smoke",
                turnId: "turn-smoke",
                updatedAt: "2026-05-22T07:01:30.000Z"
            )
        ]
        existing.pendingInteractiveCallback = PendingInteractiveCallback(
            callbackId: "callback-1",
            jobId: "job-1",
            jsonRpcId: "70",
            method: "item/tool/requestUserInput",
            recipient: "+1",
            service: "iMessage",
            prompt: "Choose one",
            createdAt: "2026-05-22T07:02:00.000Z",
            expiresAt: "2026-05-22T07:07:00.000Z",
            status: "pending"
        )
        existing.lastOutboundSend = OutboundSendRecord(
            attemptId: "send-1",
            kind: "attachment",
            recipient: "+1",
            service: "iMessage",
            artifact: "/tmp/probe.png",
            status: "dbObserved",
            startedAt: "2026-05-22T07:03:00.000Z",
            completedAt: "2026-05-22T07:03:01.000Z",
            retryable: false,
            evidence: OutboundDeliveryEvidence(transport: "AppleScript+MessagesDB", dbRowId: 44, dbError: 0, transferState: 5, dateDelivered: 0),
            error: nil
        )
        try stores.state.save(existing)

        var staleTickState = defaultBridgeState()
        staleTickState.lastProcessedRowId = 99
        staleTickState.lastProcessedGuid = "newer-message-guid"
        try stores.state.save(staleTickState)

        let reloaded = try stores.state.load()
        try expect(reloaded.lastProcessedRowId == 99, "state save keeps incoming cursor fields")
        try expect(reloaded.automationRoutes?.contains(where: { $0.automationId == "bridge-smoke-test" && $0.createdFromRowId == 42 }) == true, "state save preserves concurrent automation route")
        try expect(reloaded.automationCreationStatus?.automationId == "bridge-smoke-test", "state save preserves concurrent automation creation status")
        try expect(reloaded.recentMediaRefs?.contains(where: { $0.rowId == 43 && $0.path == "/tmp/source.png" }) == true, "state save preserves concurrent recent media refs")
        try expect(recentMediaRefsStatusText(reloaded.recentMediaRefs ?? []).contains("source.png"), "recent media status exposes latest image ref")
        try expect(reloaded.liveSmokeResults?.contains(where: { $0.name == "chrome" && $0.marker == "SMOKE_CHROME" }) == true, "state save preserves concurrent live smoke results")
        try expect(liveSmokeResultsStatusText(reloaded.liveSmokeResults ?? []).contains("browser-client is not trusted"), "live smoke status exposes persisted blocker")
        try expect(reloaded.pendingInteractiveCallback?.callbackId == "callback-1", "state save preserves non-terminal pending interactive callback")
        try expect(reloaded.lastOutboundSend?.attemptId == "send-1", "state save preserves concurrent outbound send evidence")

        if var completed = reloaded.pendingInteractiveCallback {
            var terminalState = reloaded
            completed.status = "completed"
            terminalState.pendingInteractiveCallback = completed
            try stores.state.save(terminalState)
        }
        var clearState = try stores.state.load()
        clearState.pendingInteractiveCallback = nil
        try stores.state.save(clearState)
        let cleared = try stores.state.load()
        try expect(cleared.pendingInteractiveCallback == nil, "terminal pending interactive callback can be cleared")

        var inFlight = cleared
        inFlight.lastOutboundSend = OutboundSendRecord(
            attemptId: "send-2",
            kind: "text",
            recipient: "+1",
            service: "iMessage",
            artifact: nil,
            body: "hello",
            status: "sending",
            startedAt: "2026-05-22T07:04:00.000Z"
        )
        try stores.state.save(inFlight)
        var completedSend = cleared
        completedSend.lastOutboundSend = OutboundSendRecord(
            attemptId: "send-2",
            kind: "text",
            recipient: "+1",
            service: "iMessage",
            artifact: nil,
            body: "hello",
            status: "dbObserved",
            startedAt: "2026-05-22T07:04:00.000Z",
            completedAt: "2026-05-22T07:04:01.000Z",
            evidence: OutboundDeliveryEvidence(transport: "AppleScript+MessagesDB", dbRowId: 45, dbError: 0)
        )
        try stores.state.save(completedSend)
        let completedOutbound = try stores.state.load()
        try expect(completedOutbound.lastOutboundSend?.status == "dbObserved", "state save keeps higher-ranked outbound send status for same attempt")
        var staleSendUpdate = completedOutbound
        staleSendUpdate.lastOutboundSend = inFlight.lastOutboundSend
        try stores.state.save(staleSendUpdate)
        let preservedOutbound = try stores.state.load()
        try expect(preservedOutbound.lastOutboundSend?.status == "dbObserved", "stale outbound send update cannot downgrade completed evidence")
    }

    private static func testBridgeStateSaveKeepsAutomationDeliveryCursorPaired() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var existing = defaultBridgeState()
        existing.automationRoutes = [
            CodexAutomationRoute(
                automationId: "morning-news-and-weather-digest",
                name: "Morning News and Weather Digest",
                recipient: "+1",
                service: "iMessage",
                createdFromGuid: nil,
                createdFromRowId: nil,
                createdAt: "2026-05-13T00:00:00.000Z",
                lastSeenSessionId: "old-session",
                lastDeliveredSessionId: "old-session",
                lastDeliveredAt: "2026-05-22T11:00:00.000Z"
            )
        ]
        try stores.state.save(existing)

        var incoming = defaultBridgeState()
        incoming.automationRoutes = [
            CodexAutomationRoute(
                automationId: "morning-news-and-weather-digest",
                name: "Morning News and Weather Digest",
                recipient: "+1",
                service: "iMessage",
                createdFromGuid: nil,
                createdFromRowId: nil,
                createdAt: "2026-05-13T00:00:00.000Z",
                lastSeenSessionId: "new-session#turn",
                lastDeliveredSessionId: "new-session#turn",
                lastDeliveredAt: "2026-06-04T11:01:36.527Z"
            )
        ]
        try stores.state.save(incoming)

        let route = try expectRoute(stores.state.load().automationRoutes?.first)
        try expect(route.lastDeliveredAt == "2026-06-04T11:01:36.527Z", "automation route keeps latest delivered timestamp")
        try expect(route.lastDeliveredSessionId == "new-session#turn", "automation route keeps session id paired with latest timestamp")
        try expect(route.lastSeenSessionId == "new-session#turn", "automation route keeps seen id paired with latest timestamp")
    }

    private static func testBridgeStateSaveMergesSameActiveJobDetails() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        // The same-job field merge now happens inside the owning registry
        // thread (the retired top-level mirror simply carries forward).
        var existing = defaultBridgeState()
        var existingThread = BridgeThread.forTesting(key: "main")
        existingThread.lastActivityAt = "2026-05-22T08:00:02.000Z"
        existingThread.activeJob = ActiveJob(
            jobId: "job-1",
            guid: "guid-1",
            rowId: 1,
            type: "promptBatch",
            receivedAt: "2026-05-22T08:00:00.000Z",
            promptPreview: "do work",
            recipient: "+1",
            service: "iMessage",
            startedAt: "2026-05-22T08:00:00.000Z",
            lastProgressAt: "2026-05-22T08:00:02.000Z",
            lastUserUpdateAt: nil,
            lastEventAt: "2026-05-22T08:00:02.000Z",
            codexPid: 123,
            codexSessionId: "thread-1",
            codexTurnId: "turn-1",
            outputPath: "/tmp/output.txt",
            sessionLogPath: "/tmp/session.jsonl",
            status: "running",
            lastObservedSummary: "Started tool call.",
            permissionRecoveryAttempts: 1,
            waitingForPermissionSince: "2026-05-22T08:00:03.000Z",
            lastPermissionEventId: "event-1"
        )
        existing.upsertThread(existingThread)
        try stores.state.save(existing)

        var incoming = defaultBridgeState()
        var incomingThread = BridgeThread.forTesting(key: "main")
        incomingThread.lastActivityAt = "2026-05-22T08:00:04.000Z"
        incomingThread.activeJob = ActiveJob(
            jobId: "job-1",
            guid: "guid-1",
            rowId: 1,
            type: "promptBatch",
            receivedAt: "2026-05-22T08:00:00.000Z",
            promptPreview: "do work",
            recipient: "+1",
            service: "iMessage",
            startedAt: "2026-05-22T08:00:00.000Z",
            lastProgressAt: "2026-05-22T08:00:04.000Z",
            lastUserUpdateAt: nil,
            lastEventAt: "2026-05-22T08:00:04.000Z",
            codexPid: nil,
            codexSessionId: nil,
            codexTurnId: nil,
            outputPath: nil,
            sessionLogPath: nil,
            status: "running",
            lastObservedSummary: "Waiting for final answer.",
            permissionRecoveryAttempts: 0,
            waitingForPermissionSince: nil,
            lastPermissionEventId: nil
        )
        incoming.upsertThread(incomingThread)
        try stores.state.save(incoming)

        let merged = try stores.state.load().thread(forKey: "main")?.activeJob
        try expect(merged?.codexPid == 123, "same active job merge preserves process id")
        try expect(merged?.codexSessionId == "thread-1", "same active job merge preserves thread id")
        try expect(merged?.codexTurnId == "turn-1", "same active job merge preserves turn id")
        try expect(merged?.outputPath == "/tmp/output.txt", "same active job merge preserves output path")
        try expect(merged?.lastProgressAt == "2026-05-22T08:00:04.000Z", "same active job merge keeps latest progress timestamp")
        try expect(merged?.lastObservedSummary == "Waiting for final answer.", "same active job merge keeps latest summary")
        try expect(merged?.permissionRecoveryAttempts == 1, "same active job merge keeps highest recovery attempts")
        try expect(merged?.waitingForPermissionSince == "2026-05-22T08:00:03.000Z", "same active job merge preserves permission wait timestamp")

        var clear = try stores.state.load()
        _ = clear.updateThread(key: "main", now: Date()) { $0.activeJob = nil }
        try stores.state.save(clear)
        let cleared = try stores.state.load()
        try expect(cleared.thread(forKey: "main")?.activeJob == nil, "active job merge still allows terminal clear")
    }

    private static func testBridgeStateUpdateSerializesSeparateStoreInstances() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let routeStore = RuntimeStores(paths: paths).state
        let mediaStore = RuntimeStores(paths: paths).state
        try routeStore.save(defaultBridgeState())

        let start = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        let errors = ConcurrentErrorRecorder()

        group.enter()
        DispatchQueue.global().async {
            start.wait()
            do {
                try routeStore.update { state in
                    state.automationRoutes = [
                        CodexAutomationRoute(
                            automationId: "serialized-route",
                            name: "Serialized Route",
                            recipient: "+1",
                            service: "iMessage",
                            createdFromGuid: "route-guid",
                            createdFromRowId: 100,
                            createdAt: "2026-05-22T09:00:00.000Z"
                        )
                    ]
                    Thread.sleep(forTimeInterval: 0.05)
                }
            } catch {
                errors.record(error)
            }
            group.leave()
        }

        group.enter()
        DispatchQueue.global().async {
            start.wait()
            do {
                try mediaStore.update { state in
                    state.recentMediaRefs = [
                        RecentMediaRef(
                            direction: "inbound",
                            rowId: 101,
                            handleId: "+1",
                            service: "iMessage",
                            path: "/tmp/serialized-source.png",
                            transferName: "serialized-source.png",
                            kind: "image",
                            createdAt: "2026-05-22T09:00:01.000Z",
                            exists: true
                        )
                    ]
                }
            } catch {
                errors.record(error)
            }
            group.leave()
        }

        start.signal()
        start.signal()
        try expect(group.wait(timeout: .now() + 5) == .success, "concurrent state updates complete")
        try expect(errors.isEmpty, "concurrent state updates do not throw")

        let reloaded = try routeStore.load()
        try expect(reloaded.automationRoutes?.contains(where: { $0.automationId == "serialized-route" }) == true, "serialized update keeps automation route")
        try expect(reloaded.recentMediaRefs?.contains(where: { $0.path == "/tmp/serialized-source.png" }) == true, "serialized update keeps media ref")
    }

    private static func testBridgeStateBoxSerializesConcurrentMutations() throws {
        let box = BridgeStateBox(defaultBridgeState())
        let queue = DispatchQueue(label: "BridgeStateBoxTests", attributes: .concurrent)
        let group = DispatchGroup()
        for index in 0..<50 {
            group.enter()
            queue.async {
                box.mutate { state in
                    state.lastProcessedRowId = max(state.lastProcessedRowId, Int64(index))
                    var refs = state.recentMediaRefs ?? []
                    refs.append(RecentMediaRef(
                        direction: "inbound",
                        rowId: Int64(index),
                        handleId: "+1",
                        service: "iMessage",
                        path: "/tmp/box-\(index).png",
                        transferName: "box-\(index).png",
                        kind: "image",
                        createdAt: "2026-05-22T00:00:\(String(format: "%02d", index % 60)).000Z",
                        exists: true
                    ))
                    state.recentMediaRefs = refs
                }
                group.leave()
            }
        }
        group.wait()
        let snapshot = box.snapshot()
        try expect(snapshot.lastProcessedRowId == 49, "state box preserves max row id across concurrent mutations")
        try expect(snapshot.recentMediaRefs?.count == 50, "state box preserves every concurrent media ref mutation")
    }

    private static func testBridgeServiceSessionAndJobStartMutationsUseStateOwner() throws {
        let sourcePath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/BridgeCore/BridgeService.swift")
        let source = try String(contentsOf: sourcePath, encoding: .utf8)
        let forbidden = [
            "state.codexSession.lastPromptAt =",
            "state.activeJob = ActiveJob(",
            "state.codexSession.lastCompletedAt =",
            "state.codexSession.lastErrorAt =",
            "state.codexSession = CodexSessionState(",
            "state.codexSession.sessionId = result.sessionId",
            "state.codexSession.expiresAt ="
        ]
        for pattern in forbidden {
            try expect(!source.contains(pattern), "BridgeService session/job-start mutation should use state owner instead of direct pattern \(pattern)")
        }
    }

    private static func testBridgeServiceAutomationMutationsUseStateOwner() throws {
        let sourcePath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/BridgeCore/BridgeService.swift")
        let source = try String(contentsOf: sourcePath, encoding: .utf8)
        let forbidden = [
            "state.automationCreationStatus =",
            "state.automationRoutes =",
            "state.automationRoutes?[index].lastSeenSessionId =",
            "state.automationRoutes?[index].lastDeliveredSessionId =",
            "state.automationRoutes?[index].lastDeliveredAt ="
        ]
        for pattern in forbidden {
            try expect(!source.contains(pattern), "BridgeService automation mutation should use state owner instead of direct pattern \(pattern)")
        }
    }

    private static func testBridgeServiceBatchAndCallbackMutationsUseStateOwner() throws {
        let sourcePath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/BridgeCore/BridgeService.swift")
        let source = try String(contentsOf: sourcePath, encoding: .utf8)
        let forbidden = [
            "state.pendingBatch =",
            "state.pendingBatch?.items.append",
            "state.pendingBatch?.deadlineAt =",
            "state.pendingInteractiveCallback = callback",
            "state.pendingInteractiveCallback = nil"
        ]
        for pattern in forbidden {
            try expect(!source.contains(pattern), "BridgeService batch/callback mutation should use state owner instead of direct pattern \(pattern)")
        }
    }

    private static func testBridgeJobQueuePrioritizesCutThroughJobs() throws {
        let queue = BridgeJobQueue()
        let prompt = PendingBatch(
            handleId: "+1",
            service: "iMessage",
            startedAt: "2026-01-01T00:00:00.000Z",
            deadlineAt: "2026-01-01T00:00:01.000Z",
            items: [
                MessageItem(rowId: 1, guid: "prompt", text: "ordinary", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
            ]
        )
        let command = MessageItem(rowId: 2, guid: "command", text: "/codex status", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        let callback = MessageItem(rowId: 3, guid: "callback", text: "answer", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])

        queue.enqueuePromptBatch(prompt)
        queue.enqueueLocalCommand("/codex", command)
        queue.enqueueInteractiveCallbackReply(callback)

        // Gating policy equivalent to "a job is running": prompt batches
        // stay queued while commands and callback replies cut through.
        let blockPromptBatches: (BridgeJob) -> Bool = { job in
            switch job {
            case .localCommand, .interactiveCallbackReply:
                return false
            case .streamPublish, .promptBatch:
                return true
            }
        }
        guard case .localCommand? = queue.dequeueNext(isBlocked: blockPromptBatches) else {
            throw TestFailure(description: "gating lets local command cut through prompt batch")
        }
        guard case .interactiveCallbackReply? = queue.dequeueNext(isBlocked: blockPromptBatches) else {
            throw TestFailure(description: "gating lets callback reply cut through prompt batch")
        }
        try expect(queue.dequeueNext(isBlocked: blockPromptBatches) == nil, "gating keeps prompt batch queued")
        guard case .promptBatch? = queue.dequeueNext(isBlocked: { _ in false }) else {
            throw TestFailure(description: "prompt batch drains once nothing blocks it")
        }
        try expect(queue.isEmpty, "queue drains after prompt batch")
    }

    private static func testBridgeServiceUsesJobQueueOwner() throws {
        let sourcePath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/BridgeCore/BridgeService.swift")
        let source = try String(contentsOf: sourcePath, encoding: .utf8)
        let forbidden = [
            "private var queue: [Job]",
            "queue.append(",
            "queue.isEmpty",
            "queue.firstIndex",
            "queue.remove("
        ]
        for pattern in forbidden {
            try expect(!source.contains(pattern), "BridgeService queue mutation should use BridgeJobQueue instead of direct pattern \(pattern)")
        }
    }

}
}
