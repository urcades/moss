import Foundation

extension BridgeService {
    func runCodexCommand(_ command: String, config: BridgeConfig, recipient: String, service: String, anchorKey: String? = nil) async throws -> String {
        let normalized = command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "/codex status", "/codex status verbose":
            return await codexStatusCommandText(verbose: normalized == "/codex status verbose", config: config, recipient: recipient, service: service)
        case "/codex open":
            return await codexOpenCommandText(anchorKey: anchorKey)
        case "/codex history":
            return await codexHistoryCommandText(config: config)
        case "/codex automations":
            return codexAutomationRoutesText()
        case "/codex gates":
            return await codexGatesCommandText(verbose: false, config: config, recipient: recipient, service: service)
        case "/codex gates verbose":
            return await codexGatesCommandText(verbose: true, config: config, recipient: recipient, service: service)
        case "/codex trusted-gates":
            let evidence = try await trustedGateEvidence(config: config, recipient: recipient, service: service)
            return formatTrustedGateEvidence(evidence)
        case "/codex trusted-gates runbook":
            return trustedGateRunbookText()
        default:
            return "Use /codex status, /codex status verbose, /codex open, /codex history, /codex automations, /codex gates, /codex gates verbose, /codex trusted-gates, /codex trusted-gates runbook, /codex retry-last-send, or /codex smoke text|attachment|automation|callback|bridge-attach|generated-image|edit-image-check|app-server-callback|mcp-elicitation-callback|app-server|inbound-image-check|outbound-image-check|chrome|browser|computer-use|reply-anchor|tapback."
        }
    }

    private func codexStatusCommandText(verbose: Bool, config: BridgeConfig, recipient: String, service: String) async -> String {
        let snapshot = await cachedCodexCapabilitiesBestEffort(command: config.codex.command, paths: paths, ttlMs: Int.max, refreshTimeoutMs: 5_000)
        let trustedGateSummary = await trustedGateSummaryTextBestEffort(config: config, recipient: recipient, service: service)
        if verbose {
            return codexStatusText(capabilitySnapshot: snapshot, trustedGateSummary: trustedGateSummary)
        }
        return codexStatusSummaryText(capabilitySnapshot: snapshot, trustedGateSummary: trustedGateSummary)
    }

    /// Unanchored `/codex open` keeps opening the mirrored legacy session;
    /// anchored to a bridge thread it opens that thread's own Codex session.
    private func codexOpenCommandText(anchorKey: String? = nil) async -> String {
        if let anchorKey, let thread = state.thread(forKey: anchorKey) {
            guard let threadId = thread.codexThreadId, !threadId.isEmpty else {
                return "Thread 【\(thread.displayName)】 has no Codex session to open yet."
            }
            do {
                try await openCodexThread(threadId)
                return "Opened Codex thread \(threadId) for 【\(thread.displayName)】."
            } catch {
                return "I found Codex thread \(threadId), but could not open it in Codex.app: \(error)"
            }
        }
        guard let threadId = state.primarySessionThread?.codexThreadId, !threadId.isEmpty else {
            return "There is no active Codex thread to open yet."
        }
        do {
            try await openCodexThread(threadId)
            return "Opened Codex thread \(threadId)."
        } catch {
            return "I found Codex thread \(threadId), but could not open it in Codex.app: \(error)"
        }
    }

    private func codexHistoryCommandText(config: BridgeConfig) async -> String {
        guard let threadId = state.primarySessionThread?.codexThreadId, !threadId.isEmpty else {
            return "There is no active Codex thread history yet."
        }
        do {
            return try await readCodexThreadHistory(command: config.codex.command, threadId: threadId)
        } catch let error as CodexAppServerError {
            return "I could not read Codex thread history: \(error.description)"
        } catch {
            return "I could not read Codex thread history: \(error)"
        }
    }

    private func codexGatesCommandText(verbose: Bool, config: BridgeConfig, recipient: String, service: String) async -> String {
        if verbose {
            return bridgeGateChecklistText(context: bridgeGateChecklistContext(config: config, recipient: recipient, service: service))
        }
        let trustedGateSummary = await trustedGateSummaryTextBestEffort(config: config, recipient: recipient, service: service)
        return bridgeGateMessagesChecklistText(
            context: bridgeGateChecklistContext(config: config, recipient: recipient, service: service),
            trustedGateSummary: trustedGateSummary
        )
    }

    private func bridgeGateChecklistContext(config: BridgeConfig, recipient: String, service: String) -> BridgeGateChecklistContext {
        BridgeGateChecklistContext(
            allowedSender: config.allowedSender,
            service: service,
            hasActiveJob: !state.runningThreadKeys().isEmpty,
            hasPendingInteractiveCallback: state.pendingInteractiveCallback != nil,
            hasRecentInboundImage: hasUsableRecentMedia(direction: "inbound", recipient: recipient, service: service),
            hasRecentOutboundImage: hasUsableRecentMedia(direction: "outbound", recipient: recipient, service: service),
            activeBridgeSmokeAutomations: activeBridgeSmokeAutomations(in: paths.codexAutomationsDir),
            liveSmokeResults: state.liveSmokeResults ?? []
        )
    }

    private func trustedGateSummaryTextBestEffort(config: BridgeConfig, recipient: String, service: String) async -> String {
        do {
            let evidence = try await trustedGateEvidence(config: config, recipient: recipient, service: service)
            return trustedGateSummaryText(evidence)
        } catch {
            return "unavailable: \(error)"
        }
    }

    func retryLastOutboundSend(config: BridgeConfig) async throws -> String {
        guard let previous = state.lastOutboundSend else {
            return "There is no outbound send to retry."
        }
        guard previous.retryable else {
            return "The last outbound send is not retryable: \(outboundSendStatusText(previous))"
        }
        let sink = makeReplySink(config)
        switch previous.kind {
        case "text":
            guard let body = previous.body, !body.isEmpty else {
                return "The last text send has no recorded body to retry."
            }
            try await sendReplyRecording(sink, recipient: previous.recipient, service: previous.service, text: body)
        case "attachment":
            guard let artifact = previous.artifact, !artifact.isEmpty else {
                return "The last attachment send has no recorded artifact path to retry."
            }
            try await sendAttachmentRecording(sink, recipient: previous.recipient, service: previous.service, filePath: artifact)
        default:
            return "The last outbound send kind is not retryable: \(previous.kind)."
        }
        return "Retried last outbound send: \(lastOutboundSendStatusText())"
    }

    private func codexAutomationRoutesText() -> String {
        let routes = state.automationRoutes ?? []
        var lines: [String] = []
        if let creation = state.automationCreationStatus {
            let title = creation.name ?? creation.automationId ?? "pending"
            lines.append("Automation creation \(creation.phase): \(title)")
            if let sourceRowId = creation.sourceRowId {
                lines.append("Source row: \(sourceRowId)")
            }
            if let path = creation.createdFilePath {
                lines.append("Created file: \(path)")
            }
            if let routeStatus = creation.routeStatus {
                lines.append("Route status: \(routeStatus)")
            }
            if let sendStatus = creation.confirmationSendStatus {
                lines.append("Confirmation send: \(sendStatus)")
            }
            if let failure = creation.failureText {
                lines.append("Failure: \(failure)")
            }
        }
        let activeSmokeAutomations = activeBridgeSmokeAutomations(in: paths.codexAutomationsDir)
        if !activeSmokeAutomations.isEmpty {
            lines.append("Bridge smoke automations: \(bridgeSmokeAutomationStatusText(activeSmokeAutomations))")
        }
        guard !routes.isEmpty else {
            if !lines.isEmpty { return lines.joined(separator: "\n") }
            return "No Codex automation routes are being bridged to Messages yet."
        }
        if !lines.isEmpty { lines.append("") }
        lines.append("Codex automation routes:")
        let staleAfterMs = ((try? stores.config.load()) ?? nil)?.effectiveAutomationStaleAfterMs ?? BridgeConstants.defaultAutomationStaleAfterMs
        for route in routes.sorted(by: { $0.automationId < $1.automationId }) {
            var line = "- \(route.name) (\(route.automationId)) -> \(route.recipient) via \(route.service); last delivered: \(route.lastDeliveredAt ?? "never")"
            if codexAutomationRouteIsStale(route, staleAfterMs: staleAfterMs, now: now()) {
                line += " ⚠️ stale — no run since \(plainWordsRelativeAge(of: route.lastDeliveredAt ?? route.createdAt))"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private func codexStatusText(capabilitySnapshot: CodexCapabilitySnapshot? = nil, trustedGateSummary: String? = nil) -> String {
        let sessionThread = state.primarySessionThread
        let job = state.oldestRunningJob
        var lines = [
            "Codex bridge status:",
            "Active backend: codex app-server",
            "Codex thread id: \(sessionThread?.codexThreadId ?? "none")"
        ]
        if let threadId = sessionThread?.codexThreadId, !threadId.isEmpty {
            lines.append("Codex thread link: \(codexThreadDeepLink(threadId))")
        }
        lines += [
            "Last prompt: \(state.codexSession.lastPromptAt ?? "none")",
            "Last completed: \(state.codexSession.lastCompletedAt ?? "none")",
            "Last error: \(state.codexSession.lastErrorAt ?? "none")",
            "Session expires at: \(sessionThread?.expiresAt ?? "none")",
            "Active job: \(job?.promptPreview ?? "none")",
            "Active job status: \(job?.status ?? "none")",
            "Latest Codex progress: \(job?.lastObservedSummary ?? "none")",
            "Latest Codex progress at: \(job?.lastProgressAt ?? "none")",
            "Active job thread: \(job?.codexSessionId ?? sessionThread?.codexThreadId ?? "none")",
            "Active job turn: \(job?.codexTurnId ?? "none")",
            "Repair status: \(repairStatusText())",
            "Active approval: \(activeApprovalStatusText())",
            "Pending interactive callback: \(pendingInteractiveCallbackStatusText())",
            "Last outbound send: \(lastOutboundSendStatusText())",
            "Recent media refs: \(recentMediaRefsStatusText(state.recentMediaRefs ?? []))",
            "Live smoke results: \(liveSmokeResultsStatusText(state.liveSmokeResults ?? []))",
            "Trusted Messages gates: \(trustedGateSummary ?? "unavailable")"
        ]
        if let capabilitySnapshot {
            lines.append(formatCodexCapabilityCacheLine(capabilitySnapshot))
            lines += formatCodexCapabilityLines(capabilitySnapshot.capabilities)
        } else {
            lines.append("Codex capability cache: unavailable or timed out")
        }
        return lines.joined(separator: "\n")
    }

    private func codexStatusSummaryText(capabilitySnapshot: CodexCapabilitySnapshot? = nil, trustedGateSummary: String? = nil) -> String {
        var sections = [
            "Codex bridge status:",
            """
            Active job: \(state.oldestRunningJob?.status ?? "none")
            Repair: \(repairStatusText())
            Pending callback: \(pendingInteractiveCallbackStatusText())
            Thread: \(state.primarySessionThread?.codexThreadId ?? "none")
            """,
            """
            Last outbound send: \(lastOutboundSendStatusText())
            Recent media: \(state.recentMediaRefs?.count ?? 0) ref(s)
            """,
            """
            Live smoke: \(liveSmokeResultsStatusText(state.liveSmokeResults ?? []))
            Trusted Messages gates: \(trustedGateSummary ?? "unavailable")
            Bridge smoke automations: \(bridgeSmokeAutomationStatusText(activeBridgeSmokeAutomations(in: paths.codexAutomationsDir)))
            """
        ]
        if let capabilitySnapshot {
            let capabilities = capabilitySnapshot.capabilities
            sections.append("""
            Codex: \(capabilities.version ?? "unknown"); app-server \(capabilities.appServerAvailable ? "yes" : "no"); remote-control \(capabilities.remoteControlAvailable ? "yes" : "no"); thread/read \(capabilities.threadReadAvailable ? "yes" : "no")
            \(formatCodexCapabilityCacheLine(capabilitySnapshot))
            """)
        } else {
            sections.append("Codex capability cache: unavailable or timed out")
        }
        sections.append("Use /codex status verbose for full diagnostics.")
        return sections.joined(separator: "\n\n")
    }

    private func activeApprovalStatusText() -> String {
        switch state.oldestRunningJob?.statusKind {
        case .waitingForUser:
            return "waiting for user input"
        case .waitingForPermission:
            return "waiting for macOS permission recovery"
        default:
            return "none"
        }
    }

    /// The single-batch text ("N item(s)") is preserved verbatim so existing
    /// pinned assertions keep matching; multiple keyed batches upgrade to a
    /// "N queued message(s) in M batch(es)" total.
    private func firstPendingBatchStatusText() -> String {
        guard let batches = state.pendingBatches, !batches.isEmpty else { return "none" }
        if batches.count == 1 {
            return "\(batches[0].items.count) item(s)"
        }
        let totalItems = batches.reduce(0) { $0 + $1.items.count }
        return "\(totalItems) queued message(s) in \(batches.count) batch(es)"
    }

    private func repairStatusText() -> String {
        var parts: [String] = []
        if state.oldestRunningJob != nil {
            parts.append("active job present")
        }
        if let batch = state.lastRecoverablePromptBatch {
            parts.append("recoverable batch rows \(batch.items.map(\.rowId).map(String.init).joined(separator: ","))")
        }
        guard !parts.isEmpty else { return "none" }
        return "\(parts.joined(separator: "; ")); run codexmsgctl-swift repair --dry-run"
    }

    private func pendingInteractiveCallbackStatusText() -> String {
        guard let callback = state.pendingInteractiveCallback else { return "none" }
        var parts = [
            callback.method,
            callback.status,
            "callback \(callback.callbackId)"
        ]
        if let expiresAt = callback.expiresAt {
            parts.append("expires \(expiresAt)")
        }
        if let failure = callback.failureText {
            parts.append("failure \(failure)")
        }
        return parts.joined(separator: "; ")
    }

    private func permissionsCommand(_ parts: [String]) -> String {
        let subcommand = parts.dropFirst().first?.lowercased() ?? "status"
        switch subcommand {
        case "status":
            let config = (try? stores.config.load()) ?? defaultBridgeConfig(paths: paths)
            let broker = config.effectivePermissionBroker
            let status = readPermissionBrokerStatus(paths: paths)
            return """
            Permission broker status:
            Enabled: \(broker.enabled ? "yes" : "no")
            Mode: \(broker.mode)
            Running: \(status?.running == true ? "yes" : "unknown")
            Accessibility trusted: \(status?.accessibilityTrusted == true ? "yes" : "no")
            Last scan: \(status?.lastScanAt ?? "none")
            Last action: \(status?.lastActionAt ?? "none")
            Last update: \(status?.lastSummary ?? "none")
            """
        case "events":
            let events = recentPermissionBrokerEvents(paths: paths, limit: 5)
            guard !events.isEmpty else { return "No permission broker events recorded yet." }
            return "Recent permission broker events:\n" + events.map { event in
                "\(event.timestamp) \(event.kind): \(event.ownerName) \(event.buttonLabel ?? "-") \(event.actionResult)"
            }.joined(separator: "\n")
        case "auto":
            guard parts.count >= 3 else { return "Use /permissions auto on or /permissions auto off." }
            let enabled = parts[2].lowercased() == "on"
            do {
                var config = try stores.config.load()
                var broker = config.effectivePermissionBroker
                broker.enabled = enabled
                config.permissionBroker = broker
                try stores.config.save(config)
                return "Permission broker auto-approval is now \(enabled ? "on" : "off"). Restart the bridge helper if you want the sidecar to pick this up immediately."
            } catch {
                return "I couldn't update permission broker settings: \(error)"
            }
        default:
            return "Use /permissions status, /permissions events, or /permissions auto on|off."
        }
    }

    /// `/new` and `/reset` close a thread so the next prompt starts a fresh
    /// Codex session: an anchored thread wins; otherwise the sole live thread
    /// (preserving the legacy single-session muscle memory); several live
    /// threads close nothing and ask the user to anchor the command.
    private func resetThreadCommand(anchorKey: String?, verb: String) -> String {
        let target: BridgeThread?
        if let anchorKey, let anchored = state.thread(forKey: anchorKey), anchored.closedAt == nil {
            target = anchored
        } else {
            let live = state.liveThreads(now: now())
            if live.count > 1 {
                let names = live.map { "【\($0.displayName)】" }.joined(separator: ", ")
                return "Multiple threads are live: \(names). Reply to one of that thread's messages with \(verb) to pick it."
            }
            target = live.first
        }
        guard let target else {
            return "There is no Codex session to reset. Your next message starts a fresh one."
        }
        if target.activeJob != nil {
            return "A job is currently running in 【\(target.displayName)】. Send /cancel first if you want to stop it and start fresh."
        }
        try? mutateStateAndSave { state in
            state.closeThread(key: target.key, now: now())
        }
        return "Closed 【\(target.displayName)】. Started a fresh Codex session for the next message."
    }

    public func runLocalCommand(_ command: String, anchorKey: String? = nil) -> String {
        let parts = command.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
        let verb = parts.first?.lowercased() ?? command
        if verb == "/cancel" {
            return cancelActiveJob(anchorKey: anchorKey)
        }
        if verb == "/new" || verb == "/reset" {
            return resetThreadCommand(anchorKey: anchorKey, verb: verb)
        }
        if verb == "/help" {
            return """
            Local bridge commands:
            /status - show bridge cursor and Codex session status
            /codex status - show Codex thread, active job, and capability status
            /codex open - open the active Codex thread in Codex.app
            /codex history - summarize recent app-server thread history
            /codex automations - list Codex automation result routes bridged to Messages
            /codex gates - list remaining bridge gates and exact smoke commands
            /codex trusted-gates - inspect trusted Messages gate evidence
            /codex retry-last-send - retry the last retryable outbound text or attachment
            /codex smoke text - send a marked text probe and report delivery evidence
            /codex smoke attachment - send a marked image probe and report delivery evidence
            /codex smoke bridge-attach - verify BRIDGE_ATTACH sends media before success text
            /codex smoke generated-image - ask Codex to create and BRIDGE_ATTACH a marked image
            /codex smoke edit-image-check - ask Codex to edit the latest chat image and BRIDGE_ATTACH the result
            /codex smoke reply-anchor - verify inline-reply anchoring resolves to the probe thread
            /codex smoke tapback - verify a ❓ tapback on a probe message returns that thread's status
            /codex smoke automation - create an inactive marked automation and route
            /codex smoke callback - create a pending callback and verify the next reply is routed to it
            /codex smoke app-server-callback - start a real app-server requestUserInput callback turn and reply to finish it
            /codex smoke mcp-elicitation-callback - start a real app-server MCP elicitation callback turn and reply to finish it
            /codex smoke app-server - verify a normal app-server turn returns a final marked reply
            /codex smoke inbound-image-check - verify the latest trusted inbound image reaches app-server
            /codex smoke outbound-image-check - send an image, then verify "that image" reaches app-server
            /codex smoke chrome|browser|computer-use - verify delegated capability success or blocker text
            /cancel - stop the active Codex job
            /reset or /new - start a fresh Codex session
            /permissions status - show permission broker status
            /permissions events - show recent broker events
            /permissions auto on|off - enable or disable broker auto-clicking
            /help - show this help

            Other slash commands and capability hints are forwarded to Codex.
            """
        }
        if verb == "/codex", parts.dropFirst().first?.lowercased() == "automations" {
            return codexAutomationRoutesText()
        }
        if verb == "/permissions" {
            return permissionsCommand(parts)
        }
        if verb == "/status" {
            let job = state.oldestRunningJob
            let sessionThread = state.primarySessionThread
            return """
            Messages Codex Bridge status:
            Last processed row id: \(state.lastProcessedRowId)
            Last processed guid: \(state.lastProcessedGuid ?? "none")
            Pending batch: \(firstPendingBatchStatusText())
            Active job: \(job?.promptPreview ?? "none")
            Active job status: \(job?.status ?? "none")
            Active job last update: \(job?.lastObservedSummary ?? "none")
            \(runningThreadsStatusText())Repair status: \(repairStatusText())
            Pending interactive callback: \(pendingInteractiveCallbackStatusText())
            Last outbound send: \(lastOutboundSendStatusText())
            Queued next batch: \(firstPendingBatchStatusText())
            Codex session id: \(sessionThread?.codexThreadId ?? "none")
            Codex thread link: \(sessionThread?.codexThreadId.map(codexThreadDeepLink) ?? "none")
            Session expires at: \(sessionThread?.expiresAt ?? "none")
            \(threadRegistrySummaryLine())\(automationRoutesStatusSuffix())
            """
        }
        return "Unsupported local command: \(verb)"
    }

    /// Extends the single-thread `Active job:` trio /status has always shown
    /// with one line per additional RUNNING thread, tagged 【name】 like
    /// /cancel's disambiguation text. Returns "" (no extra line, no blank
    /// line) when there are 0 or 1 running threads so the existing pinned
    /// /status assertions keep matching byte-for-byte.
    private func runningThreadsStatusText() -> String {
        let running = state.runningThreads()
        guard running.count > 1 else { return "" }
        let lines = running.map { thread -> String in
            let job = thread.activeJob
            return "Thread 【\(thread.displayName)】: \(job?.promptPreview ?? "none") - status \(job?.status ?? "none") - \(job?.lastObservedSummary ?? "none")"
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Compact registry summary appended at the end of /status so the
    /// existing line-by-line assertions above it are unaffected regardless
    /// of thread count.
    private func threadRegistrySummaryLine() -> String {
        let live = state.liveThreads(now: now())
        guard !live.isEmpty else { return "Threads: none" }
        let runningCount = state.runningThreadKeys().count
        return "Threads: \(live.count) live (\(runningCount) running)"
    }

    /// One /status line for the automation channel, appended only when
    /// routes exist so the pre-automation /status shape is unchanged.
    private func automationRoutesStatusSuffix() -> String {
        let routes = state.automationRoutes ?? []
        guard !routes.isEmpty else { return "" }
        let staleAfterMs = ((try? stores.config.load()) ?? nil)?.effectiveAutomationStaleAfterMs ?? BridgeConstants.defaultAutomationStaleAfterMs
        let staleCount = routes.filter { codexAutomationRouteIsStale($0, staleAfterMs: staleAfterMs, now: now()) }.count
        return "\nAutomations: \(routes.count) routes (\(staleCount) stale)"
    }
}

func interactiveCallbackPrompt(method: String, params: [String: Any]?) -> String {
    if method == "item/tool/requestUserInput" {
        if let questions = params?["questions"] as? [[String: Any]], !questions.isEmpty {
            return questions.map { question in
                let header = question["header"] as? String
                let text = question["question"] as? String ?? question["prompt"] as? String ?? "Codex is asking for input."
                return [header, text].compactMap { $0 }.joined(separator: ": ")
            }.joined(separator: "\n")
        }
        if let prompt = params?["prompt"] as? String, !prompt.isEmpty {
            return prompt
        }
    }
    if method == "mcpServer/elicitation/request" {
        if let message = params?["message"] as? String, !message.isEmpty {
            return message
        }
        if let request = params?["request"] as? [String: Any],
           let message = request["message"] as? String,
           !message.isEmpty {
            return message
        }
    }
    return "Codex is asking for input."
}

func interactiveCallbackSuccessResponse(method: String, answer: String, params: [String: Any]?) -> [String: Any] {
    if method == "item/tool/requestUserInput" {
        let questionIds = ((params?["questions"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
        let ids = questionIds.isEmpty ? ["response"] : questionIds
        let answers = Dictionary(uniqueKeysWithValues: ids.map { ($0, ["answers": [answer]]) })
        return ["result": ["answers": answers]]
    }
    if method == "mcpServer/elicitation/request" {
        return [
            "result": [
                "action": "accept",
                "content": ["response": answer],
                "_meta": NSNull()
            ]
        ]
    }
    return ["result": [:]]
}

func interactiveCallbackCancelResponse(method: String, answer: String?, params: [String: Any]?) -> [String: Any] {
    if method == "item/tool/requestUserInput" {
        return ["result": ["answers": [:]]]
    }
    if method == "mcpServer/elicitation/request" {
        return [
            "result": [
                "action": "cancel",
                "content": NSNull(),
                "_meta": NSNull()
            ]
        ]
    }
    return ["result": [:]]
}
