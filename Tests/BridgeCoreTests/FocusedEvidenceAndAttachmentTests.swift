@testable import BridgeCore
import Foundation
import Testing

extension BridgeCoreFocusedTests {
@Suite("Evidence and attachment delivery")
struct FocusedEvidenceAndAttachmentTests {
    @Test
    static func focusedChecks() async throws {
        try testComputerUseProbeDetailIncludesWindowDiagnostics()
        try testBridgeSmokePNGFixtureHasValidChunkCRCs()
        try testCapabilityFormattingAndCacheSnapshot()
        try await testCapabilityBestEffortPrefersCache()
        try await testOutboundSmokeTextEvidenceFindsMarkerInMessagesDb()
        try await testRecentFailedOutboundEvidenceFindsFailedTextAndAttachmentRows()
        try testCodexAppServerProcessSnapshotParsesTransportsAndOrphans()
        try await testOutboundSmokeAttachmentEvidenceFindsMarkerInTransferName()
        try await testOutboundSmokeAttachmentEvidenceFallsBackToLatestAttachment()
        try await testTrustedGateEvidenceFindsInboundCommandAndOutboundReply()
        try await testTrustedGateEvidenceTracksCallbackFollowUp()
        try await testClipboardAttachmentSendRetriesWhenNoDbRowAppears()
        try await testNativeImageSendUsesDirectMessagesTransportFirst()
        try await testAttachmentSendWaitsForDelayedMessagesDbRow()
        try await testSmsAttachmentSendUsesSmsServiceAndReportsFailedRow()
    }

    private static func testComputerUseProbeDetailIncludesWindowDiagnostics() throws {
        let plain = computerUseProbeDetailWithWindowDiagnostics("SUCCESS Start Page", windowSummary: "Safari=1")
        try expect(plain == "SUCCESS Start Page", "successful probe text is not decorated")

        let blocked = computerUseProbeDetailWithWindowDiagnostics(
            "Computer Use server error -10005: cgWindowNotFound",
            windowSummary: "AX=true; frontmost=Safari; Safari=0; Messages=0; Finder=0"
        )
        try expect(blocked.contains("Computer Use server error -10005: cgWindowNotFound"), "blocker text is preserved")
        try expect(blocked.contains("Local accessibility windows: AX=true; frontmost=Safari; Safari=0; Messages=0; Finder=0"), "window preflight is appended")
        try expect(blocked.contains("No visible accessibility windows were reported"), "zero-window preflight is explained")
    }

    private static func testBridgeSmokePNGFixtureHasValidChunkCRCs() throws {
        let data = try bridgeSmokePNGData()
        let bytes = [UInt8](data)
        try expect(bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), "smoke image has PNG signature")
        try expect(pngUInt32(bytes, at: 16) >= 100, "smoke image is wide enough to be visually identifiable")
        try expect(pngUInt32(bytes, at: 20) >= 24, "smoke image is tall enough to be visually identifiable")
        var offset = 8
        var sawIDAT = false
        while offset < bytes.count {
            try expect(offset + 12 <= bytes.count, "PNG chunk header fits")
            let length = pngUInt32(bytes, at: offset)
            let chunkStart = offset + 8
            let chunkEnd = chunkStart + Int(length)
            try expect(chunkEnd + 4 <= bytes.count, "PNG chunk payload fits")
            let kind = Array(bytes[(offset + 4)..<(offset + 8)])
            let storedCRC = pngUInt32(bytes, at: chunkEnd)
            let computedCRC = crc32(Array(bytes[(offset + 4)..<chunkEnd]))
            try expect(storedCRC == computedCRC, "PNG chunk \(String(bytes: kind, encoding: .ascii) ?? "?") CRC is valid")
            if kind == [0x49, 0x44, 0x41, 0x54] {
                sawIDAT = true
            }
            offset = chunkEnd + 4
            if kind == [0x49, 0x45, 0x4E, 0x44] {
                break
            }
        }
        try expect(sawIDAT, "smoke PNG has image data")
    }

    private static func pngUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if crc & 1 == 1 {
                    crc = (crc >> 1) ^ 0xedb8_8320
                } else {
                    crc >>= 1
                }
            }
        }
        return crc ^ 0xffff_ffff
    }

    private static func testCapabilityFormattingAndCacheSnapshot() throws {
        let inventory = CodexToolInventory(
            skills: [
                CodexSkillInventoryItem(name: "chrome:Chrome", enabled: true),
                CodexSkillInventoryItem(name: "disabled", enabled: false)
            ],
            plugins: [CodexPluginInventoryItem(name: "openai-bundled", displayName: "OpenAI Bundled")],
            apps: [
                CodexAppInventoryItem(id: "app-1", name: "Notion", isAccessible: true, isEnabled: true),
                CodexAppInventoryItem(id: "app-2", name: "Unavailable", isAccessible: false, isEnabled: true)
            ],
            mcpServers: [CodexMcpServerInventoryItem(name: "node_repl", toolCount: 1)]
        )
        let capabilities = CodexCapabilities(version: "0.130.0", appServerAvailable: true, remoteControlAvailable: true, threadReadAvailable: true, inventory: inventory, warnings: [])
        try expect(capabilities.enhancedBridgeUXAvailable, "enhanced bridge UX availability")
        let formatted = formatCodexCapabilityLines(capabilities).joined(separator: "\n")
        try expect(formatted.contains("Enhanced bridge UX: yes"), "capability formatter says yes")
        try expect(formatted.contains("Codex skills: 1 enabled / 2 total"), "capability formatter includes skill inventory")
        try expect(formatted.contains("Codex apps/connectors: 1 accessible / 2 total"), "capability formatter includes app inventory")
        try expect(formatted.contains("Codex invocation status: Chrome: callable"), "capability formatter separates invocation status")
        let snapshot = CodexCapabilitySnapshot(capabilities: capabilities, cachedAt: "2026-05-09T00:00:00.000Z", refreshed: false, cacheAgeSeconds: 12)
        try expect(formatCodexCapabilityCacheLine(snapshot) == "Codex capability cache: cached at 2026-05-09T00:00:00.000Z, age 12s", "capability cache formatter")
        let staleSnapshot = CodexCapabilitySnapshot(capabilities: capabilities, cachedAt: "2026-05-09T00:00:00.000Z", refreshed: false, cacheAgeSeconds: staleCodexCapabilityCacheAgeSeconds)
        try expect(formatCodexCapabilityCacheLine(staleSnapshot).contains("stale >24h"), "capability cache formatter marks stale caches")
        try expect(formatCodexCapabilityCacheDetail(staleSnapshot).contains("stale >24h"), "capability cache detail marks stale caches")
    }

    private static func testCapabilityBestEffortPrefersCache() async throws {
        let paths = testPaths()
        try writeCapabilityCache(paths: paths)

        let snapshot = await cachedCodexCapabilitiesBestEffort(
            command: "/definitely/missing/codex",
            paths: paths,
            ttlMs: Int.max,
            refreshTimeoutMs: 1
        )

        try expect(snapshot?.capabilities.version == "0.130.0", "best-effort capability lookup returns cached version")
        try expect(snapshot?.refreshed == false, "best-effort capability lookup does not refresh when cache exists")
    }

    private static func testOutboundSmokeTextEvidenceFindsMarkerInMessagesDb() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.messagesDbPath = db.path
        try runSQLite(db, """
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered)
        VALUES (10, 'smoke-guid', 'hello CODEXMSGCTL_SMOKE_TEXT_TEST', 1, 0, 123);
        """)

        let evidence = try await outboundSmokeTextEvidence(marker: "CODEXMSGCTL_SMOKE_TEXT_TEST", afterRowId: 1, config: config)

        try expect(evidence?.rowId == 10, "smoke text evidence row id")
        try expect(evidence?.guid == "smoke-guid", "smoke text evidence guid")
        try expect(evidence?.dbError == 0, "smoke text evidence error")
        try expect(evidence?.dateDelivered == 123, "smoke text evidence delivered")
    }

    private static func testRecentFailedOutboundEvidenceFindsFailedTextAndAttachmentRows() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.messagesDbPath = db.path
        try runSQLite(db, """
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered)
        VALUES (20, 'failed-text', 'failed outbound', 1, 42, 0);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered)
        VALUES (21, 'failed-attachment', '', 1, 0, 0);
        INSERT INTO attachment (ROWID, transfer_name, transfer_state)
        VALUES (5, 'probe.txt', 6);
        INSERT INTO message_attachment_join (message_id, attachment_id)
        VALUES (21, 5);
        """)

        let failures = try await recentFailedOutboundEvidence(config: config, limit: 5)

        try expect(failures.map(\.rowId) == [21, 20], "recent failures are newest first")
        try expect(failures.first?.attachmentName == "probe.txt", "failed attachment name")
        try expect(failures.first?.transferState == 6, "failed attachment transfer state")
        try expect(failures.last?.dbError == 42, "failed text error")
        try expect(formatRecentFailedOutboundEvidence(failures).contains("row 21"), "recent failure formatter includes row")
    }

    private static func testCodexAppServerProcessSnapshotParsesTransportsAndOrphans() throws {
        let snapshots = codexAppServerProcessSnapshots(from: """
          111     1   111 01-00:00:00 /opt/homebrew/bin/codex app-server --listen unix://
          222   200   200    00:01:00 /Applications/Codex.app/Contents/Resources/codex app-server --listen stdio://
          333     1   300    00:02:00 /Applications/Codex.app/Contents/Resources/codex app-server --listen stdio://
          444   400   400    00:00:10 /usr/bin/rg codex.*app-server
          555   500   500    00:00:03 /Applications/Codex.app/Contents/Resources/codex app-server --analytics-default-enabled
        """)

        try expect(snapshots.map(\.pid) == [111, 222, 333, 555], "app-server snapshot ignores non-codex helper commands")
        try expect(snapshots.map(\.transport) == ["unix", "stdio", "stdio", "desktop"], "app-server snapshot classifies transports")
        try expect(snapshots.filter(\.isOrphanedStdioTransport).map(\.pid) == [333], "app-server snapshot identifies orphaned stdio transport")
    }

    private static func testOutboundSmokeAttachmentEvidenceFindsMarkerInTransferName() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.messagesDbPath = db.path
        try runSQLite(db, """
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered)
        VALUES (30, 'smoke-attachment-guid', '', 1, 0, 456);
        INSERT INTO attachment (ROWID, transfer_name, transfer_state)
        VALUES (7, 'codexmsgctl-smoke-CODEXMSGCTL_SMOKE_ATTACHMENT_TEST.png', 5);
        INSERT INTO message_attachment_join (message_id, attachment_id)
        VALUES (30, 7);
        """)

        let evidence = try await outboundSmokeAttachmentEvidence(marker: "CODEXMSGCTL_SMOKE_ATTACHMENT_TEST", afterRowId: 1, config: config)

        try expect(evidence?.rowId == 30, "smoke attachment evidence row id")
        try expect(evidence?.guid == "smoke-attachment-guid", "smoke attachment evidence guid")
        try expect(evidence?.attachmentName == "codexmsgctl-smoke-CODEXMSGCTL_SMOKE_ATTACHMENT_TEST.png", "smoke attachment evidence transfer name")
        try expect(evidence?.transferState == 5, "smoke attachment evidence transfer state")
    }

    private static func testOutboundSmokeAttachmentEvidenceFallsBackToLatestAttachment() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.messagesDbPath = db.path
        try runSQLite(db, """
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered)
        VALUES (40, 'older-attachment-guid', '', 1, 0, 100);
        INSERT INTO attachment (ROWID, transfer_name, transfer_state)
        VALUES (8, 'older.png', 5);
        INSERT INTO message_attachment_join (message_id, attachment_id)
        VALUES (40, 8);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered)
        VALUES (41, 'clipboard-attachment-guid', '', 1, 0, 0);
        INSERT INTO attachment (ROWID, transfer_name, transfer_state)
        VALUES (9, 'IMG_0001.jpeg', 5);
        INSERT INTO message_attachment_join (message_id, attachment_id)
        VALUES (41, 9);
        """)

        let evidence = try await outboundSmokeAttachmentEvidence(marker: "CODEXMSGCTL_SMOKE_ATTACHMENT_MISSING_FROM_NAME", afterRowId: 40, config: config)

        try expect(evidence?.rowId == 41, "smoke attachment fallback row id")
        try expect(evidence?.attachmentName == "IMG_0001.jpeg", "smoke attachment fallback accepts Messages-renamed image")
        try expect(evidence?.detail == "matched latest outbound attachment after baseline", "smoke attachment fallback detail")
    }

    private static func testTrustedGateEvidenceFindsInboundCommandAndOutboundReply() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.messagesDbPath = db.path
        config.allowedSender = "+1-520-609-9095"
        try runSQLite(db, """
        INSERT INTO handle (ROWID, id, service)
        VALUES (1, '+1 (520) 609-9095', 'iMessage');
        INSERT INTO handle (ROWID, id, service)
        VALUES (2, '+1 (999) 000-0000', 'iMessage');
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (70, 'inbound-status', '/codex status', 0, 0, 0, 1000000000, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (71, 'outbound-status', 'Codex bridge status: ready', 1, 0, 0, 1000000001, 'iMessage', NULL);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (72, 'inbound-smoke', '/codex smoke chrome', 0, 0, 0, 1000000002, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (73, 'outbound-smoke', 'Smoke chrome failed: exact blocker', 1, 25, 0, 1000000003, 'iMessage', NULL);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (80, 'inbound-gates', '/codex gates', 0, 0, 0, 1000000004, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (81, 'wrong-chat-outbound', 'Wrong chat reply', 1, 0, 0, 1000000005, 'iMessage', 2);
        INSERT INTO message (ROWID, guid, text, attributedBody, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (82, 'trusted-attributed-outbound', NULL, CAST('Trusted attributed reply' AS BLOB), 1, 0, 0, 1000000006, 'iMessage', 1);
        """)

        let evidence = try await trustedGateEvidence(
            config: config,
            recipient: "+1-520-609-9095",
            service: "iMessage",
            commands: ["/codex status", "/codex smoke chrome", "/codex smoke attachment", "/codex gates"]
        )

        try expect(evidence.map(\.command) == ["/codex status", "/codex smoke chrome", "/codex smoke attachment", "/codex gates"], "trusted gate evidence preserves command order")
        try expect(evidence[0].status == "observed", "trusted gate evidence observes status command")
        try expect(evidence[0].inboundRowId == 70, "trusted gate evidence records inbound row")
        try expect(evidence[0].outboundRowId == 71, "trusted gate evidence records outbound row")
        try expect(evidence[1].status == "outbound-error-25", "trusted gate evidence surfaces outbound error")
        try expect(evidence[2].status == "missing-inbound", "trusted gate evidence marks missing command")
        try expect(evidence[3].status == "observed", "trusted gate evidence observes gates command")
        try expect(evidence[3].outboundRowId == 82, "trusted gate evidence skips outgoing rows for other chats")
        try expect(evidence[3].outboundSnippet == "Trusted attributed reply", "trusted gate evidence reads attributed body snippets")
        try expect(trustedGateSummaryText(evidence) == "2/4 observed; 1 missing inbound; 1 incomplete; next /codex smoke chrome (outbound-error-25)", "trusted gate summary counts observed, missing, and incomplete commands")
        let formatted = formatTrustedGateEvidence(evidence)
        try expect(formatted.contains("/codex smoke chrome: outbound-error-25"), "trusted gate formatter includes failed command")
        try expect(formatted.contains("reply \"Smoke chrome failed: exact blocker\""), "trusted gate formatter includes reply snippet")
        try expect(formatted.contains("Missing trusted inbound commands: 1"), "trusted gate formatter summarizes missing inbound commands")
        try expect(formatted.contains("Next trusted command to send from Apple Messages: /codex smoke attachment"), "trusted gate formatter names the next missing command")
    }

    private static func testTrustedGateEvidenceTracksCallbackFollowUp() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.messagesDbPath = db.path
        config.allowedSender = "+1-520-609-9095"
        try runSQLite(db, """
        INSERT INTO handle (ROWID, id, service)
        VALUES (1, '+1 (520) 609-9095', 'iMessage');
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (90, 'inbound-callback', '/codex smoke callback', 0, 0, 0, 1000000000, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (91, 'outbound-callback-prompt', 'Smoke callback pending: CODEX_BRIDGE_SMOKE_CALLBACK_1', 1, 0, 0, 1000000001, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (100, 'inbound-app-callback', '/codex smoke app-server-callback', 0, 0, 0, 1000000010, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (101, 'outbound-app-started', 'Smoke app-server-callback started: CODEX_BRIDGE_SMOKE_APP-SERVER-CALLBACK_1', 1, 0, 0, 1000000011, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (102, 'outbound-app-prompt', 'Codex needs your input to continue: choose a color', 1, 0, 0, 1000000012, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (103, 'inbound-app-answer', 'violet', 0, 0, 0, 1000000013, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (104, 'outbound-app-ack', 'Got it. I captured that reply for the pending Codex prompt.', 1, 0, 0, 1000000014, 'iMessage', 1);
        """)

        var evidence = try await trustedGateEvidence(
            config: config,
            recipient: "+1-520-609-9095",
            service: "iMessage",
            commands: ["/codex smoke callback", "/codex smoke app-server-callback"]
        )

        try expect(evidence[0].status == "awaiting-followup", "bridge callback smoke prompt alone is not observed")
        try expect(evidence[1].status == "awaiting-completion", "app-server callback smoke reply ack alone is not final completion")
        var formatted = formatTrustedGateEvidence(evidence)
        try expect(formatted.contains("Reply in Apple Messages to complete /codex smoke callback"), "formatter names callback follow-up action")
        try expect(formatted.contains("Waiting for completion reply for /codex smoke app-server-callback"), "formatter names app-server completion action")

        try runSQLite(db, """
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (92, 'inbound-callback-answer', 'callback answer', 0, 0, 0, 1000000002, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (93, 'outbound-callback-complete', 'Smoke callback passed: CODEX_BRIDGE_SMOKE_CALLBACK_1', 1, 0, 0, 1000000003, 'iMessage', 1);
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (105, 'outbound-app-final', 'CODEX_BRIDGE_SMOKE_APP-SERVER-CALLBACK_1 SUCCESS callback reply: violet', 1, 0, 0, 1000000015, 'iMessage', 1);
        """)

        evidence = try await trustedGateEvidence(
            config: config,
            recipient: "+1-520-609-9095",
            service: "iMessage",
            commands: ["/codex smoke callback", "/codex smoke app-server-callback"]
        )

        try expect(evidence[0].status == "observed", "bridge callback smoke requires follow-up answer and completion reply")
        try expect(evidence[1].status == "observed", "app-server callback smoke requires final completion reply")
        formatted = formatTrustedGateEvidence(evidence)
        try expect(formatted.contains("follow-up inbound row 92"), "formatter includes callback follow-up inbound row")
        try expect(formatted.contains("completion outbound row 105"), "formatter includes app-server callback completion row")
    }

    private static func testClipboardAttachmentSendRetriesWhenNoDbRowAppears() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        let countFile = paths.tmpDir.appendingPathComponent("fake-osascript-count")
        let image = paths.tmpDir.appendingPathComponent("probe.jpg")
        try Data([0xff, 0xd8, 0xff, 0xd9]).write(to: image)
        let script = paths.tmpDir.appendingPathComponent("fake-osascript.sh")
        try Data("""
        #!/bin/sh
        count_file=\(shellQuoted(countFile.path))
        db=\(shellQuoted(db.path))
        count=0
        if [ -f "$count_file" ]; then
          count=$(cat "$count_file")
        fi
        count=$((count + 1))
        printf "%s" "$count" > "$count_file"
        if [ "$count" -ge 2 ]; then
          /usr/bin/sqlite3 "$db" "INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered) VALUES (50, 'retry-attachment-guid', '', 1, 0, 0); INSERT INTO attachment (ROWID, transfer_name, transfer_state) VALUES (12, 'IMG_retry.jpeg', 5); INSERT INTO message_attachment_join (message_id, attachment_id) VALUES (50, 12);"
        fi
        exit 0
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let sink = AppleMessagesReplySink(
            osascriptCommand: script.path,
            messagesDbPath: db.path,
            attachmentVerificationTimeoutMs: 50,
            clipboardAttachmentAttempts: 2
        )

        let evidence = try await sink.sendAttachment(recipient: "+1-520-609-9095", service: "iMessage", filePath: image.path)

        try expect(evidence.dbRowId == 50, "clipboard attachment retry finds second-attempt row")
        try expect(evidence.detail?.contains("Succeeded via clipboard compatibility fallback") == true, "clipboard attachment fallback records its compatibility path")
        let attempts = try String(contentsOf: countFile, encoding: .utf8)
        try expect(attempts == "2", "native image send falls back to the clipboard after no-row failure")
    }

    private static func testNativeImageSendUsesDirectMessagesTransportFirst() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        let countFile = paths.tmpDir.appendingPathComponent("direct-image-send-count")
        let image = paths.tmpDir.appendingPathComponent("direct-probe.jpg")
        try Data([0xff, 0xd8, 0xff, 0xd9]).write(to: image)
        let script = paths.tmpDir.appendingPathComponent("fake-direct-image-osascript.sh")
        try Data("""
        #!/bin/sh
        count_file=\(shellQuoted(countFile.path))
        db=\(shellQuoted(db.path))
        count=0
        if [ -f "$count_file" ]; then count=$(cat "$count_file"); fi
        count=$((count + 1))
        printf "%s" "$count" > "$count_file"
        /usr/bin/sqlite3 "$db" "INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered) VALUES (51, 'direct-image-guid', '', 1, 0, 1); INSERT INTO attachment (ROWID, transfer_name, transfer_state) VALUES (15, 'direct-probe.jpg', 5); INSERT INTO message_attachment_join (message_id, attachment_id) VALUES (51, 15);"
        exit 0
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let sink = AppleMessagesReplySink(
            osascriptCommand: script.path,
            messagesDbPath: db.path,
            attachmentVerificationTimeoutMs: 100,
            clipboardAttachmentAttempts: 2
        )

        let evidence = try await sink.sendAttachment(recipient: "+1-520-609-9095", service: "iMessage", filePath: image.path)
        let attempts = try String(contentsOf: countFile, encoding: .utf8)

        try expect(evidence.dbRowId == 51, "direct image send returns its Messages row")
        try expect(evidence.transferState == 5, "direct image send reports successful transfer state")
        try expect(attempts == "1", "direct image send does not invoke the clipboard fallback after success")
    }

    private static func testAttachmentSendWaitsForDelayedMessagesDbRow() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        let file = paths.tmpDir.appendingPathComponent("delayed-probe.txt")
        try Data("probe".utf8).write(to: file)
        let script = paths.tmpDir.appendingPathComponent("fake-delayed-osascript.sh")
        try Data("""
        #!/bin/sh
        db=\(shellQuoted(db.path))
        (
          sleep 0.2
          /usr/bin/sqlite3 "$db" "INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered) VALUES (60, 'delayed-attachment-guid', '', 1, 0, 0); INSERT INTO attachment (ROWID, transfer_name, transfer_state) VALUES (13, 'delayed-probe.txt', 5); INSERT INTO message_attachment_join (message_id, attachment_id) VALUES (60, 13);"
        ) &
        exit 0
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let sink = AppleMessagesReplySink(
            osascriptCommand: script.path,
            messagesDbPath: db.path,
            attachmentVerificationTimeoutMs: 1_000
        )

        let evidence = try await sink.sendAttachment(recipient: "+1", service: "iMessage", filePath: file.path)

        try expect(evidence.dbRowId == 60, "attachment verification waits for delayed Messages row")
        try expect(evidence.transferState == 5, "delayed attachment evidence includes transfer state")
        try expect(evidence.detail == "Messages created an outgoing attachment row that is not yet delivered.", "delayed attachment evidence reports undelivered row")
    }

    private static func testSmsAttachmentSendUsesSmsServiceAndReportsFailedRow() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        let serviceFile = paths.tmpDir.appendingPathComponent("fake-osascript-service")
        let file = paths.tmpDir.appendingPathComponent("sms-probe.txt")
        try Data("probe".utf8).write(to: file)
        let script = paths.tmpDir.appendingPathComponent("fake-sms-osascript.sh")
        try Data("""
        #!/bin/sh
        db=\(shellQuoted(db.path))
        service_file=\(shellQuoted(serviceFile.path))
        service=""
        previous=""
        for arg in "$@"; do
          if [ "$previous" = "--" ]; then
            previous="recipient"
          elif [ "$previous" = "recipient" ]; then
            service="$arg"
            break
          else
            previous="$arg"
          fi
        done
        printf "%s" "$service" > "$service_file"
        /usr/bin/sqlite3 "$db" "INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered) VALUES (61, 'sms-failed-attachment-guid', '', 1, 25, 0); INSERT INTO attachment (ROWID, transfer_name, transfer_state) VALUES (14, 'sms-probe.txt', 6); INSERT INTO message_attachment_join (message_id, attachment_id) VALUES (61, 14);"
        exit 0
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let sink = AppleMessagesReplySink(
            osascriptCommand: script.path,
            messagesDbPath: db.path,
            attachmentVerificationTimeoutMs: 500
        )

        do {
            _ = try await sink.sendAttachment(recipient: "+1-520-609-9095", service: "SMS", filePath: file.path)
            throw TestFailure(description: "Expected failed SMS attachment row")
        } catch let failure as OutboundDeliveryFailure {
            let service = try String(contentsOf: serviceFile, encoding: .utf8)
            try expect(service == "SMS", "attachment send passes SMS service type to AppleScript")
            try expect(failure.evidence?.dbRowId == 61, "failed SMS attachment evidence row")
            try expect(failure.evidence?.dbError == 25, "failed SMS attachment evidence error")
            try expect(failure.evidence?.transferState == 6, "failed SMS attachment evidence transfer state")
        }
    }

}
}
