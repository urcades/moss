import Foundation

public enum StoreError: Error, CustomStringConvertible {
    case validation(String)

    public var description: String {
        switch self {
        case .validation(let message): message
        }
    }
}

public func ensureRuntimeDirectories(_ paths: RuntimePaths) throws {
    for url in [paths.appSupportDir, paths.stateDir, paths.tmpDir, paths.logsDir, paths.permissionBrokerDir] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}

public func defaultBridgeConfig(paths: RuntimePaths, codexCommand: String? = nil) -> BridgeConfig {
    BridgeConfig(
        allowedSender: BridgeConstants.defaultAllowedSender,
        trustedSenders: nil,
        pollIntervalMs: BridgeConstants.defaultPollIntervalMs,
        batchWindowMs: BridgeConstants.defaultBatchWindowMs,
        chunkSize: BridgeConstants.defaultChunkSize,
        ackDelayMs: BridgeConstants.defaultAckDelayMs,
        timeoutMs: BridgeConstants.defaultTimeoutMs,
        sessionTtlMs: BridgeConstants.defaultSessionTtlMs,
        homeAccessRoot: paths.homeDir.path,
        messagesDbPath: paths.defaultMessagesDbPath.path,
        osascriptCommand: "/usr/bin/osascript",
        codex: CodexConfig(
            command: codexCommand ?? "/Applications/Codex.app/Contents/Resources/codex",
            cwd: paths.defaultCodexCwd.path,
            model: "gpt-5.4",
            reasoningEffort: "xhigh",
            stylePrompt: BridgeConstants.defaultStylePrompt,
            extraArgs: []
        ),
        outgoingAttachmentMode: "restricted",
        outgoingAttachmentRoots: defaultOutgoingAttachmentRoots(homeAccessRoot: paths.homeDir.path),
        outgoingAttachmentExtensions: defaultOutgoingAttachmentExtensions(),
        longTaskProgressIntervalMs: BridgeConstants.defaultLongTaskProgressIntervalMs,
        longTaskMilestoneMinIntervalMs: BridgeConstants.defaultLongTaskMilestoneMinIntervalMs,
        activeJobAckEnabled: true,
        activeJobAckText: BridgeConstants.defaultActiveJobAckText,
        permissionBroker: defaultPermissionBrokerConfig()
    )
}

public func defaultOutgoingAttachmentExtensions() -> [String] {
    ["png", "jpg", "jpeg", "gif", "heic", "tif", "tiff", "bmp", "webp", "pdf"]
}

public func defaultOutgoingAttachmentRoots(homeAccessRoot: String) -> [String] {
    [
        homeAccessRoot,
        NSTemporaryDirectory(),
        "/tmp",
        "/private/tmp"
    ]
}

public func defaultPermissionBrokerConfig() -> PermissionBrokerConfig {
    PermissionBrokerConfig(
        enabled: false,
        mode: "broadAuto",
        scanIntervalMs: BridgeConstants.defaultPermissionBrokerScanIntervalMs,
        recoveryTimeoutMs: BridgeConstants.defaultPermissionBrokerRecoveryTimeoutMs,
        maxRecoveryAttempts: BridgeConstants.defaultPermissionBrokerMaxRecoveryAttempts,
        trustedRequesters: [
            "Codex",
            "Computer Use",
            "CUAService",
            "OpenAI",
            "com.openai.codex",
            "com.openai.sky.CUAService",
            BridgeConstants.appBundleIdentifier,
            BridgeConstants.helperBundleIdentifier,
            BridgeConstants.permissionBrokerBundleIdentifier,
            "Messages Codex Bridge",
            "Messages Codex Bridge Helper",
            "Messages Codex Permission Broker"
        ],
        trustedPromptOwners: [
            "SecurityAgent",
            "CoreServicesUIAgent",
            "UserNotificationCenter",
            "System Settings",
            "SystemUIServer",
            "Messages",
            "Contacts",
            "Safari",
            "Codex"
        ],
        positiveButtonLabels: ["Allow", "OK", "Continue", "Always Allow", "Open System Settings"],
        ignoredButtonLabels: ["Don't Allow", "Don’t Allow", "Deny", "Cancel", "Not Now", "Later"]
    )
}

public enum SafetyProfile: String, Sendable {
    case standard
    case permissive
    case preserve
}

public func applySafetyProfile(_ profile: SafetyProfile, to config: inout BridgeConfig) {
    switch profile {
    case .standard:
        config.outgoingAttachmentMode = "restricted"
        config.outgoingAttachmentRoots = defaultOutgoingAttachmentRoots(homeAccessRoot: config.homeAccessRoot)
        config.outgoingAttachmentExtensions = defaultOutgoingAttachmentExtensions()
        var broker = config.effectivePermissionBroker
        broker.enabled = false
        config.permissionBroker = broker
    case .permissive:
        config.outgoingAttachmentMode = "fullAccess"
        config.outgoingAttachmentRoots = ["/"]
        config.outgoingAttachmentExtensions = ["*"]
        var broker = config.effectivePermissionBroker
        broker.enabled = true
        broker.mode = "broadAuto"
        config.permissionBroker = broker
    case .preserve:
        return
    }
}

public func defaultBridgeState() -> BridgeState {
    BridgeState(
        lastProcessedGuid: nil,
        lastProcessedRowId: 0,
        pendingBatch: nil,
        activeJob: nil,
        codexSession: CodexSessionState()
    )
}

public func validateConfig(_ config: BridgeConfig) throws {
    for (name, value) in [
        ("pollIntervalMs", config.pollIntervalMs),
        ("batchWindowMs", config.batchWindowMs),
        ("chunkSize", config.chunkSize),
        ("timeoutMs", config.timeoutMs),
        ("sessionTtlMs", config.sessionTtlMs),
        ("longTaskProgressIntervalMs", config.effectiveLongTaskProgressIntervalMs),
        ("longTaskMilestoneMinIntervalMs", config.effectiveLongTaskMilestoneMinIntervalMs),
        ("automationStaleAfterMs", config.effectiveAutomationStaleAfterMs),
        ("permissionBroker.scanIntervalMs", config.effectivePermissionBroker.scanIntervalMs),
        ("permissionBroker.recoveryTimeoutMs", config.effectivePermissionBroker.recoveryTimeoutMs),
        ("permissionBroker.maxRecoveryAttempts", config.effectivePermissionBroker.maxRecoveryAttempts),
        ("codex.maxConcurrentThreads", config.codex.maxConcurrentThreads ?? BridgeConstants.defaultMaxConcurrentThreads),
        ("codex.maxThreads", config.codex.maxThreads ?? BridgeConstants.defaultMaxThreads),
        ("codex.threadTtlMs", config.codex.threadTtlMs ?? BridgeConstants.defaultThreadTtlMs)
    ] where value <= 0 {
        throw StoreError.validation("Config field \(name) must be positive.")
    }
    if config.ackDelayMs < 0 { throw StoreError.validation("Config field ackDelayMs must be zero or positive.") }
    if config.messagesDbPath.isEmpty { throw StoreError.validation("Config field messagesDbPath is required.") }
    if config.codex.command.isEmpty { throw StoreError.validation("Config.codex.command is required.") }
    if config.codex.cwd.isEmpty { throw StoreError.validation("Config.codex.cwd is required.") }
    if let sandbox = config.codex.sandboxPolicy, !BridgeConstants.allowedCodexSandboxPolicies.contains(sandbox) {
        throw StoreError.validation("Config.codex.sandboxPolicy must be one of \(BridgeConstants.allowedCodexSandboxPolicies.sorted().joined(separator: ", ")).")
    }
    if let approval = config.codex.approvalPolicy, !BridgeConstants.allowedCodexApprovalPolicies.contains(approval) {
        throw StoreError.validation("Config.codex.approvalPolicy must be one of \(BridgeConstants.allowedCodexApprovalPolicies.sorted().joined(separator: ", ")).")
    }
    if let rpcTimeout = config.codex.rpcTimeoutMs, rpcTimeout <= 0 {
        throw StoreError.validation("Config.codex.rpcTimeoutMs must be positive.")
    }
    if let dispatchModel = config.codex.dispatchModel,
       dispatchModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw StoreError.validation("Config.codex.dispatchModel must be non-empty when present (or omitted to disable the dispatcher).")
    }
    if let idleMax = config.pollIdleMaxIntervalMs, idleMax < config.pollIntervalMs {
        throw StoreError.validation("Config field pollIdleMaxIntervalMs must be greater than or equal to pollIntervalMs.")
    }
}

public extension BridgeConfig {
    var effectiveTrustedSenders: [String] {
        let trusted = normalizedTrustedSenderList(trustedSenders ?? [])
        if !trusted.isEmpty { return trusted }
        return normalizedTrustedSenderList([allowedSender])
    }

    var effectiveLongTaskProgressIntervalMs: Int { longTaskProgressIntervalMs ?? BridgeConstants.defaultLongTaskProgressIntervalMs }
    var effectiveLongTaskMilestoneMinIntervalMs: Int { longTaskMilestoneMinIntervalMs ?? BridgeConstants.defaultLongTaskMilestoneMinIntervalMs }
    var effectiveActiveJobAckEnabled: Bool { activeJobAckEnabled ?? true }
    var effectiveActiveJobAckText: String { activeJobAckText ?? BridgeConstants.defaultActiveJobAckText }
    var effectivePermissionBroker: PermissionBrokerConfig { permissionBroker ?? defaultPermissionBrokerConfig() }
    var effectiveOutgoingAttachmentMode: String { outgoingAttachmentMode ?? "restricted" }
    var effectiveOutgoingAttachmentRoots: [String] {
        outgoingAttachmentRoots ?? defaultOutgoingAttachmentRoots(homeAccessRoot: homeAccessRoot)
    }
    var effectiveOutgoingAttachmentExtensions: [String] { outgoingAttachmentExtensions ?? defaultOutgoingAttachmentExtensions() }
    var effectivePollIdleBackoffEnabled: Bool { pollIdleBackoffEnabled ?? true }
    var effectivePollIdleMaxIntervalMs: Int { pollIdleMaxIntervalMs ?? BridgeConstants.defaultPollIdleMaxIntervalMs }
    var effectiveAutomationStaleAfterMs: Int { automationStaleAfterMs ?? BridgeConstants.defaultAutomationStaleAfterMs }

    mutating func syncTrustedSenders(_ senders: [String]) {
        let normalized = normalizedTrustedSenderList(senders)
        trustedSenders = normalized
        allowedSender = normalized.first ?? ""
    }
}

public extension CodexConfig {
    var effectiveSandboxPolicy: String { sandboxPolicy ?? BridgeConstants.defaultCodexSandboxPolicy }
    var effectiveApprovalPolicy: String { approvalPolicy ?? BridgeConstants.defaultCodexApprovalPolicy }
    var effectiveMaxConcurrentThreads: Int { maxConcurrentThreads ?? BridgeConstants.defaultMaxConcurrentThreads }
    var effectiveMaxThreads: Int { maxThreads ?? BridgeConstants.defaultMaxThreads }
    var effectiveThreadTtlMs: Int { threadTtlMs ?? BridgeConstants.defaultThreadTtlMs }
    /// The Phase 3 dispatcher is opt-in: nil (the shipped default) disables
    /// model-based routing entirely, so Phase 1 behavior holds until the
    /// user configures a model. Blank values read as disabled here and are
    /// rejected by validateConfig.
    var effectiveDispatchModel: String? {
        guard let trimmed = dispatchModel?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}


public func normalizedTrustedSenderList(_ senders: [String]) -> [String] {
    var identities = Set<String>()
    var results: [String] = []
    for sender in senders {
        let trimmed = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        let identity = normalizedTrustedSenderIdentity(trimmed)
        guard !identity.isEmpty, identities.insert(identity).inserted else { continue }
        results.append(trimmed)
    }
    return results
}

public final class JSONFileStore<Value: Codable>: @unchecked Sendable {
    private let url: URL
    private let defaultValue: () -> Value
    private let writeLock: NSRecursiveLock

    public init(url: URL, defaultValue: @escaping () -> Value) {
        self.url = url
        self.defaultValue = defaultValue
        self.writeLock = JSONFileWriteLocks.lock(for: url)
    }

    public func load() throws -> Value {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return defaultValue()
        }
        let data = try Data(contentsOf: url)
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch {
            let backup = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).corrupt-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.copyItem(at: url, to: backup)
            return defaultValue()
        }
    }

    public func save(_ value: Value) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let valueToWrite: Value
        if let incoming = value as? BridgeState,
           let existing = try? load() as? BridgeState {
            valueToWrite = mergeBridgeStateForConcurrentSave(incoming: incoming, existing: existing) as! Value
        } else {
            valueToWrite = value
        }
        let data = try JSONEncoder.pretty.encode(valueToWrite)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    @discardableResult
    public func update(_ transform: (inout Value) throws -> Void) throws -> Value {
        writeLock.lock()
        defer { writeLock.unlock() }
        var value = try load()
        try transform(&value)
        try save(value)
        return try load()
    }

    public func ensureExists() throws -> Value {
        let value = try load()
        try save(value)
        return value
    }
}

private final class JSONFileWriteLocks: @unchecked Sendable {
    private static let shared = JSONFileWriteLocks()
    private let registryLock = NSLock()
    private var locks: [String: NSRecursiveLock] = [:]

    static func lock(for url: URL) -> NSRecursiveLock {
        shared.lockForURL(url)
    }

    private func lockForURL(_ url: URL) -> NSRecursiveLock {
        let key = url.standardizedFileURL.path
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = locks[key] {
            return existing
        }
        let lock = NSRecursiveLock()
        lock.name = "JSONFileStore:\(key)"
        locks[key] = lock
        return lock
    }
}

private func mergeBridgeStateForConcurrentSave(incoming: BridgeState, existing: BridgeState) -> BridgeState {
    var merged = incoming
    let routes = mergeAutomationRoutes(incoming: incoming.automationRoutes ?? [], existing: existing.automationRoutes ?? [])
    merged.automationRoutes = routes.isEmpty ? nil : routes
    let mediaRefs = mergeRecentMediaRefs(incoming: incoming.recentMediaRefs ?? [], existing: existing.recentMediaRefs ?? [])
    merged.recentMediaRefs = mediaRefs.isEmpty ? nil : mediaRefs
    let liveSmokeResults = mergeLiveSmokeResults(incoming: incoming.liveSmokeResults ?? [], existing: existing.liveSmokeResults ?? [])
    merged.liveSmokeResults = liveSmokeResults.isEmpty ? nil : liveSmokeResults
    let streamPublishLedger = mergeStreamPublishLedger(incoming: incoming.streamPublishLedger ?? [:], existing: existing.streamPublishLedger ?? [:])
    merged.streamPublishLedger = streamPublishLedger.isEmpty ? nil : streamPublishLedger
    let threads = mergeThreads(incoming: incoming.threads ?? [], existing: existing.threads ?? [])
    // nil is a sentinel: `threads == nil` gates the legacy migration in
    // BridgeStateThreadMutations. An empty-but-migrated [] must be preserved,
    // so only both-sides-nil collapses to nil (unlike sentMessageIndex below).
    merged.threads = incoming.threads == nil && existing.threads == nil ? nil : threads
    let sentIndex = mergeSentMessageIndex(incoming: incoming.sentMessageIndex ?? [], existing: existing.sentMessageIndex ?? [])
    merged.sentMessageIndex = sentIndex.isEmpty ? nil : sentIndex
    merged.automationCreationStatus = latestAutomationCreationStatus(
        incoming: incoming.automationCreationStatus,
        existing: existing.automationCreationStatus
    )
    merged.pendingInteractiveCallback = mergePendingInteractiveCallback(
        incoming: incoming.pendingInteractiveCallback,
        existing: existing.pendingInteractiveCallback
    )
    // The keyed list unions by destination so two threads failing across
    // interleaved saves both stay replayable; the legacy singular field
    // remains last-writer-wins because set/take maintain it as a mirror of
    // the writer's most recent entry (nil after a take must stick).
    let recoverableBatches = mergeRecoverablePromptBatches(
        incoming: incoming.lastRecoverablePromptBatches ?? [],
        existing: existing.lastRecoverablePromptBatches ?? []
    )
    merged.lastRecoverablePromptBatches = recoverableBatches.isEmpty ? nil : recoverableBatches
    merged.lastRecoverablePromptBatch = incoming.lastRecoverablePromptBatch
    merged.lastOutboundSend = mergeLastOutboundSend(
        incoming: incoming.lastOutboundSend,
        existing: existing.lastOutboundSend
    )
    merged.activeJob = mergeActiveJob(
        incoming: incoming.activeJob,
        existing: existing.activeJob
    )
    merged.codexSurfaceCheck = mergeCodexSurfaceCheck(
        incoming: incoming.codexSurfaceCheck,
        existing: existing.codexSurfaceCheck
    )
    // Once a registry exists it is authoritative: re-derive the legacy
    // activeJob/codexSession mirrors from the merged registry so they cannot
    // diverge from it (they were merged independently above). Guarded on nil
    // so a pre-migration legacy activeJob is never wiped.
    if merged.threads != nil {
        merged.syncLegacyMirrors()
    }
    return merged
}

private func mergeStreamPublishLedger(incoming: [String: StreamPublishRecord], existing: [String: StreamPublishRecord], now: Date = Date()) -> [String: StreamPublishRecord] {
    // Prune the disk side with the same TTL policy as in-memory pruning, so
    // entries dropped by prunedStreamPublishLedger stay dropped across the
    // concurrent-save merge instead of being resurrected from disk.
    var merged = prunedStreamPublishLedger(existing, now: now)
    for (guid, record) in incoming {
        merged[guid] = latestStreamPublishRecord(incoming: record, existing: existing[guid])
    }
    return merged
}

private func latestStreamPublishRecord(incoming: StreamPublishRecord, existing: StreamPublishRecord?) -> StreamPublishRecord {
    guard let existing else { return incoming }
    let incomingRank = streamPublishStatusRank(incoming.status)
    let existingRank = streamPublishStatusRank(existing.status)
    if incomingRank != existingRank {
        return incomingRank > existingRank ? incoming : existing
    }
    let incomingTime = incoming.finishedAt ?? incoming.startedAt ?? incoming.receivedAt
    let existingTime = existing.finishedAt ?? existing.startedAt ?? existing.receivedAt
    if incomingTime == existingTime {
        return streamPublishStatusRank(incoming.status) >= streamPublishStatusRank(existing.status) ? incoming : existing
    }
    return incomingTime >= existingTime ? incoming : existing
}

private func streamPublishStatusRank(_ status: String) -> Int {
    switch status {
    case StreamPublishStatus.failed, StreamPublishStatus.succeeded: return 4
    case StreamPublishStatus.running: return 3
    case StreamPublishStatus.waitingMedia: return 2
    case StreamPublishStatus.claimed: return 1
    default: return 0
    }
}

private func mergeAutomationRoutes(incoming: [CodexAutomationRoute], existing: [CodexAutomationRoute]) -> [CodexAutomationRoute] {
    var byId = Dictionary(uniqueKeysWithValues: existing.map { ($0.automationId, $0) })
    for route in incoming {
        if let current = byId[route.automationId] {
            byId[route.automationId] = mergeAutomationRoute(incoming: route, existing: current)
        } else {
            byId[route.automationId] = route
        }
    }
    return byId.values.sorted { lhs, rhs in
        if lhs.createdAt == rhs.createdAt { return lhs.automationId < rhs.automationId }
        return lhs.createdAt < rhs.createdAt
    }
}

private func mergeRecentMediaRefs(incoming: [RecentMediaRef], existing: [RecentMediaRef]) -> [RecentMediaRef] {
    var byKey = Dictionary(uniqueKeysWithValues: existing.map { (recentMediaRefKey($0), $0) })
    for ref in incoming {
        byKey[recentMediaRefKey(ref)] = ref
    }
    let merged = byKey.values.sorted { lhs, rhs in
        if lhs.createdAt == rhs.createdAt { return lhs.path < rhs.path }
        return lhs.createdAt < rhs.createdAt
    }
    return Array(merged.suffix(30))
}

private func mergeLiveSmokeResults(incoming: [LiveSmokeResult], existing: [LiveSmokeResult]) -> [LiveSmokeResult] {
    var merged = existing
    for result in incoming {
        merged = updatedLiveSmokeResults(merged, with: result)
    }
    return merged
}

private func recentMediaRefKey(_ ref: RecentMediaRef) -> String {
    "\(ref.direction)|\(ref.rowId.map(String.init) ?? "-")|\(ref.handleId)|\(ref.service)|\(ref.path)"
}

private func mergeAutomationRoute(incoming: CodexAutomationRoute, existing: CodexAutomationRoute) -> CodexAutomationRoute {
    let incomingDeliveryIsLatest = latestNonNilTimestamp(incoming.lastDeliveredAt, existing.lastDeliveredAt) == incoming.lastDeliveredAt
    let lastSeenSessionId = incomingDeliveryIsLatest
        ? (incoming.lastSeenSessionId ?? incoming.lastDeliveredSessionId ?? existing.lastSeenSessionId)
        : (existing.lastSeenSessionId ?? incoming.lastSeenSessionId)
    let lastDeliveredSessionId = incomingDeliveryIsLatest
        ? (incoming.lastDeliveredSessionId ?? existing.lastDeliveredSessionId)
        : (existing.lastDeliveredSessionId ?? incoming.lastDeliveredSessionId)
    let lastDeliveredAt = latestNonNilTimestamp(incoming.lastDeliveredAt, existing.lastDeliveredAt)
    // Latest warning stamp wins, EXCEPT that a delivery at or after the
    // warning clears it (delivery re-arms the alarm and must win even
    // against a save that still carries the old stamp). A warning newer
    // than the last delivery is a fresh episode and sticks.
    var staleWarnedAt = latestNonNilTimestamp(incoming.staleWarnedAt, existing.staleWarnedAt)
    if let warnedAt = staleWarnedAt, let deliveredAt = lastDeliveredAt, deliveredAt >= warnedAt {
        staleWarnedAt = nil
    }
    return CodexAutomationRoute(
        automationId: incoming.automationId,
        name: incoming.name,
        recipient: incoming.recipient,
        service: incoming.service,
        createdFromGuid: incoming.createdFromGuid ?? existing.createdFromGuid,
        createdFromRowId: incoming.createdFromRowId ?? existing.createdFromRowId,
        createdAt: min(incoming.createdAt, existing.createdAt),
        lastSeenSessionId: lastSeenSessionId,
        lastDeliveredSessionId: lastDeliveredSessionId,
        lastDeliveredAt: lastDeliveredAt,
        // Stable once chosen: newest-wins/backfill so a save that predates
        // the first delivery can never erase the persisted thread key.
        threadKey: incoming.threadKey ?? existing.threadKey,
        staleWarnedAt: staleWarnedAt
    )
}

private func latestAutomationCreationStatus(incoming: AutomationCreationStatus?, existing: AutomationCreationStatus?) -> AutomationCreationStatus? {
    switch (incoming, existing) {
    case let (incoming?, existing?):
        return incoming.updatedAt >= existing.updatedAt ? incoming : existing
    case let (incoming?, nil):
        return incoming
    case let (nil, existing?):
        return existing
    case (nil, nil):
        return nil
    }
}

private func mergePendingInteractiveCallback(incoming: PendingInteractiveCallback?, existing: PendingInteractiveCallback?) -> PendingInteractiveCallback? {
    switch (incoming, existing) {
    case let (incoming?, existing?):
        return incoming.createdAt >= existing.createdAt ? incoming : existing
    case let (incoming?, nil):
        return incoming
    case let (nil, existing?):
        return pendingInteractiveCallbackIsTerminal(existing) ? nil : existing
    case (nil, nil):
        return nil
    }
}

private func mergeLastOutboundSend(incoming: OutboundSendRecord?, existing: OutboundSendRecord?) -> OutboundSendRecord? {
    switch (incoming, existing) {
    case let (incoming?, existing?):
        if incoming.attemptId == existing.attemptId {
            return outboundSendRecordRank(incoming) >= outboundSendRecordRank(existing) ? incoming : existing
        }
        return incoming.startedAt >= existing.startedAt ? incoming : existing
    case let (incoming?, nil):
        return incoming
    case let (nil, existing?):
        return existing
    case (nil, nil):
        return nil
    }
}

private func mergeActiveJob(incoming: ActiveJob?, existing: ActiveJob?) -> ActiveJob? {
    guard var incoming, let existing else { return incoming }
    guard let incomingJobId = incoming.jobId,
          let existingJobId = existing.jobId,
          incomingJobId == existingJobId else {
        return incoming
    }
    incoming.codexPid = incoming.codexPid ?? existing.codexPid
    incoming.codexSessionId = incoming.codexSessionId ?? existing.codexSessionId
    incoming.codexTurnId = incoming.codexTurnId ?? existing.codexTurnId
    incoming.outputPath = incoming.outputPath ?? existing.outputPath
    incoming.sessionLogPath = incoming.sessionLogPath ?? existing.sessionLogPath
    incoming.lastProgressAt = latestNonNilTimestamp(incoming.lastProgressAt, existing.lastProgressAt)
    incoming.lastUserUpdateAt = latestNonNilTimestamp(incoming.lastUserUpdateAt, existing.lastUserUpdateAt)
    incoming.lastEventAt = latestNonNilTimestamp(incoming.lastEventAt, existing.lastEventAt)
    incoming.lastObservedSummary = latestActiveJobSummary(incoming: incoming, existing: existing)
    incoming.permissionRecoveryAttempts = max(incoming.permissionRecoveryAttempts ?? 0, existing.permissionRecoveryAttempts ?? 0)
    incoming.waitingForPermissionSince = incoming.waitingForPermissionSince ?? existing.waitingForPermissionSince
    incoming.lastPermissionEventId = incoming.lastPermissionEventId ?? existing.lastPermissionEventId
    incoming.recoverableBatch = incoming.recoverableBatch ?? existing.recoverableBatch
    return incoming
}

/// Forward-biased: the side with the newest lastCheckedAt wins wholesale,
/// but lastVerifiedAt never regresses and a warn signature is never lost to
/// a stale writer (so the drift alarm cannot double-warn after a merge).
private func mergeCodexSurfaceCheck(incoming: CodexSurfaceCheckState?, existing: CodexSurfaceCheckState?) -> CodexSurfaceCheckState? {
    switch (incoming, existing) {
    case (nil, nil):
        return nil
    case let (incoming?, nil):
        return incoming
    case let (nil, existing?):
        return existing
    case let (incoming?, existing?):
        var merged = incoming.lastCheckedAt >= existing.lastCheckedAt ? incoming : existing
        let older = incoming.lastCheckedAt >= existing.lastCheckedAt ? existing : incoming
        merged.lastVerifiedAt = latestNonNilTimestamp(merged.lastVerifiedAt, older.lastVerifiedAt)
        // A verified result (no missing methods, no failure) intentionally
        // clears the signature so a future regression re-warns; only
        // backfill from the stale side while the episode is still open.
        let verified = merged.missingMethods == nil && merged.lastFailureDetail == nil && merged.lastVerifiedAt == merged.lastCheckedAt
        if !verified {
            merged.lastWarnedSignature = merged.lastWarnedSignature ?? older.lastWarnedSignature
        }
        return merged
    }
}

private func mergeThreads(incoming: [BridgeThread], existing: [BridgeThread]) -> [BridgeThread] {
    var byKey = Dictionary(uniqueKeysWithValues: existing.map { ($0.key, $0) })
    for thread in incoming {
        if let current = byKey[thread.key] {
            byKey[thread.key] = mergeThread(incoming: thread, existing: current)
        } else {
            byKey[thread.key] = thread
        }
    }
    return byKey.values.sorted { lhs, rhs in
        if lhs.createdAt == rhs.createdAt { return lhs.key < rhs.key }
        return lhs.createdAt < rhs.createdAt
    }
}

private func mergeThread(incoming: BridgeThread, existing: BridgeThread) -> BridgeThread {
    let (newer, older) = incoming.lastActivityAt >= existing.lastActivityAt
        ? (incoming, existing)
        : (existing, incoming)
    var merged = newer
    merged.codexThreadId = newer.codexThreadId ?? older.codexThreadId
    merged.cwd = newer.cwd ?? older.cwd
    merged.summary = newer.summary ?? older.summary
    merged.createdAt = min(newer.createdAt, older.createdAt)
    // nil-backfill means unpin code must set `false`, never nil, or a merge
    // against an older pinned copy resurrects the pin.
    merged.pinned = newer.pinned ?? older.pinned
    // Tombstones win: a close newer than the other side's activity sticks.
    if let closedAt = newer.closedAt ?? older.closedAt {
        let liveSide = newer.closedAt == nil ? newer : older
        if closedAt >= liveSide.lastActivityAt || (newer.closedAt != nil && older.closedAt != nil) {
            merged.closedAt = closedAt
            merged.activeJob = nil
            merged.status = ThreadStatus.idle.rawValue
        } else {
            merged.closedAt = nil
        }
    }
    if merged.closedAt == nil {
        merged.activeJob = mergeActiveJob(incoming: newer.activeJob, existing: older.activeJob)
    }
    return merged
}

// Union has a deliberate forward-biased cost: a batch consumed by "try again"
// can resurrect on disk when another destination's save unions it back
// (removal has no tombstone). Bounded by the cap, replace-by-destination, and
// consume-on-take; the fold clears everything only when the legacy mirror is
// nil. Don't "fix" either half in isolation.
private func mergeRecoverablePromptBatches(incoming: [PendingBatch], existing: [PendingBatch]) -> [PendingBatch] {
    var byDestination: [String: PendingBatch] = [:]
    // existing first, then incoming with >=: the newest startedAt wins per
    // destination and the incoming (newer-knowledge) side wins ties.
    for batch in existing + incoming {
        let key = recoverableBatchDestinationKey(batch)
        guard let current = byDestination[key] else {
            byDestination[key] = batch
            continue
        }
        if recoverableBatchStartedAt(batch) >= recoverableBatchStartedAt(current) {
            byDestination[key] = batch
        }
    }
    let merged = byDestination.values.sorted { lhs, rhs in
        let lhsDate = recoverableBatchStartedAt(lhs)
        let rhsDate = recoverableBatchStartedAt(rhs)
        if lhsDate == rhsDate { return recoverableBatchDestinationKey(lhs) < recoverableBatchDestinationKey(rhs) }
        return lhsDate < rhsDate
    }
    return Array(merged.suffix(maxRecoverablePromptBatchEntries))
}

private func recoverableBatchDestinationKey(_ batch: PendingBatch) -> String {
    "\(batch.threadKey ?? "")|\(batch.handleId)|\(batch.service)"
}

private func recoverableBatchStartedAt(_ batch: PendingBatch) -> Date {
    DateCodec.parse(batch.startedAt) ?? .distantPast
}

private func mergeSentMessageIndex(incoming: [SentMessageRef], existing: [SentMessageRef]) -> [SentMessageRef] {
    var byGuid = Dictionary(uniqueKeysWithValues: existing.map { ($0.guid, $0) })
    for ref in incoming {
        byGuid[ref.guid] = ref
    }
    let merged = byGuid.values.sorted { lhs, rhs in
        if lhs.sentAt == rhs.sentAt { return lhs.guid < rhs.guid }
        return lhs.sentAt < rhs.sentAt
    }
    return Array(merged.suffix(maxSentMessageIndexEntries))
}

private func latestActiveJobSummary(incoming: ActiveJob, existing: ActiveJob) -> String? {
    guard let incomingSummary = incoming.lastObservedSummary else { return existing.lastObservedSummary }
    guard let existingSummary = existing.lastObservedSummary else { return incomingSummary }
    let incomingDate = DateCodec.parse(incoming.lastEventAt) ?? DateCodec.parse(incoming.lastProgressAt) ?? .distantPast
    let existingDate = DateCodec.parse(existing.lastEventAt) ?? DateCodec.parse(existing.lastProgressAt) ?? .distantPast
    return incomingDate >= existingDate ? incomingSummary : existingSummary
}

private func outboundSendRecordRank(_ record: OutboundSendRecord) -> Int {
    switch record.status {
    case "delivered": return 5
    case "failed": return 4
    case "dbObserved": return 3
    case "sentToMessages": return 2
    case "queued", "sending": return 1
    default: return record.completedAt == nil ? 0 : 2
    }
}

private func pendingInteractiveCallbackIsTerminal(_ callback: PendingInteractiveCallback) -> Bool {
    ["completed", "answered", "canceled", "cancelled", "timedOut", "timeout", "failed"].contains(callback.status)
}

private func latestNonNilTimestamp(_ lhs: String?, _ rhs: String?) -> String? {
    switch (lhs, rhs) {
    case let (lhs?, rhs?):
        return lhs >= rhs ? lhs : rhs
    case let (lhs?, nil):
        return lhs
    case let (nil, rhs?):
        return rhs
    case (nil, nil):
        return nil
    }
}

public extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

public final class RuntimeStores {
    public let paths: RuntimePaths
    public let config: JSONFileStore<BridgeConfig>
    public let state: JSONFileStore<BridgeState>

    public init(paths: RuntimePaths) {
        self.paths = paths
        self.config = JSONFileStore(url: paths.configPath) { defaultBridgeConfig(paths: paths) }
        self.state = JSONFileStore(url: paths.statePath) { defaultBridgeState() }
    }
}

public func mergeThreadsForTesting(incoming: [BridgeThread], existing: [BridgeThread]) -> [BridgeThread] {
    mergeThreads(incoming: incoming, existing: existing)
}
public func mergeSentMessageIndexForTesting(incoming: [SentMessageRef], existing: [SentMessageRef]) -> [SentMessageRef] {
    mergeSentMessageIndex(incoming: incoming, existing: existing)
}
public func mergeRecoverablePromptBatchesForTesting(incoming: [PendingBatch], existing: [PendingBatch]) -> [PendingBatch] {
    mergeRecoverablePromptBatches(incoming: incoming, existing: existing)
}
