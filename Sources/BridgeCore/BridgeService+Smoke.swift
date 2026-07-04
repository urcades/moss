import Foundation

// MARK: - /codex smoke command handling

extension BridgeService {
    func runCodexSmokeCommand(_ command: String, message: MessageItem, config: BridgeConfig) async throws {
        let sink = makeReplySink(config)
        let subcommand = codexSmokeSubcommand(command)
        let marker = "CODEX_BRIDGE_SMOKE_\(subcommand.uppercased())_\(UUID().uuidString)"
        let summary: String
        switch subcommand {
        case "text":
            summary = await runTextSmoke(marker: marker, message: message, sink: sink)
        case "attachment":
            summary = await runAttachmentSmoke(marker: marker, message: message, sink: sink)
        case "bridge-attach":
            summary = await runBridgeAttachSmoke(command, marker: marker, message: message, config: config, sink: sink)
        case "generated-image":
            summary = await runGeneratedImageSmokeCommand(marker: marker, message: message)
        case "edit-image-check":
            summary = await runEditImageCheckSmokeCommand(marker: marker, message: message, config: config, sink: sink)
        case "automation":
            summary = runAutomationSmoke(marker: marker, message: message, config: config)
        case "callback":
            summary = await runCallbackSmokeCommand(marker: marker, message: message, config: config)
        case "app-server-callback":
            summary = await runAppServerCallbackSmokeCommand(marker: marker, message: message, elicitation: false)
        case "mcp-elicitation-callback":
            summary = await runAppServerCallbackSmokeCommand(marker: marker, message: message, elicitation: true)
        case "app-server":
            summary = await runAppServerSmokeCommand(marker: marker, config: config)
        case "inbound-image-check":
            summary = try await runInboundImageCheckSmoke(marker: marker, message: message, config: config)
        case "outbound-image-check":
            summary = await runOutboundImageCheckSmoke(marker: marker, message: message, config: config, sink: sink)
        case "chrome", "browser", "computer-use":
            summary = await runCapabilitySmokeCommand(subcommand, marker: marker, config: config)
        case "multithread":
            summary = await runMultithreadSmokeCommand(marker: marker, message: message, config: config)
        case "reply-anchor":
            summary = await runReplyAnchorSmokeCommand(marker: marker, message: message, config: config, sink: sink)
        case "tapback":
            summary = await runTapbackSmokeCommand(marker: marker, message: message, config: config, sink: sink)
        default:
            summary = "Use /codex smoke text, attachment, bridge-attach, generated-image, edit-image-check, automation, callback, app-server-callback, mcp-elicitation-callback, app-server, inbound-image-check, outbound-image-check, chrome, browser, computer-use, multithread, reply-anchor, or tapback."
        }
        recordMessagesSmokeResult(name: subcommand, marker: marker, summary: summary)
        _ = try await sink.sendReply(recipient: message.handleId, service: message.service, text: summary)
    }

    /// Test seam: runs a `/codex smoke ...` command exactly as
    /// `handleLocalCommand` would after dispatch (same config load and
    /// post-command state save), mirroring the `forTesting`/`ForTesting`
    /// exposure style used elsewhere. Deterministic suites use this to cover
    /// smoke subcommands independently of the Messages routing whitelist.
    public func runCodexSmokeCommandForTesting(_ command: String, message: MessageItem) async throws {
        let config = try stores.config.load()
        try await runCodexSmokeCommand(command, message: message, config: config)
        try stores.state.save(state)
    }

    private func runTextSmoke(marker: String, message: MessageItem, sink: ReplySink) async -> String {
        do {
            try await sendReplyRecording(sink, recipient: message.handleId, service: message.service, text: marker)
            return """
            Smoke text passed: \(marker)
            Evidence: \(lastOutboundSendStatusText())
            """
        } catch {
            return """
            Smoke text failed: \(marker)
            Error: \(error)
            Evidence: \(lastOutboundSendStatusText())
            """
        }
    }

    private func runAttachmentSmoke(marker: String, message: MessageItem, sink: ReplySink) async -> String {
        do {
            try FileManager.default.createDirectory(at: paths.tmpDir, withIntermediateDirectories: true)
            let attachment = paths.tmpDir.appendingPathComponent("codex-bridge-smoke-\(marker).png")
            try bridgeSmokePNGData().write(to: attachment)
            try await sendAttachmentRecording(sink, recipient: message.handleId, service: message.service, filePath: attachment.path)
            return """
            Smoke attachment passed: \(marker)
            Attachment: \(attachment.path)
            Evidence: \(lastOutboundSendStatusText())
            """
        } catch {
            return """
            Smoke attachment failed: \(marker)
            Error: \(error)
            Evidence: \(lastOutboundSendStatusText())
            """
        }
    }

    private func runBridgeAttachSmoke(_ command: String, marker: String, message: MessageItem, config: BridgeConfig, sink: ReplySink) async -> String {
        do {
            try FileManager.default.createDirectory(at: paths.tmpDir, withIntermediateDirectories: true)
            let attachment = paths.tmpDir.appendingPathComponent("codex-bridge-smoke-\(marker).png")
            try bridgeSmokePNGData().write(to: attachment)
            try await sendOutgoingReply(
                "\(marker) generated image ready.\nBRIDGE_ATTACH: \(attachment.path)",
                replySink: sink,
                recipient: message.handleId,
                service: message.service,
                config: config,
                request: PromptRequest(promptText: command, attachments: [])
            )
            return """
            Smoke bridge-attach passed: \(marker)
            Attachment: \(attachment.path)
            Evidence: \(lastOutboundSendStatusText())
            """
        } catch {
            return """
            Smoke bridge-attach failed: \(marker)
            Error: \(error)
            Evidence: \(lastOutboundSendStatusText())
            """
        }
    }

    private func runGeneratedImageSmokeCommand(marker: String, message: MessageItem) async -> String {
        do {
            return try await startGeneratedImageSmoke(marker: marker, message: message)
        } catch {
            return """
            Smoke generated-image failed: \(marker)
            Error: \(error)
            Evidence: \(lastOutboundSendStatusText())
            """
        }
    }

    private func runEditImageCheckSmokeCommand(marker: String, message: MessageItem, config: BridgeConfig, sink: ReplySink) async -> String {
        do {
            return try await startEditImageCheckSmoke(marker: marker, message: message, config: config, sink: sink)
        } catch {
            return """
            Smoke edit-image-check failed: \(marker)
            Error: \(error)
            Evidence: \(lastOutboundSendStatusText())
            """
        }
    }

    private func runAutomationSmoke(marker: String, message: MessageItem, config: BridgeConfig) -> String {
        do {
            let result = try createCodexAutomationSmoke(
                recipient: message.handleId,
                service: message.service,
                config: config,
                paths: paths,
                stores: stores,
                marker: marker
            )
            state = try stores.state.load()
            return """
            Smoke automation passed: \(result.marker)
            Automation id: \(result.automation.id)
            Automation file: \(result.automation.path)
            Route: \(result.route.recipient) via \(result.route.service)
            """
        } catch {
            return """
            Smoke automation failed: \(marker)
            Error: \(error)
            """
        }
    }

    private func runCallbackSmokeCommand(marker: String, message: MessageItem, config: BridgeConfig) async -> String {
        do {
            return try await startBridgeCallbackSmoke(marker: marker, message: message, config: config)
        } catch {
            return """
            Smoke callback failed: \(marker)
            Error: \(error)
            """
        }
    }

    private func runAppServerCallbackSmokeCommand(marker: String, message: MessageItem, elicitation: Bool) async -> String {
        do {
            return try await startAppServerCallbackSmoke(marker: marker, message: message, elicitation: elicitation)
        } catch {
            let label = elicitation ? "mcp-elicitation-callback" : "app-server-callback"
            return """
            Smoke \(label) failed: \(marker)
            Error: \(error)
            """
        }
    }

    private func runAppServerSmokeCommand(marker: String, config: BridgeConfig) async -> String {
        if state.activeJob != nil {
            return "Smoke app-server skipped: a Codex job is already active. Send /codex status or /cancel first."
        }
        var smokeConfig = config
        smokeConfig.timeoutMs = min(config.timeoutMs, 60_000)
        let request = PromptRequest(promptText: bridgeAppServerSmokePrompt(marker: marker), attachments: [])
        return await runBridgeAppServerSmoke(label: "app-server", marker: marker, request: request, config: smokeConfig, requireSuccessToken: true)
    }

    private func runInboundImageCheckSmoke(marker: String, message: MessageItem, config: BridgeConfig) async throws -> String {
        var refs = state.recentMediaRefs ?? []
        if (try? buildInboundImageSmokeRequest(recipient: message.handleId, service: message.service, recentMediaRefs: refs)) == nil,
           let recovered = try? await latestTrustedInboundImageMediaRef(config: config, recipient: message.handleId, service: message.service) {
            refs.append(recovered)
            state.recentMediaRefs = Array(refs.suffix(30))
            try stores.state.save(state)
        }
        do {
            let smoke = try buildInboundImageSmokeRequest(
                recipient: message.handleId,
                service: message.service,
                recentMediaRefs: refs,
                marker: marker
            )
            return await runBridgeAppServerSmoke(
                label: "inbound-image-check",
                marker: smoke.marker,
                request: smoke.request,
                config: config,
                requireSuccessToken: true
            )
        } catch {
            return """
            Smoke inbound-image-check failed: \(marker)
            Error: \(error)
            """
        }
    }

    private func runOutboundImageCheckSmoke(marker: String, message: MessageItem, config: BridgeConfig, sink: ReplySink) async -> String {
        if state.activeJob != nil {
            return "Smoke outbound-image-check skipped: a Codex job is already active. Send /codex status or /cancel first."
        }
        do {
            try FileManager.default.createDirectory(at: paths.tmpDir, withIntermediateDirectories: true)
            let attachment = paths.tmpDir.appendingPathComponent("codex-bridge-smoke-\(marker).png")
            try bridgeSmokePNGData().write(to: attachment)
            try await sendAttachmentRecording(sink, recipient: message.handleId, service: message.service, filePath: attachment.path)
            let smoke = try buildOutboundImageSmokeRequest(
                recipient: message.handleId,
                service: message.service,
                recentMediaRefs: state.recentMediaRefs ?? [],
                marker: marker
            )
            let appServerSummary = await runBridgeAppServerSmoke(
                label: "outbound-image-check",
                marker: smoke.marker,
                request: smoke.request,
                config: config,
                requireSuccessToken: true
            )
            return """
            Smoke outbound-image-check delivery: \(marker)
            Attachment: \(attachment.path)
            Evidence: \(lastOutboundSendStatusText())
            \(appServerSummary)
            """
        } catch {
            return """
            Smoke outbound-image-check failed: \(marker)
            Error: \(error)
            Evidence: \(lastOutboundSendStatusText())
            """
        }
    }

    private func runCapabilitySmokeCommand(_ subcommand: String, marker: String, config: BridgeConfig) async -> String {
        if state.activeJob != nil {
            return "Smoke \(subcommand) skipped: a Codex job is already active. Send /codex status or /cancel first."
        }
        var smokeConfig = config
        smokeConfig.timeoutMs = min(config.timeoutMs, 60_000)
        let request = PromptRequest(promptText: bridgeCapabilitySmokePrompt(capability: subcommand, marker: marker), attachments: [])
        return await runBridgeAppServerSmoke(label: subcommand, marker: marker, request: request, config: smokeConfig)
    }

    private func runMultithreadSmokeCommand(marker: String, message: MessageItem, config: BridgeConfig) async -> String {
        do {
            return try await startMultithreadSmoke(marker: marker, message: message, config: config)
        } catch {
            return """
            SMOKE multithread FAILED
            Smoke multithread failed: \(marker)
            Error: \(error)
            """
        }
    }

    /// Seeds two synthetic prompt batches keyed to two freshly created
    /// destination threads and runs them through the real
    /// `startPromptBatch` registry/job pipeline (same in-process harness as
    /// the generated-image and app-server-callback smokes). Both threads are
    /// created before either job starts so `taggedText` deterministically
    /// tags both replies, then both probe threads are closed so the smoke
    /// leaves single-thread reply behavior unchanged.
    private func startMultithreadSmoke(marker: String, message: MessageItem, config: BridgeConfig) async throws -> String {
        let runningBefore = state.runningThreadKeys()
        guard runningBefore.isEmpty else {
            return "Smoke multithread skipped: \(marker)\nCodex jobs are already running (\(runningBefore.sorted().joined(separator: ", "))). Send /codex status or /cancel first."
        }
        let startedAt = now()
        let ttlMs = config.codex.effectiveThreadTtlMs(sessionTtlMs: config.sessionTtlMs)
        let keys = try mutateStateAndSave { state -> [String] in
            var created: [String] = []
            for ordinal in ["one", "two"] {
                let key = threadKeySlug(from: "multithread probe \(ordinal)", existingKeys: (state.threads ?? []).map(\.key))
                state.upsertThread(BridgeThread(
                    key: key,
                    displayName: key,
                    recipient: message.handleId,
                    service: message.service,
                    cwd: config.codex.cwd,
                    createdAt: DateCodec.iso(startedAt),
                    lastActivityAt: DateCodec.iso(startedAt),
                    expiresAt: DateCodec.iso(startedAt.addingTimeInterval(Double(ttlMs) / 1000))
                ))
                created.append(key)
            }
            return created
        }
        func closeProbeThreads() {
            try? mutateStateAndSave { state in
                for key in keys {
                    state.closeThread(key: key, now: now())
                }
            }
        }
        func probeBatch(ordinal: String, key: String) -> PendingBatch {
            PendingBatch(
                handleId: message.handleId,
                service: message.service,
                startedAt: DateCodec.iso(startedAt),
                deadlineAt: DateCodec.iso(startedAt),
                items: [
                    MessageItem(
                        rowId: message.rowId,
                        guid: "\(message.guid)-multithread-smoke-\(ordinal)",
                        text: "Reply only with \(marker)_\(ordinal.uppercased()) SUCCESS. Do not call tools, plugins, apps, browser, or Computer Use.",
                        handleId: message.handleId,
                        service: message.service,
                        receivedAt: message.receivedAt,
                        attachments: []
                    )
                ],
                threadKey: key
            )
        }
        let cap = config.codex.effectiveMaxConcurrentThreads
        let runMode: String
        // A thrown IO/pipeline error must not leave the probes open: lingering
        // probe threads flip 【thread】 tagging on for ordinary replies until
        // TTL expiry. The timeout path deliberately returns without closing
        // (a probe job may still be running; /codex status or /cancel owns it).
        do {
            if cap >= 2 {
                runMode = "concurrent"
                try await startPromptBatch(probeBatch(ordinal: "one", key: keys[0]))
                try await startPromptBatch(probeBatch(ordinal: "two", key: keys[1]))
                guard try await waitForThreadJobsToFinish(keys: keys) else {
                    return multithreadTimeoutSummary(marker: marker, keys: keys)
                }
            } else {
                runMode = "sequential (maxConcurrentThreads is \(cap))"
                for (ordinal, key) in zip(["one", "two"], keys) {
                    try await startPromptBatch(probeBatch(ordinal: ordinal, key: key))
                    guard try await waitForThreadJobsToFinish(keys: [key]) else {
                        return multithreadTimeoutSummary(marker: marker, keys: keys)
                    }
                }
            }
        } catch {
            closeProbeThreads()
            throw error
        }
        let finished: BridgeState
        do {
            finished = try stores.state.load()
        } catch {
            closeProbeThreads()
            throw error
        }
        let liveCount = finished.liveThreads(now: now()).count
        let threadLines = keys.map { key -> String in
            let thread = finished.thread(forKey: key)
            return "【\(thread?.displayName ?? key)】 \(thread?.threadStatus.rawValue ?? "missing") session=\(thread?.codexThreadId ?? "none")"
        }
        let failedKeys = keys.filter { finished.thread(forKey: $0)?.threadStatus != .idle }
        closeProbeThreads()
        guard keys.count == 2, keys[0] != keys[1], failedKeys.isEmpty else {
            return """
            SMOKE multithread FAILED
            Smoke multithread failed: \(marker)
            Error: probe threads did not both finish idle (\(failedKeys.joined(separator: ", "))).
            \(threadLines.joined(separator: "\n"))
            """
        }
        return """
        SMOKE multithread OK \(keys[0]) \(keys[1])
        Smoke multithread passed: \(marker)
        Run mode: \(runMode); two distinct thread keys ran through the registry pipeline.
        \(threadLines.joined(separator: "\n"))
        Replies were sent while \(liveCount) threads were live, so both carried 【thread】 tags. Probe threads are now closed.
        """
    }

    private func multithreadTimeoutSummary(marker: String, keys: [String]) -> String {
        """
        SMOKE multithread FAILED
        Smoke multithread failed: \(marker)
        Error: timed out waiting for probe jobs to finish on \(keys.joined(separator: ", ")). Send /codex status or /cancel to inspect them.
        """
    }

    /// Bounded poll (iteration-capped, not wall-clock, so a frozen injected
    /// `now` cannot turn this into an unbounded spin) until none of `keys`
    /// holds an active job on the persisted registry.
    private func waitForThreadJobsToFinish(keys: [String], pollNanoseconds: UInt64 = 200_000_000, maxPolls: Int = 600) async throws -> Bool {
        for _ in 0..<maxPolls {
            let snapshot = try stores.state.load()
            if keys.allSatisfy({ snapshot.thread(forKey: $0)?.activeJob == nil }) {
                return true
            }
            try await Task.sleep(nanoseconds: pollNanoseconds)
        }
        return false
    }

    private func runReplyAnchorSmokeCommand(marker: String, message: MessageItem, config: BridgeConfig, sink: ReplySink) async -> String {
        do {
            return try await startReplyAnchorSmoke(marker: marker, message: message, config: config, sink: sink)
        } catch {
            return """
            SMOKE reply-anchor FAILED
            Smoke reply-anchor failed: \(marker)
            Error: \(error)
            Evidence: \(lastOutboundSendStatusText())
            """
        }
    }

    /// Self-verifying Phase 1 variant: sends a probe text on behalf of a
    /// fresh thread through the real recording path (which indexes the
    /// delivery guid in `sentMessageIndex`), then resolves a simulated
    /// inline reply anchored to that guid the way the router does
    /// (`threadKey(forSentGuid:)` plus open-thread liveness — the same
    /// contract `resolveAnchoredThreadKey` applies). A live-reply-waiting
    /// variant in the `case "callback"` shape is deferred past Phase 1.
    private func startReplyAnchorSmoke(marker: String, message: MessageItem, config: BridgeConfig, sink: ReplySink) async throws -> String {
        let startedAt = now()
        let ttlMs = config.codex.effectiveThreadTtlMs(sessionTtlMs: config.sessionTtlMs)
        let key = try mutateStateAndSave { state -> String in
            let key = threadKeySlug(from: "reply anchor probe", existingKeys: (state.threads ?? []).map(\.key))
            state.upsertThread(BridgeThread(
                key: key,
                displayName: key,
                recipient: message.handleId,
                service: message.service,
                cwd: config.codex.cwd,
                createdAt: DateCodec.iso(startedAt),
                lastActivityAt: DateCodec.iso(startedAt),
                expiresAt: DateCodec.iso(startedAt.addingTimeInterval(Double(ttlMs) / 1000))
            ))
            return key
        }
        func closeProbeThread() {
            try? mutateStateAndSave { state in
                state.closeThread(key: key, now: now())
            }
        }
        do {
            try await sendReplyRecording(sink, recipient: message.handleId, service: message.service, text: "\(marker) reply-anchor probe.", threadKey: key, kind: .reply)
        } catch {
            closeProbeThread()
            throw error
        }
        let recorded: BridgeState
        do {
            recorded = try stores.state.load()
        } catch {
            closeProbeThread()
            throw error
        }
        guard let ref = recorded.sentMessageIndex?.last(where: { $0.threadKey == key }) else {
            closeProbeThread()
            return """
            SMOKE reply-anchor FAILED
            Smoke reply-anchor failed: \(marker)
            Error: the probe send captured no delivery guid, so no anchor entry landed in the sent-message index.
            Evidence: \(lastOutboundSendStatusText())
            """
        }
        // Resolve exactly what an inbound inline reply to the probe would carry.
        let simulatedReply = MessageItem(
            rowId: message.rowId,
            guid: "\(message.guid)-reply-anchor-simulated",
            text: "anchored follow-up",
            handleId: message.handleId,
            service: message.service,
            receivedAt: message.receivedAt,
            attachments: [],
            threadOriginatorGuid: ref.guid
        )
        let resolvedKey = simulatedReply.threadOriginatorGuid.flatMap { recorded.threadKey(forSentGuid: $0) }
        let resolvedThread = resolvedKey.flatMap { recorded.thread(forKey: $0) }
        let resolvedOpen = resolvedThread.map { $0.closedAt == nil } ?? false
        closeProbeThread()
        guard resolvedKey == key, resolvedOpen else {
            return """
            SMOKE reply-anchor FAILED
            Smoke reply-anchor failed: \(marker)
            Error: anchor guid \(ref.guid) resolved to \(resolvedKey ?? "no thread") (open: \(resolvedOpen)) instead of \(key).
            Evidence: \(lastOutboundSendStatusText())
            """
        }
        return """
        SMOKE reply-anchor OK \(key)
        Smoke reply-anchor passed: \(marker)
        Probe guid \(ref.guid) anchors inline replies back to 【\(key)】 (self-verified via the sent-message index; the probe thread is now closed).
        Evidence: \(lastOutboundSendStatusText())
        """
    }

    private func runTapbackSmokeCommand(marker: String, message: MessageItem, config: BridgeConfig, sink: ReplySink) async -> String {
        do {
            return try await startTapbackSmoke(marker: marker, message: message, config: config, sink: sink)
        } catch {
            return """
            SMOKE tapback FAILED
            Smoke tapback failed: \(marker)
            Error: \(error)
            Evidence: \(lastOutboundSendStatusText())
            """
        }
    }

    /// Self-verifying Phase 2 variant: sends a probe text on behalf of a
    /// fresh thread through the real recording path (indexed kind .reply in
    /// `sentMessageIndex`), synthesizes the ❓ tapback Messages would deliver
    /// for that probe guid, runs it through the real `handleTapback` router,
    /// and asserts the bridge-side status reply shape (【name】 + idle state +
    /// last activity, indexed kind .progress). The probe thread is closed on
    /// every path — including thrown errors — so the smoke leaves
    /// single-thread reply behavior unchanged.
    private func startTapbackSmoke(marker: String, message: MessageItem, config: BridgeConfig, sink: ReplySink) async throws -> String {
        let startedAt = now()
        let ttlMs = config.codex.effectiveThreadTtlMs(sessionTtlMs: config.sessionTtlMs)
        let key = try mutateStateAndSave { state -> String in
            let key = threadKeySlug(from: "tapback probe", existingKeys: (state.threads ?? []).map(\.key))
            state.upsertThread(BridgeThread(
                key: key,
                displayName: key,
                recipient: message.handleId,
                service: message.service,
                cwd: config.codex.cwd,
                createdAt: DateCodec.iso(startedAt),
                lastActivityAt: DateCodec.iso(startedAt),
                expiresAt: DateCodec.iso(startedAt.addingTimeInterval(Double(ttlMs) / 1000))
            ))
            return key
        }
        func closeProbeThread() {
            try? mutateStateAndSave { state in
                state.closeThread(key: key, now: now())
            }
        }
        do {
            try await sendReplyRecording(sink, recipient: message.handleId, service: message.service, text: "\(marker) tapback probe.", threadKey: key, kind: .reply)
        } catch {
            closeProbeThread()
            throw error
        }
        let recorded: BridgeState
        do {
            recorded = try stores.state.load()
        } catch {
            closeProbeThread()
            throw error
        }
        guard let ref = recorded.sentMessageIndex?.last(where: { $0.threadKey == key }) else {
            closeProbeThread()
            return """
            SMOKE tapback FAILED
            Smoke tapback failed: \(marker)
            Error: the probe send captured no delivery guid, so no tapback target landed in the sent-message index.
            Evidence: \(lastOutboundSendStatusText())
            """
        }
        // Synthesize exactly what Messages delivers for a ❓ tapback on the
        // probe row and run it through the real router.
        var tapback = MessageItem(
            rowId: message.rowId,
            guid: "\(message.guid)-tapback-simulated",
            text: "",
            handleId: message.handleId,
            service: message.service,
            receivedAt: message.receivedAt,
            attachments: []
        )
        tapback.associatedMessageGuid = "p:0/\(ref.guid)"
        tapback.associatedMessageType = TapbackKind.questioned.rawValue
        await handleTapback(tapback)
        let afterTapback: BridgeState
        do {
            afterTapback = try stores.state.load()
        } catch {
            closeProbeThread()
            throw error
        }
        let statusRef = afterTapback.sentMessageIndex?.last { $0.threadKey == key && $0.guid != ref.guid }
        let statusBody = afterTapback.lastOutboundSend?.body ?? ""
        closeProbeThread()
        guard let statusRef, statusRef.messageKind == .progress else {
            return """
            SMOKE tapback FAILED
            Smoke tapback failed: \(marker)
            Error: the simulated ❓ tapback on probe guid \(ref.guid) produced no indexed kind-progress status reply for 【\(key)】.
            Evidence: \(lastOutboundSendStatusText())
            """
        }
        guard statusBody.hasPrefix("【\(key)】 is idle."), statusBody.contains("Last activity: ") else {
            return """
            SMOKE tapback FAILED
            Smoke tapback failed: \(marker)
            Error: the status reply for 【\(key)】 did not have the expected idle-thread shape. Observed: \(statusBody)
            Evidence: \(lastOutboundSendStatusText())
            """
        }
        return """
        SMOKE tapback OK \(key)
        Smoke tapback passed: \(marker)
        Probe guid \(ref.guid) took a simulated ❓ tapback through the real handler, and the bridge replied with 【\(key)】 status (indexed kind progress; the probe thread is now closed).
        Evidence: \(lastOutboundSendStatusText())
        """
    }

    private func startGeneratedImageSmoke(marker: String, message: MessageItem) async throws -> String {
        guard state.activeJob == nil else {
            return "Smoke generated-image skipped: \(marker)\nA Codex job is already active. Send /codex status or /cancel first."
        }
        try FileManager.default.createDirectory(at: paths.tmpDir, withIntermediateDirectories: true)
        let artifact = paths.tmpDir.appendingPathComponent("codex-generated-image-\(marker).png")
        try? FileManager.default.removeItem(at: artifact)
        let startedAt = now()
        let batch = PendingBatch(
            handleId: message.handleId,
            service: message.service,
            startedAt: DateCodec.iso(startedAt),
            deadlineAt: DateCodec.iso(startedAt),
            items: [
                MessageItem(
                    rowId: message.rowId,
                    guid: "\(message.guid)-generated-image-smoke",
                    text: bridgeGeneratedImageSmokePrompt(marker: marker, artifactPath: artifact.path),
                    handleId: message.handleId,
                    service: message.service,
                    receivedAt: message.receivedAt,
                    attachments: []
                )
            ]
        )
        try await startPromptBatch(batch)
        return """
        Smoke generated-image started: \(marker)
        Expected artifact: \(artifact.path)
        Success requires Codex to create that file and return BRIDGE_ATTACH for the bridge to deliver.
        """
    }

    private func startEditImageCheckSmoke(marker: String, message: MessageItem, config: BridgeConfig, sink: ReplySink) async throws -> String {
        guard state.activeJob == nil else {
            return "Smoke edit-image-check skipped: \(marker)\nA Codex job is already active. Send /codex status or /cancel first."
        }
        try FileManager.default.createDirectory(at: paths.tmpDir, withIntermediateDirectories: true)
        let artifact = paths.tmpDir.appendingPathComponent("codex-edited-image-\(marker).png")
        try? FileManager.default.removeItem(at: artifact)
        let smoke = try buildImageEditSmokeRequest(
            recipient: message.handleId,
            service: message.service,
            recentMediaRefs: state.recentMediaRefs ?? [],
            artifactPath: artifact.path,
            marker: marker
        )
        let appServerSummary = await runBridgeAppServerSmoke(
            label: "edit-image-check",
            marker: smoke.marker,
            request: smoke.request,
            config: config,
            requireSuccessToken: true
        )
        let outgoing = prepareOutgoingReply(appServerSummary, config: config)
        guard outgoing.attachments == [artifact.path] else {
            throw StoreError.validation("app-server response did not include the expected BRIDGE_ATTACH directive for \(artifact.path).")
        }
        guard FileManager.default.fileExists(atPath: artifact.path) else {
            throw StoreError.validation("expected edited artifact was not created at \(artifact.path).")
        }
        try await sendAttachmentRecording(sink, recipient: message.handleId, service: message.service, filePath: artifact.path)
        return """
        Smoke edit-image-check passed: \(marker)
        Source image: \(smoke.mediaRef.path)
        Edited artifact: \(artifact.path)
        Evidence: \(lastOutboundSendStatusText())
        \(outgoing.text)
        """
    }

    private func startBridgeCallbackSmoke(marker: String, message: MessageItem, config: BridgeConfig) async throws -> String {
        if let callback = state.pendingInteractiveCallback, callback.status == "pending" {
            return """
            Smoke callback skipped: \(marker)
            Pending callback: \(callback.callbackId)
            Send a reply for the existing callback or /cancel first.
            """
        }
        guard state.activeJob == nil else {
            return "Smoke callback skipped: \(marker)\nA Codex job is already active. Send /codex status or /cancel first."
        }
        let startedAt = now()
        let callback = PendingInteractiveCallback(
            callbackId: UUID().uuidString,
            jobId: nil,
            jsonRpcId: marker,
            method: bridgeSmokeCallbackMethod,
            recipient: message.handleId,
            service: message.service,
            prompt: "Reply with any short text to complete callback smoke \(marker).",
            createdAt: DateCodec.iso(startedAt),
            expiresAt: DateCodec.iso(startedAt.addingTimeInterval(120)),
            status: "pending"
        )
        try mutateStateAndSave { state in
            state.setPendingInteractiveCallback(callback)
        }
        return """
        Smoke callback pending: \(marker)
        Reply here with any short text within 2 minutes. The next trusted non-command reply should complete this same pending callback instead of starting a new Codex job.
        """
    }

    private func startAppServerCallbackSmoke(marker: String, message: MessageItem, elicitation: Bool) async throws -> String {
        let label = elicitation ? "mcp-elicitation-callback" : "app-server-callback"
        if let callback = state.pendingInteractiveCallback, callback.status == "pending" {
            return """
            Smoke \(label) skipped: \(marker)
            Pending callback: \(callback.callbackId)
            Send a reply for the existing callback or /cancel first.
            """
        }
        guard state.activeJob == nil else {
            return "Smoke \(label) skipped: \(marker)\nA Codex job is already active. Send /codex status or /cancel first."
        }
        let startedAt = now()
        let batch = PendingBatch(
            handleId: message.handleId,
            service: message.service,
            startedAt: DateCodec.iso(startedAt),
            deadlineAt: DateCodec.iso(startedAt),
            items: [
                MessageItem(
                    rowId: message.rowId,
                    guid: "\(message.guid)-\(label)-smoke",
                    text: elicitation ? bridgeAppServerMcpElicitationSmokePrompt(marker: marker) : bridgeAppServerCallbackSmokePrompt(marker: marker),
                    handleId: message.handleId,
                    service: message.service,
                    receivedAt: message.receivedAt,
                    attachments: []
                )
            ]
        )
        try await startPromptBatch(batch)
        return """
        Smoke \(label) started: \(marker)
        Wait for Codex to ask for input, then reply here with any short text. Success requires the original app-server turn to complete after that reply.
        """
    }

    private func runBridgeAppServerSmoke(label: String, marker: String, request: PromptRequest, config: BridgeConfig, requireSuccessToken: Bool = false) async -> String {
        let events = BridgeSmokeEventCollector()
        let backend = useDefaultCodexBackend
            ? makeDefaultCodex(config, nil)
            : makeCodex(config)
        do {
            let response = try await backend.invoke(request, sessionId: nil) { event in
                events.record(event)
            }
            if let processPid = events.processPid() {
                _ = terminateProcessTree(rootPid: processPid)
            }
            let responseText = computerUseProbeDetailWithWindowDiagnostics(response.text)
            guard responseText.contains(marker) else {
                return """
                Smoke \(label) failed: \(marker)
                Error: response did not contain marker.
                Thread id: \(response.sessionId ?? events.threadId() ?? "none")
                Turn id: \(events.turnId() ?? "none")
                Response: \(responseText)
                """
            }
            if requireSuccessToken, !responseText.localizedCaseInsensitiveContains("SUCCESS") {
                return """
                Smoke \(label) failed: \(marker)
                Error: response contained marker but did not report SUCCESS.
                Thread id: \(response.sessionId ?? events.threadId() ?? "none")
                Turn id: \(events.turnId() ?? "none")
                Response: \(responseText)
                """
            }
            return """
            Smoke \(label) passed: \(marker)
            Thread id: \(response.sessionId ?? events.threadId() ?? "none")
            Turn id: \(events.turnId() ?? "none")
            Response: \(responseText)
            """
        } catch let error as CodexBackendFailure {
            if let processPid = events.processPid() {
                _ = terminateProcessTree(rootPid: processPid)
            }
            let detail = computerUseProbeDetailWithWindowDiagnostics(error.blockedText ?? error.message)
            return """
            Smoke \(label) failed: \(marker)
            Error: \(detail)
            Thread id: \(events.threadId() ?? "none")
            Turn id: \(events.turnId() ?? "none")
            """
        } catch {
            if let processPid = events.processPid() {
                _ = terminateProcessTree(rootPid: processPid)
            }
            return """
            Smoke \(label) failed: \(marker)
            Error: \(error)
            Thread id: \(events.threadId() ?? "none")
            Turn id: \(events.turnId() ?? "none")
            """
        }
    }

    private func recordMessagesSmokeResult(name: String, marker: String, summary: String) {
        let status = bridgeSmokeSummaryStatus(summary)
        let threadId = bridgeSmokeSummaryValue(prefix: "Thread id:", in: summary)
        let turnId = bridgeSmokeSummaryValue(prefix: "Turn id:", in: summary)
        try? mutateStateAndSave { state in
            let result = LiveSmokeResult(
                name: "messages-\(name)",
                marker: marker,
                status: status,
                detail: cleanPlainText(summary),
                threadId: threadId,
                turnId: turnId,
                updatedAt: DateCodec.iso(now())
            )
            state.liveSmokeResults = updatedLiveSmokeResults(state.liveSmokeResults ?? [], with: result)
        }
    }

    func recordMessagesSmokeFinalResultIfNeeded(request: PromptRequest, responseText: String, jobId: String, forcedStatus: String? = nil) {
        guard let marker = bridgeSmokeMarker(in: request.promptText),
              let name = bridgeSmokeName(from: marker) else {
            return
        }
        try? mutateStateAndSave { state in
            let job = state.activeJob?.jobId == jobId ? state.activeJob : nil
            let detectedStatus = liveSmokeStatus(from: responseText)
            let result = LiveSmokeResult(
                name: "messages-\(name)",
                marker: marker,
                status: forcedStatus ?? (detectedStatus == "unknown" ? bridgeSmokeSummaryStatus(responseText) : detectedStatus),
                detail: cleanPlainText(responseText),
                threadId: job?.codexSessionId,
                turnId: job?.codexTurnId,
                updatedAt: DateCodec.iso(now())
            )
            state.liveSmokeResults = updatedLiveSmokeResults(state.liveSmokeResults ?? [], with: result)
        }
    }
}

// MARK: - Smoke helpers

let bridgeSmokeCallbackMethod = "bridge/smoke/interactiveCallback"

private func bridgeSmokeSummaryStatus(_ summary: String) -> String {
    let normalized = summary.lowercased()
    if normalized.contains(" blocked ") || normalized.contains(" blocked:") || normalized.contains("blocked ") {
        return "blocked"
    }
    if normalized.contains("smoke ") && normalized.contains(" passed:") {
        return "passed"
    }
    if normalized.contains("smoke ") && normalized.contains(" failed:") {
        return "failed"
    }
    if normalized.contains("smoke ") && normalized.contains(" skipped:") {
        return "skipped"
    }
    if normalized.contains("smoke ") && (normalized.contains(" pending:") || normalized.contains(" started:")) {
        return "pending"
    }
    if normalized.contains("success") {
        return "passed"
    }
    return "unknown"
}

private func bridgeSmokeSummaryValue(prefix: String, in summary: String) -> String? {
    summary
        .split(separator: "\n", omittingEmptySubsequences: false)
        .compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.range(of: prefix, options: [.caseInsensitive, .anchored]) != nil else { return nil }
            let value = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty || value == "none" ? nil : value
        }
        .first
}

private func bridgeSmokeMarker(in text: String) -> String? {
    text
        .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).subtracting(CharacterSet(charactersIn: "_-")))
        .first { $0.hasPrefix("CODEX_BRIDGE_SMOKE_") }
}

private func bridgeSmokeName(from marker: String) -> String? {
    let prefix = "CODEX_BRIDGE_SMOKE_"
    guard marker.hasPrefix(prefix) else { return nil }
    let suffix = String(marker.dropFirst(prefix.count))
    guard let separator = suffix.firstIndex(of: "_") else { return nil }
    return suffix[..<separator].lowercased()
}

private func bridgeAppServerSmokePrompt(marker: String) -> String {
    "Reply only with \(marker) SUCCESS. Do not call tools, plugins, apps, browser, or Computer Use."
}

public func bridgeAppServerCallbackSmokePrompt(marker: String) -> String {
    """
    This is an Apple Messages bridge callback smoke test.
    Before giving a final answer, call the app-server interactive user input/requestUserInput facility and ask the user to reply with any short text for marker \(marker).
    After the user responds through that callback, reply only with \(marker) SUCCESS callback reply: <the user's reply>.
    If you cannot call the interactive user input/requestUserInput facility, reply only with \(marker) BLOCKED <exact blocker text>.
    """
}

public func bridgeAppServerMcpElicitationSmokePrompt(marker: String) -> String {
    """
    This is an Apple Messages bridge MCP elicitation smoke test.
    Before giving a final answer, call an MCP elicitation/request facility and ask the user to reply with any short text for marker \(marker).
    After the user responds through that elicitation callback, reply only with \(marker) SUCCESS elicitation reply: <the user's reply>.
    If you cannot call an MCP elicitation/request facility, reply only with \(marker) BLOCKED <exact blocker text>.
    """
}

public func bridgeGeneratedImageSmokePrompt(marker: String, artifactPath: String) -> String {
    """
    This is an Apple Messages bridge generated-image smoke test.
    Create a small valid PNG image file at this exact path: \(artifactPath)
    The image can be simple, but it must be a real PNG file and should visibly contain or represent the marker \(marker).
    After creating the file, reply only with:
    \(marker) SUCCESS generated image ready.
    BRIDGE_ATTACH: \(artifactPath)
    If you cannot create the file, reply only with \(marker) BLOCKED <exact blocker text>.
    """
}

public func bridgeCapabilitySmokePrompt(capability: String, marker: String) -> String {
    switch capability {
    case "computer-use":
        return "Use Computer Use to inspect Safari. First call list_apps, then get_app_state for Safari. Do not navigate, click, type, or change any app state. Reply only with \(marker) SUCCESS and the Safari window title, or \(marker) BLOCKED and the exact blocker text."
    case "chrome":
        return "Use @Chrome to inspect the current Chrome tabs or current Chrome page without navigating, clicking, typing, or changing browser state. Reply only with \(marker) SUCCESS and a short observed title or URL, or \(marker) BLOCKED and the exact blocker text."
    case "browser":
        let encodedMarker = marker.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? marker
        return "Use @Browser to open this local data URL and read the page text: data:text/html,<title>\(encodedMarker)</title><main>\(encodedMarker)</main>. Reply only with \(marker) SUCCESS if the browser page contained the marker, or \(marker) BLOCKED and the exact blocker text."
    default:
        return "Use \(capability) and reply only with \(marker) SUCCESS, or \(marker) BLOCKED and the exact blocker text."
    }
}

private final class BridgeSmokeEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: Int32?
    private var thread: String?
    private var turn: String?

    func record(_ event: CodexStreamEvent) {
        lock.lock()
        switch event {
        case .processStarted(let value):
            pid = value
        case .sessionStarted(let value):
            thread = value
        case .turnStarted(let value):
            turn = value
        case .progress, .milestone, .blocker, .question:
            break
        }
        lock.unlock()
    }

    func processPid() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        return pid
    }

    func threadId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return thread
    }

    func turnId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return turn
    }
}

public func bridgeSmokePNGData() throws -> Data {
    let encoded = "iVBORw0KGgoAAAANSUhEUgAAANsAAAAhCAIAAADf6EloAAABD0lEQVR42u3cTQ6CMBAGUA7hxo0b11zNw7r2LnoAiNrp30De5FsZWkp5JrUQl9dtFcmTxRRIRpFvpWYXkYpIpYhUhxd5ud5/Zttdv1bb5rFzxZrHRlhUsfH802HRuYr6+XJMeMaIJJJIIomsERkbR2ymBhwTc1OprXnPRV+efjNW6Ti4jiSSSCKJJJLIY4qs/KRVz0QSSSSRRCYROWD3J4nIfjtNlbs/SUTG7mDpjBFJJJFEElkjcsCaI9s6stVV9Ftrzr32Y/+yIZJIIokksvUmPpGZRZ7kmQ2RRBJJ5BlFpn2X7hzvR46c51Y7Tf3uKZFEEkkkkTGRSk2pHZHr4ykyPkQKkSJFIkX8W5/ITj4lX83iLEYIcQAAAABJRU5ErkJggg=="
    guard let data = Data(base64Encoded: encoded) else {
        throw StoreError.validation("Could not decode smoke PNG fixture.")
    }
    return data
}
