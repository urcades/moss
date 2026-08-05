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
    func attachmentPathNormalizationPreservesCanonicalPaths() {
        let home = "/Users/fixture"
        #expect(normalizedAttachmentPath(nil, homeDirectory: home) == nil)
        #expect(normalizedAttachmentPath("", homeDirectory: home) == nil)
        #expect(normalizedAttachmentPath("~", homeDirectory: home) == "/Users/fixture")
        #expect(normalizedAttachmentPath("~/Pictures/../image.png", homeDirectory: home) == "/Users/fixture/image.png")
        #expect(normalizedAttachmentPath("/private/tmp/../tmp/image.png", homeDirectory: home) == "/private/tmp/image.png")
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
        let json = #"{"lastProcessedGuid":"legacy-guid","lastProcessedRowId":41,"pendingBatch":{"handleId":"+15551230000","service":"iMessage","startedAt":"2026-01-01T00:00:00.000Z","deadlineAt":"2026-01-01T00:00:11.000Z","items":[]},"activeJob":{"type":"prompt","receivedAt":"2026-01-01T00:00:00.000Z","promptPreview":"legacy work","status":"running"},"codexSession":{"sessionId":"legacy-session","expiresAt":"2026-01-01T12:00:00.000Z"},"lastRecoverablePromptBatches":[],"someFutureField":"ignored"}"#
        let state = try JSONDecoder().decode(BridgeState.self, from: Data(json.utf8))
        #expect(state.lastProcessedGuid == "legacy-guid")
        #expect(state.lastProcessedRowId == 41)
        #expect(state.pendingBatch?.handleId == "+15551230000")
        #expect(state.activeJob?.status == "running")
        #expect(state.codexSession.sessionId == "legacy-session")
        #expect(state.codexSession.expiresAt == "2026-01-01T12:00:00.000Z")
        #expect(state.lastRecoverablePromptBatches == [])

        let encoded = try JSONEncoder().encode(state)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object.keys.contains("pendingBatch"))
        #expect(object.keys.contains("activeJob"))
        #expect(object.keys.contains("codexSession"))
        #expect(object.keys.contains("lastRecoverablePromptBatches"))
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
