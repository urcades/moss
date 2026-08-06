import Foundation

package enum StoreError: Error, CustomStringConvertible {
    case validation(String)

    package var description: String {
        switch self {
        case .validation(let message): message
        }
    }
}

internal func ensureRuntimeDirectories(_ paths: RuntimePaths) throws {
    for url in [paths.appSupportDir, paths.stateDir, paths.tmpDir, paths.logsDir, paths.permissionBrokerDir, paths.runtimeMetricsDir] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}

/// Bundled Codex CLI locations, newest app layout first. The 0.144+ desktop
/// release ships the CLI inside ChatGPT.app and removed Codex.app entirely.
internal let bundledCodexCommandCandidates: [String] = [
    "/Applications/ChatGPT.app/Contents/Resources/codex",
    "/Applications/Codex.app/Contents/Resources/codex"
]

internal func resolvedBundledCodexCommand() -> String {
    bundledCodexCommandCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
        ?? bundledCodexCommandCandidates[0]
}

package func defaultBridgeConfig(paths: RuntimePaths, codexCommand: String? = nil) -> BridgeConfig {
    BridgeConfig(
        allowedSender: BridgeConstants.defaultAllowedSender,
        trustedSenders: nil,
        pollIntervalMs: BridgeConstants.defaultPollIntervalMs,
        batchWindowMs: BridgeConstants.defaultBatchWindowMs,
        chunkSize: BridgeConstants.defaultChunkSize,
        timeoutMs: BridgeConstants.defaultTimeoutMs,
        sessionTtlMs: BridgeConstants.defaultSessionTtlMs,
        homeAccessRoot: paths.homeDir.path,
        messagesDbPath: paths.defaultMessagesDbPath.path,
        osascriptCommand: "/usr/bin/osascript",
        codex: CodexConfig(
            command: codexCommand ?? resolvedBundledCodexCommand(),
            cwd: paths.defaultCodexCwd.path,
            model: "gpt-5.4",
            reasoningEffort: "xhigh"
        ),
        outgoingAttachmentMode: "restricted",
        outgoingAttachmentRoots: defaultOutgoingAttachmentRoots(homeAccessRoot: paths.homeDir.path),
        outgoingAttachmentExtensions: defaultOutgoingAttachmentExtensions(),
        longTaskProgressIntervalMs: BridgeConstants.defaultLongTaskProgressIntervalMs,
        activeJobAckEnabled: true,
        activeJobAckText: BridgeConstants.defaultActiveJobAckText,
        automationScanMode: nil,
        permissionBroker: defaultPermissionBrokerConfig()
    )
}

internal func defaultOutgoingAttachmentExtensions() -> [String] {
    ["png", "jpg", "jpeg", "gif", "heic", "tif", "tiff", "bmp", "webp", "pdf"]
}

internal func defaultOutgoingAttachmentRoots(homeAccessRoot: String) -> [String] {
    [
        homeAccessRoot,
        NSTemporaryDirectory(),
        "/tmp",
        "/private/tmp"
    ]
}

internal func defaultPermissionBrokerConfig() -> PermissionBrokerConfig {
    PermissionBrokerConfig(
        enabled: false,
        mode: "broadAuto",
        scanIntervalMs: BridgeConstants.defaultPermissionBrokerScanIntervalMs,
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

package enum SafetyProfile: String, Sendable {
    case standard
    case permissive
    case preserve
}

internal func applySafetyProfile(_ profile: SafetyProfile, to config: inout BridgeConfig) {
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

internal func defaultBridgeState() -> BridgeState {
    BridgeState(
        lastProcessedGuid: nil,
        lastProcessedRowId: 0,
        pendingBatch: nil,
        activeJob: nil,
        codexSession: CodexSessionState()
    )
}

package func validateConfig(_ config: BridgeConfig) throws {
    for (name, value) in [
        ("pollIntervalMs", config.pollIntervalMs),
        ("batchWindowMs", config.batchWindowMs),
        ("chunkSize", config.chunkSize),
        ("timeoutMs", config.timeoutMs),
        ("sessionTtlMs", config.sessionTtlMs),
        ("longTaskProgressIntervalMs", config.effectiveLongTaskProgressIntervalMs),
        ("automationStaleAfterMs", config.effectiveAutomationStaleAfterMs),
        ("permissionBroker.scanIntervalMs", config.effectivePermissionBroker.scanIntervalMs),
        ("codex.threadTtlMs", config.codex.threadTtlMs ?? BridgeConstants.defaultThreadTtlMs)
    ] where value <= 0 {
        throw StoreError.validation("Config field \(name) must be positive.")
    }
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
    if config.codex.effectiveReuseAppServerConnections {
        throw StoreError.validation("Config.codex.reuseAppServerConnections is unavailable in 0.11.0 because measured startup cost is below the pooling threshold; use false.")
    }
    if let idleMax = config.pollIdleMaxIntervalMs, idleMax < config.pollIntervalMs {
        throw StoreError.validation("Config field pollIdleMaxIntervalMs must be greater than or equal to pollIntervalMs.")
    }
    if let mode = config.automationScanMode, AutomationScanMode(rawValue: mode) == nil {
        throw StoreError.validation("Config field automationScanMode must be one of legacy, shadow, cursor.")
    }
    if let mode = config.messagesDatabaseMode, MessagesDatabaseMode(rawValue: mode) == nil {
        throw StoreError.validation("Config field messagesDatabaseMode must be one of cli, shadow, native.")
    }
    if let mode = config.permissionBrokerMode, PermissionBrokerRuntimeMode(rawValue: mode) == nil {
        throw StoreError.validation("Config field permissionBrokerMode must be one of poll, shadow, event.")
    }
}

package extension BridgeConfig {
    var effectiveTrustedSenders: [String] {
        let trusted = normalizedTrustedSenderList(trustedSenders ?? [])
        if !trusted.isEmpty { return trusted }
        return normalizedTrustedSenderList([allowedSender])
    }

    var effectiveLongTaskProgressIntervalMs: Int { longTaskProgressIntervalMs ?? BridgeConstants.defaultLongTaskProgressIntervalMs }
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
    var effectiveAutomationScanMode: AutomationScanMode {
        automationScanMode.flatMap(AutomationScanMode.init(rawValue:)) ?? .legacy
    }
    var effectiveMessagesDatabaseMode: MessagesDatabaseMode {
        messagesDatabaseMode.flatMap(MessagesDatabaseMode.init(rawValue:)) ?? .cli
    }
    var effectivePermissionBrokerMode: PermissionBrokerRuntimeMode {
        permissionBrokerMode.flatMap(PermissionBrokerRuntimeMode.init(rawValue:)) ?? .poll
    }

    mutating func syncTrustedSenders(_ senders: [String]) {
        let normalized = normalizedTrustedSenderList(senders)
        trustedSenders = normalized
        allowedSender = normalized.first ?? ""
    }
}

package extension CodexConfig {
    var effectiveSandboxPolicy: String { sandboxPolicy ?? BridgeConstants.defaultCodexSandboxPolicy }
    var effectiveApprovalPolicy: String { approvalPolicy ?? BridgeConstants.defaultCodexApprovalPolicy }
    var effectiveThreadTtlMs: Int { threadTtlMs ?? BridgeConstants.defaultThreadTtlMs }
    var effectiveReuseAppServerConnections: Bool { reuseAppServerConnections ?? false }
}


package func normalizedTrustedSenderList(_ senders: [String]) -> [String] {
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

package final class JSONFileStore<Value: Codable>: @unchecked Sendable {
    private let url: URL
    private let defaultValue: () -> Value
    private let writeLock: NSRecursiveLock
    private let metrics: any RuntimeMetricsRecording

    package init(
        url: URL,
        defaultValue: @escaping () -> Value,
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current
    ) {
        self.url = url
        self.defaultValue = defaultValue
        self.writeLock = JSONFileWriteLocks.lock(for: url)
        self.metrics = metrics
    }

    package func load() throws -> Value {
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

    package func save(_ value: Value) throws {
        _ = try save(value, recordsMetrics: true)
    }

    @discardableResult
    internal func saveIfChangedUnmetered(_ value: Value) throws -> Bool {
        try save(value, recordsMetrics: false)
    }

    private func save(_ value: Value, recordsMetrics: Bool) throws -> Bool {
        let recordsStateSave = value is BridgeState
        if recordsStateSave && recordsMetrics { metrics.recordStateSaveAttempt() }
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
        if let existingData = try? Data(contentsOf: url), existingData == data {
            if recordsStateSave && recordsMetrics { metrics.recordStateSaveSkippedUnchanged() }
            return false
        }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
        if recordsStateSave && recordsMetrics { metrics.recordStateWrite() }
        return true
    }

    @discardableResult
    package func update(_ transform: (inout Value) throws -> Void) throws -> Value {
        writeLock.lock()
        defer { writeLock.unlock() }
        var value = try load()
        try transform(&value)
        try save(value)
        return try load()
    }

    package func ensureExists() throws -> Value {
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
    // Single recoverable slot: last-writer-wins (nil after a take must
    // stick). The retired keyed list never survives a save.
    merged.lastRecoverablePromptBatches = nil
    merged.lastRecoverablePromptBatch = incoming.lastRecoverablePromptBatch
    merged.lastOutboundSend = mergeLastOutboundSend(
        incoming: incoming.lastOutboundSend,
        existing: existing.lastOutboundSend
    )
    merged.codexSurfaceCheck = mergeCodexSurfaceCheck(
        incoming: incoming.codexSurfaceCheck,
        existing: existing.codexSurfaceCheck
    )
    let cursors = mergeAutomationScanCursors(
        incoming: incoming.automationScanCursors ?? [:],
        existing: existing.automationScanCursors ?? [:]
    )
    merged.automationScanCursors = cursors.isEmpty ? nil : cursors
    let observations = mergeAutomationRolloutObservations(
        incoming: incoming.automationRolloutObservations ?? [:],
        existing: existing.automationRolloutObservations ?? [:]
    )
    merged.automationRolloutObservations = observations.isEmpty ? nil : observations
    // Legacy decode-only carriers (activeJob, pendingBatch, codexSession
    // session fields) simply ride along on the incoming side: nothing writes
    // them post-migration, so forward-bias is trivially correct.
    return merged
}

private func mergeAutomationRolloutObservations(
    incoming: [String: AutomationRolloutObservation],
    existing: [String: AutomationRolloutObservation]
) -> [String: AutomationRolloutObservation] {
    var merged = existing
    for (identity, candidate) in incoming {
        if let prior = merged[identity], prior.updatedAt > candidate.updatedAt { continue }
        merged[identity] = candidate
    }
    let sorted = merged.sorted { lhs, rhs in
        lhs.value.updatedAt == rhs.value.updatedAt ? lhs.key < rhs.key : lhs.value.updatedAt > rhs.value.updatedAt
    }
    let bounded = Array(sorted.prefix(128)).map { ($0.key, $0.value) }
    return Dictionary(uniqueKeysWithValues: bounded)
}

private func mergeAutomationScanCursors(
    incoming: [String: AutomationScanCursor],
    existing: [String: AutomationScanCursor]
) -> [String: AutomationScanCursor] {
    var merged = existing
    for (automationId, candidate) in incoming {
        guard let prior = existing[automationId] else {
            merged[automationId] = candidate
            continue
        }
        if candidate.rolloutIdentity == prior.rolloutIdentity {
            if let priorInvalidatedAt = prior.invalidatedAt,
               candidate.invalidatedAt == nil,
               candidate.updatedAt < priorInvalidatedAt {
                continue
            } else if prior.invalidatedAt != nil && candidate.invalidatedAt == nil && candidate.updatedAt >= (prior.invalidatedAt ?? prior.updatedAt) {
                merged[automationId] = candidate
            } else if candidate.invalidatedAt != nil && candidate.updatedAt >= prior.updatedAt {
                merged[automationId] = candidate
            } else if candidate.committedByteOffset > prior.committedByteOffset ||
                (candidate.committedByteOffset == prior.committedByteOffset && candidate.updatedAt >= prior.updatedAt) {
                merged[automationId] = candidate
            }
        } else if candidate.updatedAt >= prior.updatedAt {
            merged[automationId] = candidate
        }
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
    merged.timeSliceId = newer.timeSliceId ?? older.timeSliceId
    merged.cwd = newer.cwd ?? older.cwd
    merged.summary = newer.summary ?? older.summary
    merged.createdAt = min(newer.createdAt, older.createdAt)
    // nil-backfill means unpin code must set `false`, never nil, or a merge
    // against an older pinned copy resurrects the pin.
    merged.pinned = newer.pinned ?? older.pinned
    // Fixed slices own a civil-time end boundary. Concurrent writers may
    // carry a legacy/sliding expiry, but no save is allowed to extend the
    // slice after its deterministic end.
    if merged.timeSliceId != nil {
        switch (newer.expiresAt, older.expiresAt) {
        case let (lhs?, rhs?): merged.expiresAt = min(lhs, rhs)
        case let (lhs?, nil): merged.expiresAt = lhs
        case let (nil, rhs?): merged.expiresAt = rhs
        case (nil, nil): merged.expiresAt = nil
        }
    }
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

package extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

package final class RuntimeStores {
    package let paths: RuntimePaths
    package let config: JSONFileStore<BridgeConfig>
    package let state: JSONFileStore<BridgeState>

    package init(
        paths: RuntimePaths,
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current
    ) {
        self.paths = paths
        self.config = JSONFileStore(url: paths.configPath) { defaultBridgeConfig(paths: paths) }
        self.state = JSONFileStore(url: paths.statePath, defaultValue: { defaultBridgeState() }, metrics: metrics)
    }
}

internal func mergeThreadsForTesting(incoming: [BridgeThread], existing: [BridgeThread]) -> [BridgeThread] {
    mergeThreads(incoming: incoming, existing: existing)
}
internal func mergeSentMessageIndexForTesting(incoming: [SentMessageRef], existing: [SentMessageRef]) -> [SentMessageRef] {
    mergeSentMessageIndex(incoming: incoming, existing: existing)
}
