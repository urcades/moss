import Foundation

package enum BridgeConstants {
    package static let appName = "MessagesLLMBridge"
    package static let appBundleIdentifier = "com.moss.MessagesCodexBridge"
    package static let helperBundleIdentifier = "com.moss.MessagesCodexBridge.Helper"
    package static let permissionBrokerBundleIdentifier = "com.moss.MessagesCodexBridge.PermissionBroker"
    package static let helperLaunchAgentLabel = "com.moss.MessagesCodexBridge.Helper"
    package static let permissionBrokerLaunchAgentLabel = "com.moss.MessagesCodexBridge.PermissionBroker"
    package static let defaultAllowedSender = ""
    package static let defaultPollIntervalMs = 2_000
    package static let defaultBatchWindowMs = 11_000
    package static let defaultChunkSize = 1_200
    package static let defaultTimeoutMs = 15 * 60 * 1_000
    package static let defaultSessionTtlMs = 4 * 60 * 60 * 1_000
    /// Legacy 12-hour thread TTL retained for decoding and non-slice records.
    /// Fixed Day/Night conversation tasks ignore it and persist their civil
    /// boundary in `BridgeThread.expiresAt`.
    package static let defaultThreadTtlMs = 12 * 60 * 60 * 1_000
    package static let defaultLongTaskProgressIntervalMs = 30_000
    package static let defaultPermissionBrokerScanIntervalMs = 500
    package static let defaultActiveJobAckText = "I'm on it. I'll send updates here as I make progress."
    package static let defaultCodexSandboxPolicy = "danger-full-access"
    package static let defaultCodexApprovalPolicy = "never"
    package static let defaultPollIdleMaxIntervalMs = 10_000
    /// 36 hours: one missed daily run plus slack before the bridge raises
    /// the automation staleness alarm.
    package static let defaultAutomationStaleAfterMs = 36 * 60 * 60 * 1_000
    /// Hardcoded concurrency bound for drainQueue gating: the primary
    /// conversation plus a couple of reply-to-digest turns is all the thin
    /// model ever runs at once. No longer configurable (Phase 6 subtraction).
    package static let maxConcurrentThreads = 3
    package static let allowedCodexSandboxPolicies: Set<String> = ["danger-full-access", "workspace-write", "read-only"]
    package static let allowedCodexApprovalPolicies: Set<String> = ["never", "untrusted", "on-request", "on-failure"]
    package static let localCommands: Set<String> = ["/status", "/cancel", "/reset", "/new", "/help", "/permissions", "/codex"]
    package static let baseBridgeInstructions = """
    You are replying through Apple Messages on a Mac.
    Return plain text only.
    Do not include ANSI color codes.
    Avoid heavy markdown, code fences, and tables unless the user explicitly asks for them.
    When you create or save an image, screenshot, PDF, document, archive, or other file artifact that should be sent to the user, include a separate line `BRIDGE_ATTACH: /absolute/path/to/file`.
    For long work, send concise user-visible heartbeat updates by including a separate line `BRIDGE_PROGRESS: brief status`.
    You are running inside the Apple Messages bridge helper. Do not stop, restart, kickstart, bootout, unload, reinstall, or replace the Messages bridge helper or permission broker from a Messages-triggered turn. Do not run `codexmsgctl-swift start`, `launchctl kickstart`, `launchctl bootout`, or similar lifecycle commands for this bridge from inside the turn; report that a manual or out-of-band helper restart is needed instead.
    Orchestration: you have shell access and the `codex` CLI on disk. To run work in a separate Codex session, use `codex exec` (non-interactive) in an appropriate directory. To schedule future or recurring work for yourself or another session, create an automation under `~/.codex/automations/<id>/automation.toml` the way existing automations there are structured; the bridge relays completed automation runs back to this chat automatically.
    Never assume `codex_app.*` tools exist here; they are desktop-app-only and unavailable in bridge turns.
    For long multitask work, prefer one scheduled automation over busy-waiting.
    Output only the text that should be sent back as the message reply.
    """
}

package struct CodexConfig: Codable, Equatable, Sendable {
    package var command: String
    package var cwd: String
    package var model: String?
    package var reasoningEffort: String?
    package var serviceTier: String?
    package var sandboxPolicy: String?
    package var approvalPolicy: String?
    package var rpcTimeoutMs: Int?
    package var threadTtlMs: Int?
    /// Reserved compatibility switch for a future bounded app-server pool.
    /// One-shot process isolation remains authoritative in 0.11.0.
    package var reuseAppServerConnections: Bool? = nil
}

package struct BridgeConfig: Codable, Equatable, Sendable {
    package var allowedSender: String
    package var trustedSenders: [String]?
    package var pollIntervalMs: Int
    package var batchWindowMs: Int
    package var chunkSize: Int
    package var timeoutMs: Int
    package var sessionTtlMs: Int
    package var homeAccessRoot: String
    package var messagesDbPath: String
    package var osascriptCommand: String
    package var codex: CodexConfig
    package var outgoingAttachmentMode: String?
    package var outgoingAttachmentRoots: [String]?
    package var outgoingAttachmentExtensions: [String]?
    package var longTaskProgressIntervalMs: Int?
    package var activeJobAckEnabled: Bool?
    package var activeJobAckText: String?
    package var pollIdleBackoffEnabled: Bool?
    package var pollIdleMaxIntervalMs: Int?
    /// How long an automation route may go without a delivered run (or,
    /// never delivered, since its creation) before the bridge sends one
    /// staleness warning. Nil uses the 36h default.
    package var automationStaleAfterMs: Int?
    /// Nil preserves the pre-Task-5 legacy full-scan authority.
    package var automationScanMode: String?
    package var messagesDatabaseMode: String? = nil
    package var permissionBrokerMode: String? = nil
    package var permissionBroker: PermissionBrokerConfig?
}

package enum AutomationScanMode: String, Codable, Equatable, Sendable {
    case legacy
    case shadow
    case cursor
}

package enum MessagesDatabaseMode: String, Codable, Equatable, Sendable {
    case cli
    case shadow
    case native
}

package enum PermissionBrokerRuntimeMode: String, Codable, Equatable, Sendable {
    case poll
    case shadow
    case event
}

package struct PermissionBrokerConfig: Codable, Equatable, Sendable {
    package var enabled: Bool
    package var mode: String
    package var scanIntervalMs: Int
    package var trustedRequesters: [String]
    package var trustedPromptOwners: [String]
    package var positiveButtonLabels: [String]
    package var ignoredButtonLabels: [String]

    package init(
        enabled: Bool,
        mode: String,
        scanIntervalMs: Int,
        trustedRequesters: [String],
        trustedPromptOwners: [String],
        positiveButtonLabels: [String],
        ignoredButtonLabels: [String]
    ) {
        self.enabled = enabled
        self.mode = mode
        self.scanIntervalMs = scanIntervalMs
        self.trustedRequesters = trustedRequesters
        self.trustedPromptOwners = trustedPromptOwners
        self.positiveButtonLabels = positiveButtonLabels
        self.ignoredButtonLabels = ignoredButtonLabels
    }
}

package struct CodexSessionState: Codable, Equatable, Sendable {
    package var sessionId: String?
    package var startedAt: String?
    package var lastPromptAt: String?
    package var lastCompletedAt: String?
    package var expiresAt: String?
    package var lastErrorAt: String?

    package init(sessionId: String? = nil, startedAt: String? = nil, lastPromptAt: String? = nil, lastCompletedAt: String? = nil, expiresAt: String? = nil, lastErrorAt: String? = nil) {
        self.sessionId = sessionId
        self.startedAt = startedAt
        self.lastPromptAt = lastPromptAt
        self.lastCompletedAt = lastCompletedAt
        self.expiresAt = expiresAt
        self.lastErrorAt = lastErrorAt
    }
}

package struct ActiveJob: Codable, Equatable, Sendable {
    package var jobId: String?
    package var guid: String?
    package var rowId: Int64?
    package var type: String
    package var receivedAt: String
    package var promptPreview: String
    package var recipient: String?
    package var service: String?
    package var startedAt: String?
    package var lastProgressAt: String?
    package var lastUserUpdateAt: String?
    package var lastEventAt: String?
    package var codexPid: Int32?
    package var codexSessionId: String?
    package var codexTurnId: String?
    package var outputPath: String?
    package var sessionLogPath: String?
    package var status: String?
    package var lastObservedSummary: String?
    package var permissionRecoveryAttempts: Int?
    package var waitingForPermissionSince: String?
    package var lastPermissionEventId: String?
    package var recoverableBatch: PendingBatch?
    package var threadKey: String?

    package init(
        jobId: String?,
        guid: String?,
        rowId: Int64?,
        type: String,
        receivedAt: String,
        promptPreview: String,
        recipient: String?,
        service: String?,
        startedAt: String?,
        lastProgressAt: String?,
        lastUserUpdateAt: String?,
        lastEventAt: String?,
        codexPid: Int32?,
        codexSessionId: String?,
        codexTurnId: String? = nil,
        outputPath: String?,
        sessionLogPath: String?,
        status: String?,
        lastObservedSummary: String?,
        permissionRecoveryAttempts: Int?,
        waitingForPermissionSince: String?,
        lastPermissionEventId: String?,
        recoverableBatch: PendingBatch? = nil,
        threadKey: String? = nil
    ) {
        self.jobId = jobId
        self.guid = guid
        self.rowId = rowId
        self.type = type
        self.receivedAt = receivedAt
        self.promptPreview = promptPreview
        self.recipient = recipient
        self.service = service
        self.startedAt = startedAt
        self.lastProgressAt = lastProgressAt
        self.lastUserUpdateAt = lastUserUpdateAt
        self.lastEventAt = lastEventAt
        self.codexPid = codexPid
        self.codexSessionId = codexSessionId
        self.codexTurnId = codexTurnId
        self.outputPath = outputPath
        self.sessionLogPath = sessionLogPath
        self.status = status
        self.lastObservedSummary = lastObservedSummary
        self.permissionRecoveryAttempts = permissionRecoveryAttempts
        self.waitingForPermissionSince = waitingForPermissionSince
        self.lastPermissionEventId = lastPermissionEventId
        self.recoverableBatch = recoverableBatch
        self.threadKey = threadKey
    }
}

/// Typed view of the `ActiveJob.status` strings persisted in state.json.
/// The stored property stays a raw `String` so on-disk state and external
/// tooling keep reading the exact legacy values.
package enum ActiveJobStatus: String, CaseIterable, Codable, Equatable, Sendable {
    case starting
    case running
    case completed
    case failed
    case canceling
    case waitingForUser
    case waitingForPermission
}

extension ActiveJob {
    /// Typed status, or nil when the status is missing or an unknown
    /// (for example future) string that this build does not model.
    package var statusKind: ActiveJobStatus? {
        status.flatMap(ActiveJobStatus.init(rawValue:))
    }

    /// Writes the exact legacy status string for the given typed status.
    package mutating func setStatus(_ kind: ActiveJobStatus) {
        status = kind.rawValue
    }
}

package struct PermissionBrokerStatus: Codable, Equatable, Sendable {
    package var running: Bool
    package var accessibilityTrusted: Bool
    package var mode: String
    package var lastScanAt: String?
    package var lastActionAt: String?
    package var lastEventId: String?
    package var lastSummary: String?
    package var processId: Int32?
    package var shadowStartedAt: String?
    package var shadowObservedPrompts: Int?
    package var shadowMissedPrompts: Int?
    package var shadowMissRate: Double?
    package var eventAuthorityEligible: Bool?

    package init(running: Bool, accessibilityTrusted: Bool, mode: String, lastScanAt: String?, lastActionAt: String?, lastEventId: String?, lastSummary: String?, processId: Int32?, shadowStartedAt: String? = nil, shadowObservedPrompts: Int? = nil, shadowMissedPrompts: Int? = nil, shadowMissRate: Double? = nil, eventAuthorityEligible: Bool? = nil) {
        self.running = running
        self.accessibilityTrusted = accessibilityTrusted
        self.mode = mode
        self.lastScanAt = lastScanAt
        self.lastActionAt = lastActionAt
        self.lastEventId = lastEventId
        self.lastSummary = lastSummary
        self.processId = processId
        self.shadowStartedAt = shadowStartedAt
        self.shadowObservedPrompts = shadowObservedPrompts
        self.shadowMissedPrompts = shadowMissedPrompts
        self.shadowMissRate = shadowMissRate
        self.eventAuthorityEligible = eventAuthorityEligible
    }
}

package struct PermissionBrokerEvent: Codable, Equatable, Sendable {
    package var eventId: String
    package var timestamp: String
    package var kind: String
    package var ownerName: String
    package var ownerBundleId: String?
    package var windowTitle: String
    package var promptText: String
    package var buttonLabel: String?
    package var requesterMatched: String?
    package var actionResult: String
    package var activeJobId: String?

    package init(
        eventId: String = UUID().uuidString,
        timestamp: String = DateCodec.iso(),
        kind: String,
        ownerName: String,
        ownerBundleId: String?,
        windowTitle: String,
        promptText: String,
        buttonLabel: String?,
        requesterMatched: String?,
        actionResult: String,
        activeJobId: String?
    ) {
        self.eventId = eventId
        self.timestamp = timestamp
        self.kind = kind
        self.ownerName = ownerName
        self.ownerBundleId = ownerBundleId
        self.windowTitle = windowTitle
        self.promptText = promptText
        self.buttonLabel = buttonLabel
        self.requesterMatched = requesterMatched
        self.actionResult = actionResult
        self.activeJobId = activeJobId
    }
}

package struct AttachmentRef: Codable, Equatable, Sendable {
    package var attachmentId: Int64
    package var transferName: String?
    package var mimeType: String?
    package var uti: String?
    package var absolutePath: String?
    package var kind: String
    package var exists: Bool

    package init(attachmentId: Int64, transferName: String?, mimeType: String?, uti: String?, absolutePath: String?, kind: String, exists: Bool) {
        self.attachmentId = attachmentId
        self.transferName = transferName
        self.mimeType = mimeType
        self.uti = uti
        self.absolutePath = absolutePath
        self.kind = kind
        self.exists = exists
    }
}

package enum StreamPublishStatus {
    package static let claimed = "claimed"
    package static let waitingMedia = "waiting_media"
    package static let running = "running"
    package static let succeeded = "succeeded"
    package static let failed = "failed"
}

package struct StreamPublishRecord: Codable, Equatable, Sendable {
    package var rowId: Int64
    package var guid: String
    package var receivedAt: String
    package var rawTextHash: String
    package var attachmentIds: [Int64]
    package var eventJsonPath: String?
    package var resultJsonPath: String?
    package var status: String
    package var startedAt: String?
    package var finishedAt: String?
    package var exitCode: Int32?
    package var stdoutTail: String?
    package var stderrTail: String?
    package var publicUrl: String?
    package var commitHash: String?
    package var failureReason: String?
    package var rawText: String?
    package var sender: String?
    package var service: String?
    package var mediaWaitExpiresAt: String?
    package var eventId: String?

    package init(
        rowId: Int64,
        guid: String,
        receivedAt: String,
        rawTextHash: String,
        attachmentIds: [Int64],
        eventJsonPath: String?,
        resultJsonPath: String?,
        status: String,
        startedAt: String?,
        finishedAt: String?,
        exitCode: Int32?,
        stdoutTail: String?,
        stderrTail: String?,
        publicUrl: String?,
        commitHash: String?,
        failureReason: String?,
        rawText: String? = nil,
        sender: String? = nil,
        service: String? = nil,
        mediaWaitExpiresAt: String? = nil,
        eventId: String? = nil
    ) {
        self.rowId = rowId
        self.guid = guid
        self.receivedAt = receivedAt
        self.rawTextHash = rawTextHash
        self.attachmentIds = attachmentIds
        self.eventJsonPath = eventJsonPath
        self.resultJsonPath = resultJsonPath
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.exitCode = exitCode
        self.stdoutTail = stdoutTail
        self.stderrTail = stderrTail
        self.publicUrl = publicUrl
        self.commitHash = commitHash
        self.failureReason = failureReason
        self.rawText = rawText
        self.sender = sender
        self.service = service
        self.mediaWaitExpiresAt = mediaWaitExpiresAt
        self.eventId = eventId
    }
}

package struct MessageItem: Codable, Equatable, Sendable {
    package var rowId: Int64
    package var guid: String
    package var text: String
    package var handleId: String
    package var service: String
    package var receivedAt: String?
    package var attachments: [AttachmentRef]
    package var threadOriginatorGuid: String?
    package var associatedMessageGuid: String?
    package var associatedMessageType: Int?
    /// Custom reaction glyph stored by Messages for type 2006/3006.
    package var associatedMessageEmoji: String?
    /// Text of the message a swipe-reply targets, resolved at intake from
    /// `thread_originator_guid`. Carries the focus signal into the prompt even
    /// when the target is not a bridge-indexed send (agent-sent messages, or
    /// replies within the single sticky thread, where anchoring is a no-op).
    package var repliedToText: String?
    /// Whether the swipe-reply target was sent from this Mac (a bridge or
    /// agent send) rather than by the user; picks the prompt phrasing.
    package var repliedToIsFromMe: Bool?

    package init(
        rowId: Int64,
        guid: String,
        text: String,
        handleId: String,
        service: String,
        receivedAt: String?,
        attachments: [AttachmentRef],
        threadOriginatorGuid: String? = nil,
        associatedMessageGuid: String? = nil,
        associatedMessageType: Int? = nil,
        associatedMessageEmoji: String? = nil,
        repliedToText: String? = nil,
        repliedToIsFromMe: Bool? = nil
    ) {
        self.rowId = rowId
        self.guid = guid
        self.text = text
        self.handleId = handleId
        self.service = service
        self.receivedAt = receivedAt
        self.attachments = attachments
        self.threadOriginatorGuid = threadOriginatorGuid
        self.associatedMessageGuid = associatedMessageGuid
        self.associatedMessageType = associatedMessageType
        self.associatedMessageEmoji = associatedMessageEmoji
        self.repliedToText = repliedToText
        self.repliedToIsFromMe = repliedToIsFromMe
    }
}

package struct PendingBatch: Codable, Equatable, Sendable {
    package var handleId: String
    package var service: String
    package var startedAt: String
    package var deadlineAt: String
    package var items: [MessageItem]
    package var threadKey: String?

    package init(handleId: String, service: String, startedAt: String, deadlineAt: String, items: [MessageItem], threadKey: String? = nil) {
        self.handleId = handleId
        self.service = service
        self.startedAt = startedAt
        self.deadlineAt = deadlineAt
        self.items = items
        self.threadKey = threadKey
    }
}

package struct CodexAutomationRoute: Codable, Equatable, Sendable {
    package var automationId: String
    package var name: String
    package var recipient: String
    package var service: String
    package var createdFromGuid: String?
    package var createdFromRowId: Int64?
    package var createdAt: String
    package var lastSeenSessionId: String?
    package var lastDeliveredSessionId: String?
    package var lastDeliveredAt: String?
    /// Stable key of the pinned registry thread that anchors this route's
    /// deliveries. Persisted on first delivery so the route never re-slugs
    /// even if other threads later claim similar display names.
    package var threadKey: String?
    /// Stamped when the staleness alarm warned for the current episode;
    /// cleared by a successful delivery, which re-arms the alarm. Warnings
    /// fire only while this is nil.
    package var staleWarnedAt: String?

    package init(
        automationId: String,
        name: String,
        recipient: String,
        service: String,
        createdFromGuid: String?,
        createdFromRowId: Int64?,
        createdAt: String,
        lastSeenSessionId: String? = nil,
        lastDeliveredSessionId: String? = nil,
        lastDeliveredAt: String? = nil,
        threadKey: String? = nil,
        staleWarnedAt: String? = nil
    ) {
        self.automationId = automationId
        self.name = name
        self.recipient = recipient
        self.service = service
        self.createdFromGuid = createdFromGuid
        self.createdFromRowId = createdFromRowId
        self.createdAt = createdAt
        self.lastSeenSessionId = lastSeenSessionId
        self.lastDeliveredSessionId = lastDeliveredSessionId
        self.lastDeliveredAt = lastDeliveredAt
        self.threadKey = threadKey
        self.staleWarnedAt = staleWarnedAt
    }
}

package struct OutboundDeliveryEvidence: Codable, Equatable, Sendable {
    package var transport: String
    package var dbRowId: Int64?
    package var dbError: Int?
    package var transferState: Int?
    package var dateDelivered: Int64?
    package var detail: String?
    package var dbGuid: String?

    package init(transport: String, dbRowId: Int64? = nil, dbError: Int? = nil, transferState: Int? = nil, dateDelivered: Int64? = nil, detail: String? = nil, dbGuid: String? = nil) {
        self.transport = transport
        self.dbRowId = dbRowId
        self.dbError = dbError
        self.transferState = transferState
        self.dateDelivered = dateDelivered
        self.detail = detail
        self.dbGuid = dbGuid
    }
}

package struct OutboundSendRecord: Codable, Equatable, Sendable {
    package var attemptId: String
    package var kind: String
    package var recipient: String
    package var service: String
    package var artifact: String?
    package var body: String?
    package var status: String
    package var startedAt: String
    package var completedAt: String?
    package var retryable: Bool
    package var evidence: OutboundDeliveryEvidence?
    package var error: String?

    package init(
        attemptId: String,
        kind: String,
        recipient: String,
        service: String,
        artifact: String?,
        body: String? = nil,
        status: String,
        startedAt: String,
        completedAt: String? = nil,
        retryable: Bool = false,
        evidence: OutboundDeliveryEvidence? = nil,
        error: String? = nil
    ) {
        self.attemptId = attemptId
        self.kind = kind
        self.recipient = recipient
        self.service = service
        self.artifact = artifact
        self.body = body
        self.status = status
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.retryable = retryable
        self.evidence = evidence
        self.error = error
    }
}

package struct RecentMediaRef: Codable, Equatable, Sendable {
    package var direction: String
    package var rowId: Int64?
    package var handleId: String
    package var service: String
    package var path: String
    package var transferName: String?
    package var kind: String
    package var createdAt: String
    package var exists: Bool

    package init(direction: String, rowId: Int64? = nil, handleId: String, service: String, path: String, transferName: String? = nil, kind: String, createdAt: String, exists: Bool) {
        self.direction = direction
        self.rowId = rowId
        self.handleId = handleId
        self.service = service
        self.path = path
        self.transferName = transferName
        self.kind = kind
        self.createdAt = createdAt
        self.exists = exists
    }
}

package struct LiveSmokeResult: Codable, Equatable, Sendable {
    package var name: String
    package var marker: String
    package var status: String
    package var detail: String
    package var threadId: String?
    package var turnId: String?
    package var updatedAt: String

    package init(name: String, marker: String, status: String, detail: String, threadId: String? = nil, turnId: String? = nil, updatedAt: String) {
        self.name = name
        self.marker = marker
        self.status = status
        self.detail = detail
        self.threadId = threadId
        self.turnId = turnId
        self.updatedAt = updatedAt
    }
}

package struct AutomationCreationStatus: Codable, Equatable, Sendable {
    package var automationId: String?
    package var name: String?
    package var sourceRowId: Int64?
    package var sourceGuid: String?
    package var phase: String
    package var createdFilePath: String?
    package var routeStatus: String?
    package var confirmationSendStatus: String?
    package var failureText: String?
    package var updatedAt: String

    package init(automationId: String? = nil, name: String? = nil, sourceRowId: Int64? = nil, sourceGuid: String? = nil, phase: String, createdFilePath: String? = nil, routeStatus: String? = nil, confirmationSendStatus: String? = nil, failureText: String? = nil, updatedAt: String) {
        self.automationId = automationId
        self.name = name
        self.sourceRowId = sourceRowId
        self.sourceGuid = sourceGuid
        self.phase = phase
        self.createdFilePath = createdFilePath
        self.routeStatus = routeStatus
        self.confirmationSendStatus = confirmationSendStatus
        self.failureText = failureText
        self.updatedAt = updatedAt
    }
}

package struct PendingInteractiveCallback: Codable, Equatable, Sendable {
    package var callbackId: String
    package var jobId: String?
    package var jsonRpcId: String?
    package var method: String
    package var recipient: String
    package var service: String
    package var prompt: String
    package var createdAt: String
    package var expiresAt: String?
    package var status: String
    package var failureText: String?
    package var responseText: String?
    package var responseRowId: Int64?
    package var responseGuid: String?
    package var answeredAt: String?
    /// Guid of the bridge-sent message that asked this callback's question.
    /// A tapback answer must anchor to exactly this message; nil (legacy
    /// states, or sinks without delivery guids) keeps thread-level binding.
    package var questionGuid: String?

    package init(callbackId: String, jobId: String? = nil, jsonRpcId: String? = nil, method: String, recipient: String, service: String, prompt: String, createdAt: String, expiresAt: String? = nil, status: String, failureText: String? = nil, responseText: String? = nil, responseRowId: Int64? = nil, responseGuid: String? = nil, answeredAt: String? = nil, questionGuid: String? = nil) {
        self.callbackId = callbackId
        self.jobId = jobId
        self.jsonRpcId = jsonRpcId
        self.method = method
        self.recipient = recipient
        self.service = service
        self.prompt = prompt
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.status = status
        self.failureText = failureText
        self.responseText = responseText
        self.responseRowId = responseRowId
        self.responseGuid = responseGuid
        self.answeredAt = answeredAt
        self.questionGuid = questionGuid
    }
}

package struct BridgeState: Codable, Equatable, Sendable {
    package var lastProcessedGuid: String?
    package var lastProcessedRowId: Int64
    /// Legacy decode-only carrier: read exclusively by the one-time registry
    /// migration (pre-registry state.json files), never maintained. Nil after
    /// migration; steady-state batching lives in `pendingBatches`.
    package var pendingBatch: PendingBatch?
    /// Legacy decode-only carrier: read exclusively by the one-time registry
    /// migration, never maintained. Nil after migration; jobs live inside
    /// their owning `threads` entry.
    package var activeJob: ActiveJob?
    /// `sessionId`/`expiresAt` are legacy decode-only carriers read
    /// exclusively by the one-time registry migration and nilled after it;
    /// the remaining timestamps are live /status diagnostics.
    package var codexSession: CodexSessionState
    package var automationRoutes: [CodexAutomationRoute]?
    package var lastOutboundSend: OutboundSendRecord?
    package var recentMediaRefs: [RecentMediaRef]?
    package var liveSmokeResults: [LiveSmokeResult]?
    package var automationCreationStatus: AutomationCreationStatus?
    package var pendingInteractiveCallback: PendingInteractiveCallback?
    package var lastRecoverablePromptBatch: PendingBatch?
    package var streamPublishLedger: [String: StreamPublishRecord]?
    package var threads: [BridgeThread]?
    package var sentMessageIndex: [SentMessageRef]?
    package var pendingBatches: [PendingBatch]?
    /// Retired (Phase 6): the 0.8.x keyed recoverable-batch list. Kept only
    /// so old state.json files still decode; folded away (always nil after
    /// any recoverable-slot mutation or save) — never read.
    package var lastRecoverablePromptBatches: [PendingBatch]?
    package var codexSurfaceCheck: CodexSurfaceCheckState?
    package var automationScanCursors: [String: AutomationScanCursor]?
    package var automationRolloutObservations: [String: AutomationRolloutObservation]?

    package init(lastProcessedGuid: String?, lastProcessedRowId: Int64, pendingBatch: PendingBatch?, activeJob: ActiveJob?, codexSession: CodexSessionState, automationRoutes: [CodexAutomationRoute]? = nil, lastOutboundSend: OutboundSendRecord? = nil, recentMediaRefs: [RecentMediaRef]? = nil, liveSmokeResults: [LiveSmokeResult]? = nil, automationCreationStatus: AutomationCreationStatus? = nil, pendingInteractiveCallback: PendingInteractiveCallback? = nil, lastRecoverablePromptBatch: PendingBatch? = nil, streamPublishLedger: [String: StreamPublishRecord]? = nil, threads: [BridgeThread]? = nil, sentMessageIndex: [SentMessageRef]? = nil, pendingBatches: [PendingBatch]? = nil, lastRecoverablePromptBatches: [PendingBatch]? = nil, codexSurfaceCheck: CodexSurfaceCheckState? = nil, automationScanCursors: [String: AutomationScanCursor]? = nil, automationRolloutObservations: [String: AutomationRolloutObservation]? = nil) {
        self.lastProcessedGuid = lastProcessedGuid
        self.lastProcessedRowId = lastProcessedRowId
        self.pendingBatch = pendingBatch
        self.activeJob = activeJob
        self.codexSession = codexSession
        self.automationRoutes = automationRoutes
        self.lastOutboundSend = lastOutboundSend
        self.recentMediaRefs = recentMediaRefs
        self.liveSmokeResults = liveSmokeResults
        self.automationCreationStatus = automationCreationStatus
        self.pendingInteractiveCallback = pendingInteractiveCallback
        self.lastRecoverablePromptBatch = lastRecoverablePromptBatch
        self.streamPublishLedger = streamPublishLedger
        self.threads = threads
        self.sentMessageIndex = sentMessageIndex
        self.pendingBatches = pendingBatches
        self.lastRecoverablePromptBatches = lastRecoverablePromptBatches
        self.codexSurfaceCheck = codexSurfaceCheck
        self.automationScanCursors = automationScanCursors
        self.automationRolloutObservations = automationRolloutObservations
    }
}

/// Bounded path-free parser continuity for rollouts that currently contain
/// no completion for a routed automation.
package struct AutomationRolloutObservation: Codable, Equatable, Sendable {
    package var rolloutIdentity: String
    package var committedByteOffset: UInt64
    package var observedFileSize: UInt64
    package var observedModificationStamp: UInt64
    package var observedChangeStamp: UInt64
    package var committedBoundaryFingerprint: String?
    package var committedBoundaryLength: UInt64?
    package var continuityEvidenceVersion: Int?
    package var rolloutSessionId: String?
    package var pendingAutomationId: String?
    package var classification: String
    package var routeSetFingerprint: String
    package var updatedAt: String

    package init(
        rolloutIdentity: String,
        committedByteOffset: UInt64,
        observedFileSize: UInt64,
        observedModificationStamp: UInt64,
        observedChangeStamp: UInt64,
        committedBoundaryFingerprint: String? = nil,
        committedBoundaryLength: UInt64? = nil,
        continuityEvidenceVersion: Int? = nil,
        rolloutSessionId: String? = nil,
        pendingAutomationId: String? = nil,
        classification: String = IncrementalAutomationReadClassification.valid.rawValue,
        routeSetFingerprint: String = "",
        updatedAt: String
    ) {
        self.rolloutIdentity = rolloutIdentity
        self.committedByteOffset = committedByteOffset
        self.observedFileSize = observedFileSize
        self.observedModificationStamp = observedModificationStamp
        self.observedChangeStamp = observedChangeStamp
        self.committedBoundaryFingerprint = committedBoundaryFingerprint
        self.committedBoundaryLength = committedBoundaryLength
        self.continuityEvidenceVersion = continuityEvidenceVersion
        self.rolloutSessionId = rolloutSessionId
        self.pendingAutomationId = pendingAutomationId
        self.classification = classification
        self.routeSetFingerprint = routeSetFingerprint
        self.updatedAt = updatedAt
    }
}

/// Durable rollout metadata only. It contains no path, prompt, message,
/// sender, or rollout content.
package struct AutomationScanCursor: Codable, Equatable, Sendable {
    package var rolloutIdentity: String
    package var committedByteOffset: UInt64
    package var lastCompleteTurnId: String?
    package var discoveredAt: String
    package var updatedAt: String
    package var observedFileSize: UInt64?
    package var observedModificationStamp: UInt64?
    package var observedChangeStamp: UInt64?
    package var committedBoundaryFingerprint: String?
    package var committedBoundaryLength: UInt64?
    package var continuityEvidenceVersion: Int?
    package var pendingFragmentSize: UInt64?
    package var rolloutSessionId: String?
    package var pendingAutomationId: String?
    package var matchWindowStartedAt: String?
    package var lastMatchAt: String?
    package var matchedNonemptyCompletion: Bool?
    package var lastMismatchAt: String?
    package var invalidationReason: String?
    package var invalidatedAt: String?

    package init(
        rolloutIdentity: String,
        committedByteOffset: UInt64,
        lastCompleteTurnId: String?,
        discoveredAt: String,
        updatedAt: String,
        observedFileSize: UInt64? = nil,
        observedModificationStamp: UInt64? = nil,
        observedChangeStamp: UInt64? = nil,
        committedBoundaryFingerprint: String? = nil,
        committedBoundaryLength: UInt64? = nil,
        continuityEvidenceVersion: Int? = nil,
        pendingFragmentSize: UInt64? = nil,
        rolloutSessionId: String? = nil,
        pendingAutomationId: String? = nil,
        matchWindowStartedAt: String? = nil,
        lastMatchAt: String? = nil,
        matchedNonemptyCompletion: Bool? = nil,
        lastMismatchAt: String? = nil,
        invalidationReason: String? = nil,
        invalidatedAt: String? = nil
    ) {
        self.rolloutIdentity = rolloutIdentity
        self.committedByteOffset = committedByteOffset
        self.lastCompleteTurnId = lastCompleteTurnId
        self.discoveredAt = discoveredAt
        self.updatedAt = updatedAt
        self.observedFileSize = observedFileSize
        self.observedModificationStamp = observedModificationStamp
        self.observedChangeStamp = observedChangeStamp
        self.committedBoundaryFingerprint = committedBoundaryFingerprint
        self.committedBoundaryLength = committedBoundaryLength
        self.continuityEvidenceVersion = continuityEvidenceVersion
        self.pendingFragmentSize = pendingFragmentSize
        self.rolloutSessionId = rolloutSessionId
        self.pendingAutomationId = pendingAutomationId
        self.matchWindowStartedAt = matchWindowStartedAt
        self.lastMatchAt = lastMatchAt
        self.matchedNonemptyCompletion = matchedNonemptyCompletion
        self.lastMismatchAt = lastMismatchAt
        self.invalidationReason = invalidationReason
        self.invalidatedAt = invalidatedAt
    }
}

package enum ThreadNamePolicy: Equatable, Sendable {
    case newThreadOnly
    case enforce
}

package struct PromptRequest: Equatable, Sendable {
    package var promptText: String
    package var attachments: [AttachmentRef]
    package var threadName: String?
    package var threadNamePolicy: ThreadNamePolicy

    package init(promptText: String, attachments: [AttachmentRef], threadName: String? = nil, threadNamePolicy: ThreadNamePolicy = .newThreadOnly) {
        self.promptText = promptText
        self.attachments = attachments
        self.threadName = threadName
        self.threadNamePolicy = threadNamePolicy
    }
}

package struct CodexResponse: Equatable, Sendable {
    package var text: String
    package var sessionId: String?
    package var stdout: String
    package var stderr: String
    package var args: [String]
    package var outputPath: String

    package init(text: String, sessionId: String?, stdout: String, stderr: String, args: [String], outputPath: String) {
        self.text = text
        self.sessionId = sessionId
        self.stdout = stdout
        self.stderr = stderr
        self.args = args
        self.outputPath = outputPath
    }
}
