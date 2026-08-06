import Foundation

internal func runAsyncBlocking<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = LockedResultBox<T>()
    Task {
        do {
            box.set(.success(try await operation()))
        } catch {
            box.set(.failure(error))
        }
        semaphore.signal()
    }
    semaphore.wait()
    return try box.get()
}

private final class LockedResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?

    func set(_ value: Result<T, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try result!.get()
    }
}

internal struct CancelTransition {
    var message: String
    var processPid: Int32?
    var cancelTaskJobId: String?
}

internal func bridgeLocalCommandName(_ text: String) -> String? {
    let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["/codex status", "/codex status verbose", "/codex open", "/codex history", "/codex automations", "/codex gates", "/codex gates verbose", "/codex trusted-gates", "/codex trusted-gates runbook", "/codex retry-last-send"].contains(normalized) || isCodexSmokeCommand(normalized) {
        return "/codex"
    }
    let command = normalized.split(separator: " ").first.map(String.init)
    guard let command, command != "/codex", BridgeConstants.localCommands.contains(command) else { return nil }
    return command
}

internal func localCommandName(_ text: String) -> String? {
    bridgeLocalCommandName(text)
}

internal func isCodexSmokeCommand(_ text: String) -> Bool {
    let subcommand = codexSmokeSubcommand(text)
    return supportedBridgeCodexSmokeSubcommands.contains(subcommand)
}

func codexSmokeSubcommand(_ text: String) -> String {
    let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(separator: " ").map(String.init)
    guard parts.count == 3, parts[0] == "/codex", parts[1] == "smoke" else { return "" }
    return parts[2]
}

private let supportedBridgeCodexSmokeSubcommands: Set<String> = [
    "text",
    "attachment",
    "bridge-attach",
    "generated-image",
    "edit-image-check",
    "automation",
    "callback",
    "app-server-callback",
    "mcp-elicitation-callback",
    "app-server",
    "inbound-image-check",
    "outbound-image-check",
    "chrome",
    "browser",
    "computer-use",
    "reply-anchor",
    "tapback"
]

internal func failureText(_ error: CodexBackendFailure) -> String {
    if let blocked = error.blockedText {
        let safeBlocked = safeUserVisibleBlockerText(blocked) ?? "The bridge suppressed an unsafe internal diagnostic instead of texting it."
        return "Codex was blocked by a local permission or automation request:\n\(safeBlocked)"
    }
    if error.timedOut {
        return "I hit the bridge timeout while working on that. Please try again."
    }
    return "I hit an error while working on that. Please try again."
}

internal func isRetryLastPromptText(_ text: String) -> Bool {
    let normalized = canonicalPromptText(text)
    let exact = [
        "again",
        "retry",
        "try again",
        "ok try again",
        "okay try again",
        "please try again",
        "please retry",
        "retry that",
        "try that again",
        "rerun that",
        "run that again"
    ]
    return exact.contains(normalized)
}

internal func configForPrompt(_ config: BridgeConfig, request: PromptRequest) -> BridgeConfig {
    guard usesLongTaskTimeout(request.promptText) else { return config }
    var adjusted = config
    adjusted.timeoutMs = max(config.timeoutMs, config.sessionTtlMs)
    return adjusted
}

/// Phase 5 bridge-context digest: a compact, bounded block prepended once
/// per prompt (inside the instruction area, never per-message noise) that
/// tells the session what the bridge already knows — the primary thread,
/// other live threads, and automation routes — built purely from existing
/// state with no extra model calls. This is what lets "update my TODO
/// thread" resolve in prose: the agent sees the name and can act.
///
/// Bounds: at most 5 lines total; the primary line, at most 4 other
/// threads, at most 5 routes (with a "+N more" tail); summaries truncated
/// to 80 chars. Empty sections are omitted; nil when there is nothing.
// TODO: Scope this digest to the sender for multi-sender setups, following
// the dispatcher's precedent (its registry digest filters threads by
// batch.handleId/service before prompting).
internal func bridgeContextDigest(state: BridgeState, staleAfterMs: Int, now: Date) -> String? {
    func describe(_ thread: BridgeThread) -> String {
        let summary = thread.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !summary.isEmpty else { return thread.displayName }
        return "\(thread.displayName) (\(truncateForMessages(summary, limit: 80)))"
    }
    let live = state.liveThreads(now: now).sorted { $0.lastActivityAt > $1.lastActivityAt }
    let primary = live.first { $0.pinned != true }
    var lines: [String] = []
    if let primary {
        lines.append("primary thread \(describe(primary)).")
    }
    let others = live.filter { $0.key != primary?.key }.prefix(4)
    if !others.isEmpty {
        lines.append("Other live threads: \(others.map(describe).joined(separator: "; ")).")
    }
    let routes = state.automationRoutes ?? []
    if !routes.isEmpty {
        let shown = routes.prefix(5).map { route in
            "\(route.name) (\(codexAutomationRouteIsStale(route, staleAfterMs: staleAfterMs, now: now) ? "stale" : "healthy"))"
        }
        let tail = routes.count > 5 ? "; +\(routes.count - 5) more" : ""
        lines.append("Automation routes: \(shown.joined(separator: ", "))\(tail).")
    }
    guard !lines.isEmpty else { return nil }
    lines = Array(lines.prefix(5))
    lines[0] = "Bridge context: \(lines[0])"
    return lines.joined(separator: "\n")
}

/// Prepends the digest exactly once, separated from the user prompt.
internal func promptTextWithBridgeContext(digest: String?, promptText: String) -> String {
    guard let digest, !digest.isEmpty else { return promptText }
    return "\(digest)\n\n\(promptText)"
}

internal func usesLongTaskTimeout(_ promptText: String) -> Bool {
    let text = promptText.lowercased()
    let longTaskHints = [
        "long-running",
        "long running",
        "until ",
        "keep going",
        "keep working",
        "play ",
        "monitor ",
        "watch ",
        "wait ",
        "run for",
        "for an hour",
        "for 1 hour",
        "for two hours",
        "for 2 hours",
        "once you",
        "when you",
        "after you"
    ]
    return longTaskHints.contains { text.contains($0) }
}

internal let missingInboundAttachmentDeferWindowSeconds: TimeInterval = 30

internal func shouldDeferMessageForMissingAttachments(
    _ message: MessageItem,
    now: Date,
    deferWindowSeconds: TimeInterval = missingInboundAttachmentDeferWindowSeconds
) -> Bool {
    guard !message.attachments.isEmpty,
          let receivedAt = message.receivedAt.flatMap(DateCodec.parse),
          now.timeIntervalSince(receivedAt) <= deferWindowSeconds else {
        return false
    }
    return message.attachments.contains { attachment in
        guard let path = attachment.absolutePath else { return false }
        return !FileManager.default.fileExists(atPath: path)
    }
}

/// Follow-up prompt queued when a 👎 lands on an idle thread's reply.
internal let tapbackRethinkPromptText = "The user rejected your previous answer with a thumbs-down. Stop and rethink the approach, then revise."

/// One-line acknowledgment texted (once per batch open) when an anchored
/// message is queued behind a RUNNING thread's current job.
internal let steeringQueuedAckText = "(queued — applies when the current step finishes)"

internal let emptyTrustedSendersWarningText = "No trusted senders configured: the bridge is running but will ignore all inbound messages until one is added via Trusted Senders or mossctl."

internal func shouldWarnEmptyTrustedSenders(config: BridgeConfig) -> Bool {
    config.effectiveTrustedSenders.isEmpty
}

internal let pollIdleBackoffThresholdTicks = 30

internal func nextPollIntervalMs(currentMs: Int, idleTicks: Int, config: BridgeConfig, hasPendingWork: Bool) -> Int {
    let base = config.pollIntervalMs
    guard config.effectivePollIdleBackoffEnabled, !hasPendingWork, idleTicks > pollIdleBackoffThresholdTicks else {
        return base
    }
    let cap = max(base, config.effectivePollIdleMaxIntervalMs)
    let grown = Double(max(base, currentMs)) * 1.5
    return min(cap, max(base, Int(grown.rounded())))
}

internal let streamPublishLedgerTTLSeconds: TimeInterval = 7 * 24 * 60 * 60

internal func streamPublishStatusIsTerminal(_ status: String) -> Bool {
    status == StreamPublishStatus.succeeded || status == StreamPublishStatus.failed
}

internal func prunedStreamPublishLedger(
    _ ledger: [String: StreamPublishRecord],
    now: Date,
    maxAgeSeconds: TimeInterval = streamPublishLedgerTTLSeconds
) -> [String: StreamPublishRecord] {
    ledger.filter { _, record in
        guard streamPublishStatusIsTerminal(record.status) else { return true }
        guard let timestamp = DateCodec.parse(record.finishedAt ?? record.receivedAt) else { return true }
        return now.timeIntervalSince(timestamp) <= maxAgeSeconds
    }
}

internal func outgoingAttachmentsWereRequested(in promptText: String) -> Bool {
    let text = promptText.lowercased()
    let attachmentRequestHints = [
        "send me ",
        "send back",
        "send it back",
        "send over",
        "send it over",
        "send this over",
        "send that over",
        "send the file",
        "send a file",
        "send an attachment",
        "send the attachment",
        "send the image",
        "send an image",
        "send a screenshot",
        "attach ",
        "as an attachment",
        "return an attachment",
        "return the attachment",
        "return the file",
        "return it as a file",
        "text me the file",
        "share the file",
        "share it back"
    ]
    return attachmentRequestHints.contains { text.contains($0) }
}
