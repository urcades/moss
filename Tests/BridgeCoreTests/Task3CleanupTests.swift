@testable import BridgeCore
import Foundation
import Testing

@Suite("Task 3 cleanup compatibility", .serialized)
struct Task3CleanupTests {
    @Test
    func legacyStylePromptDecodesButDoesNotReencode() throws {
        let json = #"{"command":"/bin/echo","cwd":"/tmp","model":"gpt-5.4","reasoningEffort":"xhigh","stylePrompt":"legacy prose","sandboxPolicy":"workspace-write"}"#
        let config = try JSONDecoder().decode(CodexConfig.self, from: Data(json.utf8))
        #expect(config.command == "/bin/echo")
        #expect(config.cwd == "/tmp")
        #expect(config.model == "gpt-5.4")
        #expect(config.reasoningEffort == "xhigh")
        #expect(config.sandboxPolicy == "workspace-write")

        let encoded = try JSONEncoder().encode(config)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["stylePrompt"] == nil)
    }

    @Test
    func appServerConnectionReuseDefaultsOffAndDecodesExplicitly() throws {
        let legacy = try JSONDecoder().decode(
            CodexConfig.self,
            from: Data(#"{"command":"/bin/echo","cwd":"/tmp"}"#.utf8)
        )
        #expect(legacy.effectiveReuseAppServerConnections == false)

        let optedIn = try JSONDecoder().decode(
            CodexConfig.self,
            from: Data(#"{"command":"/bin/echo","cwd":"/tmp","reuseAppServerConnections":true}"#.utf8)
        )
        #expect(optedIn.effectiveReuseAppServerConnections == true)
        var bridge = defaultBridgeConfig(paths: makeTestRuntimePaths())
        bridge.codex = optedIn
        #expect(throws: StoreError.self) {
            try validateConfig(bridge)
        }
    }

    @Test
    func attachmentPathNormalizationPreservesEachCallSiteContract() {
        let home = "/Users/fixture"
        let database = AttachmentPathSemantics.messagesDatabase(homeDirectory: home)
        let outgoing = AttachmentPathSemantics.outgoingUserInput
        let cwd = FileManager.default.currentDirectoryPath

        #expect(normalizedAttachmentPath(nil, semantics: database) == nil)
        #expect(normalizedAttachmentPath("", semantics: database) == nil)
        #expect(normalizedAttachmentPath(" \t\n", semantics: database) == nil)
        #expect(normalizedAttachmentPath(nil, semantics: outgoing) == nil)
        #expect(normalizedAttachmentPath("", semantics: outgoing) == nil)
        #expect(normalizedAttachmentPath(" \t\n", semantics: outgoing) == nil)
        #expect(normalizedAttachmentPath("/private/tmp/../tmp/image.png", semantics: database) == "/private/tmp/image.png")
        #expect(normalizedAttachmentPath("relative/../image.png", semantics: database) == "/image.png")
        #expect(normalizedAttachmentPath("relative/../image.png", semantics: outgoing) == "\(cwd)/image.png")
        #expect(normalizedAttachmentPath("~", semantics: database) == home)
        #expect(normalizedAttachmentPath("~/Pictures/../image.png", semantics: database) == "/Users/fixture/Pictures/../image.png")
        #expect(normalizedAttachmentPath("~", semantics: outgoing) == NSHomeDirectory())
        #expect(normalizedAttachmentPath("~/Pictures/../image.png", semantics: outgoing) == NSHomeDirectory() + "/image.png")
        #expect(normalizedAttachmentPath("~root/Pictures/../image.png", semantics: database) == "/var/root/image.png")
        #expect(normalizedAttachmentPath("~root/Pictures/../image.png", semantics: outgoing) == "/var/root/image.png")
        #expect(normalizedAttachmentPath("file:///private/tmp/My%20Image.png", semantics: database) == "/private/tmp/My Image.png")
        #expect(normalizedAttachmentPath("file://localhost/private/tmp/My%20Image.png", semantics: outgoing) == "/private/tmp/My Image.png")
        #expect(normalizedAttachmentPath("/private/tmp/100%ready.png", semantics: database) == "/private/tmp/100%ready.png")
        #expect(normalizedAttachmentPath("/private/tmp/100%25ready.png", semantics: outgoing) == "/private/tmp/100%25ready.png")
        #expect(normalizedAttachmentPath("https://example.com/image.png", semantics: database) == nil)
        #expect(normalizedAttachmentPath("file:///private/tmp/bad%ZZ.png", semantics: outgoing) == nil)
        #expect(normalizedAttachmentPath("file://example.com/private/tmp/image.png", semantics: outgoing) == nil)
    }

    @Test
    func recentImageSelectorFallsBackWhileConvertibleSelectorKeepsNewest() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("task-3-recent-media-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let olderPNG = root.appendingPathComponent("older.png")
        let newerHEIC = root.appendingPathComponent("newer.heic")
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: olderPNG)
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: newerHEIC)
        let refs = [
            RecentMediaRef(direction: "inbound", rowId: 1, handleId: "+15551230000", service: "iMessage", path: olderPNG.path, kind: "image", createdAt: "2026-08-05T10:00:00.000Z", exists: true),
            RecentMediaRef(direction: "inbound", rowId: 2, handleId: "+15551230000", service: "iMessage", path: newerHEIC.path, kind: "image", createdAt: "2026-08-05T10:01:00.000Z", exists: true),
        ]

        #expect(latestEligibleRecentImage(for: "+15551230000", service: "iMessage", in: refs)?.path == olderPNG.path)
        #expect(latestEligibleRecentImage(for: "+15551230000", service: "iMessage", in: refs, requiresAppServerCompatibility: false)?.path == newerHEIC.path)
        #expect(latestEligibleRecentImage(for: "+15551230000", service: "SMS", in: refs) == nil)
        #expect(latestEligibleRecentImage(for: "+15551230000", service: "iMessage", direction: "outbound", in: refs) == nil)
    }

    @Test
    func representativeLegacyBridgeStateRetainsMigrationCarriersOnRoundTrip() throws {
        let json = #"""
        {
          "lastProcessedGuid": "legacy-guid",
          "lastProcessedRowId": 41,
          "pendingBatch": {"handleId":"+15551230000","service":"iMessage","startedAt":"2026-01-01T00:00:00.000Z","deadlineAt":"2026-01-01T00:00:11.000Z","items":[],"threadKey":"legacy-pending"},
          "activeJob": {"type":"prompt","receivedAt":"2026-01-01T00:00:00.000Z","promptPreview":"legacy work","status":"running","threadKey":"legacy-thread"},
          "codexSession": {"sessionId":"legacy-session","startedAt":"2026-01-01T00:00:00.000Z","lastPromptAt":"2026-01-01T00:01:00.000Z","lastCompletedAt":"2026-01-01T00:02:00.000Z","expiresAt":"2026-01-01T12:00:00.000Z","lastErrorAt":"2026-01-01T00:03:00.000Z"},
          "automationRoutes": [{"automationId":"daily","name":"Daily","recipient":"+15551230000","service":"iMessage","createdAt":"2026-01-01T00:00:00.000Z","threadKey":"daily"}],
          "lastOutboundSend": {"attemptId":"attempt-1","kind":"text","recipient":"+15551230000","service":"iMessage","status":"sent","startedAt":"2026-01-01T00:00:00.000Z","retryable":false},
          "recentMediaRefs": [{"direction":"inbound","rowId":42,"handleId":"+15551230000","service":"iMessage","path":"/tmp/legacy.png","kind":"image","createdAt":"2026-01-01T00:00:00.000Z","exists":false}],
          "liveSmokeResults": [{"name":"app-server","marker":"legacy-marker","status":"passed","detail":"legacy detail","updatedAt":"2026-01-01T00:00:00.000Z"}],
          "automationCreationStatus": {"automationId":"daily","phase":"complete","updatedAt":"2026-01-01T00:00:00.000Z"},
          "pendingInteractiveCallback": {"callbackId":"callback-1","method":"item/permissions/requestApproval","recipient":"+15551230000","service":"iMessage","prompt":"Allow?","createdAt":"2026-01-01T00:00:00.000Z","status":"pending","questionGuid":"question-guid"},
          "lastRecoverablePromptBatch": {"handleId":"+15551230000","service":"iMessage","startedAt":"2026-01-01T00:00:00.000Z","deadlineAt":"2026-01-01T00:00:11.000Z","items":[],"threadKey":"recoverable"},
          "streamPublishLedger": {"legacy-guid":{"rowId":43,"guid":"legacy-guid","receivedAt":"2026-01-01T00:00:00.000Z","rawTextHash":"abc123","attachmentIds":[],"status":"claimed"}},
          "threads": [{"key":"legacy-thread","displayName":"Legacy Thread","recipient":"+15551230000","service":"iMessage","cwd":"/tmp","codexThreadId":"codex-thread","timeSliceId":"2026-01-01-day","status":"idle","createdAt":"2026-01-01T00:00:00.000Z","lastActivityAt":"2026-01-01T00:02:00.000Z","pinned":false}],
          "sentMessageIndex": [{"guid":"sent-guid","threadKey":"legacy-thread","sentAt":"2026-01-01T00:02:00.000Z","kind":"reply"}],
          "pendingBatches": [{"handleId":"+15551230000","service":"iMessage","startedAt":"2026-01-01T00:00:00.000Z","deadlineAt":"2026-01-01T00:00:11.000Z","items":[],"threadKey":"legacy-thread"}],
          "lastRecoverablePromptBatches": [{"handleId":"+15551230000","service":"iMessage","startedAt":"2025-12-31T23:59:00.000Z","deadlineAt":"2025-12-31T23:59:11.000Z","items":[],"threadKey":"retired-slot"}],
          "codexSurfaceCheck": {"lastCheckedAt":"2026-01-01T00:00:00.000Z","lastVerifiedAt":"2026-01-01T00:00:00.000Z","codexVersion":"1.2.3","missingMethods":[],"toleratedMissingMethods":[],"generatorUnavailable":false,"lastOutcomeKind":"verified"},
          "someFutureField": "ignored"
        }
        """#
        let state = try JSONDecoder().decode(BridgeState.self, from: Data(json.utf8))
        #expect(state.lastProcessedGuid == "legacy-guid")
        #expect(state.lastProcessedRowId == 41)
        #expect(state.pendingBatch?.handleId == "+15551230000")
        #expect(state.activeJob?.status == "running")
        #expect(state.codexSession.sessionId == "legacy-session")
        #expect(state.codexSession.expiresAt == "2026-01-01T12:00:00.000Z")
        #expect(state.automationRoutes?.first?.automationId == "daily")
        #expect(state.lastOutboundSend?.attemptId == "attempt-1")
        #expect(state.recentMediaRefs?.first?.rowId == 42)
        #expect(state.liveSmokeResults?.first?.marker == "legacy-marker")
        #expect(state.automationCreationStatus?.phase == "complete")
        #expect(state.pendingInteractiveCallback?.questionGuid == "question-guid")
        #expect(state.lastRecoverablePromptBatch?.threadKey == "recoverable")
        #expect(state.streamPublishLedger?["legacy-guid"]?.rowId == 43)
        #expect(state.threads?.first?.timeSliceId == "2026-01-01-day")
        #expect(state.sentMessageIndex?.first?.guid == "sent-guid")
        #expect(state.pendingBatches?.first?.threadKey == "legacy-thread")
        #expect(state.lastRecoverablePromptBatches?.first?.threadKey == "retired-slot")
        #expect(state.codexSurfaceCheck?.lastOutcomeKind == "verified")

        let encoded = try JSONEncoder().encode(state)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let expectedKeys: Set<String> = [
            "lastProcessedGuid", "lastProcessedRowId", "pendingBatch", "activeJob", "codexSession",
            "automationRoutes", "lastOutboundSend", "recentMediaRefs", "liveSmokeResults",
            "automationCreationStatus", "pendingInteractiveCallback", "lastRecoverablePromptBatch",
            "streamPublishLedger", "threads", "sentMessageIndex", "pendingBatches",
            "lastRecoverablePromptBatches", "codexSurfaceCheck",
        ]
        #expect(Set(object.keys) == expectedKeys)
    }

    @Test
    func formerSelfTestCoreBehaviorsRemainInDiscoveredCoverage() async throws {
        #expect(senderAliases("+1 (520) 609-9095") == ["15206099095", "5206099095"])
        #expect(normalizedTrustedSenderIdentity("User@Example.COM") == "user@example.com")
        #expect(appleTimestampToISO("0") == nil)
        #expect(classifyAttachment(mimeType: "image/png", uti: nil, absolutePath: nil) == "image")
        #expect(classifyAttachment(mimeType: nil, uti: "com.adobe.pdf", absolutePath: nil) == "pdf")
        #expect(classifyAttachment(mimeType: "text/plain", uti: nil, absolutePath: "/tmp/a.txt") == "unsupported")
        #expect(markerEvents(in: "BRIDGE_PROGRESS: Still working.") == [.progress("Still working.")])
        #expect(markerEvents(in: "prefix BRIDGE_PROGRESS: ignored").isEmpty)
        #expect(chunkMessageText("hello world again", chunkSize: 8) == ["hello", "world", "again"])
    }
}
