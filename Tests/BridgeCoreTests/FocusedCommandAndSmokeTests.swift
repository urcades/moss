@testable import BridgeCore
import Foundation
import Testing

extension BridgeCoreFocusedTests {
@Suite("Commands and smoke flows")
struct FocusedCommandAndSmokeTests {
    @Test
    static func focusedChecks() async throws {
        try await testSQLiteMessageSourceAttachmentRowsAndClassification()
        try await testSQLiteMessageSourceReadsAttributedBodyOnlyText()
        try testPreviousImageReferenceAddsRecentImage()
        try testPreviousImageReferenceSkipsUnsupportedRecentImage()
        try testLiveSmokeResultsStatusHighlightsLatestBlocker()
        try testLiveSmokeResultsKeepLatestPerSmokeName()
        try testRecordLiveSmokeResultPersistsToState()
        try await testMissingPreviousImageReferenceAsksForSource()
        try await testCodexSmokeAttachmentCommandSendsProbeAndSummary()
        try await testCodexSmokeBridgeAttachCommandUsesDirectiveHandoff()
        try await testCodexSmokeGeneratedImageStartsAppServerAndAttachesResult()
        try await testCodexSmokeEditImageCheckUsesPreviousImageAndAttachesResult()
        try await testCodexSmokeCapabilityCommandRunsAppServerProbe()
        try await testCodexSmokeAppServerCommandRunsFinalAnswerProbe()
        try await testCodexGatesCommandRepliesWithChecklist()
        try await testCodexTrustedGatesCommandRepliesWithEvidence()
        try testTrustedGateRunbookListsExactMessagesAndFollowUps()
        try await testCodexSmokeOutboundImageCheckSendsProbeAndBuildsFollowUp()
        try await testCodexSmokeCallbackCapturesNextReplyAndClearsState()
        try await testCodexSmokeAppServerCallbackStartsDefaultBackendTurn()
        try await testCodexSmokeMcpElicitationCallbackStartsDefaultBackendTurn()
        try testInboundImageSmokeBuildsLocalImageRequest()
        try testOutboundImageSmokeBuildsLocalImageRequest()
        try testImageEditSmokeBuildsPreviousImageRequest()
        try testAppServerCallbackSmokeResponseShapes()
        try testInboundImageSmokeRequiresTrustedInboundImage()
        try await testInboundImageSmokeRecoversLatestTrustedImageFromMessagesDb()
        try testDiagnosticMentionOfDailyBriefingDoesNotCreateAutomation()
        try testAutomationCreationClassifierMatrix()
        try testCodexAutomationCreationWritesAppAutomationToml()
        try testCodexAutomationSmokeCreatesRouteAndStatus()
        try testActiveBridgeSmokeAutomationDiagnostics()
    }

    private static func expectPath(_ path: String?) throws -> String {
        guard let path else {
            throw TestFailure(description: "Expected path")
        }
        return path
    }

    private static func testSQLiteMessageSourceAttachmentRowsAndClassification() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        let home = paths.tmpDir.appendingPathComponent("home")
        let pictures = home.appendingPathComponent("Pictures")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        let image = pictures.appendingPathComponent("photo.png")
        let pdf = paths.tmpDir.appendingPathComponent("paper.pdf")
        let unsupported = paths.tmpDir.appendingPathComponent("archive.weird")
        try Data("image".utf8).write(to: image)
        try Data("%PDF".utf8).write(to: pdf)

        try runSQLite(db, """
        INSERT INTO handle (ROWID, id, service)
        VALUES (1, '+15551234567', 'iMessage');
        INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id)
        VALUES (10, 'attachment-only', '', 0, 0, 'iMessage', 1);
        INSERT INTO attachment (ROWID, transfer_name, filename, mime_type, uti, transfer_state)
        VALUES (100, 'photo.png', '~/Pictures/photo.png', 'image/png', 'public.png', 5);
        INSERT INTO message_attachment_join (message_id, attachment_id)
        VALUES (10, 100);
        INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id)
        VALUES (11, 'multi-attachment', 'Here are files', 0, 0, 'iMessage', 1);
        INSERT INTO attachment (ROWID, transfer_name, filename, mime_type, uti, transfer_state)
        VALUES
          (101, 'paper.pdf', \(sqlQuotedLiteral(pdf.path)), 'application/pdf', 'com.adobe.pdf', 5),
          (102, 'archive.weird', \(sqlQuotedLiteral(unsupported.path)), 'application/octet-stream', 'public.data', 5);
        INSERT INTO message_attachment_join (message_id, attachment_id)
        VALUES (11, 101), (11, 102);
        """)
        let source = SQLiteMessageSource(
            dbPath: db.path,
            trustedSenders: ["+15551234567"],
            homeDir: home.path
        )

        let latest = try await source.latestMatchingMessage()
        let messages = try await source.fetchNewMessages(afterRowId: 0)

        try expect(latest?.rowId == 11, "sqlite source latest attachment row")
        try expect(messages.map(\.rowId) == [10, 11], "sqlite source returns attachment-only and multi-attachment rows")
        try expect(messages[0].text.isEmpty, "sqlite source preserves attachment-only empty text")
        try expect(messages[0].attachments.count == 1, "sqlite source returns attachment-only attachment")
        try expect(messages[0].attachments[0].absolutePath == image.path, "sqlite source expands tilde attachment path")
        try expect(messages[0].attachments[0].kind == "image", "sqlite source classifies image attachment")
        try expect(messages[0].attachments[0].exists, "sqlite source records existing image attachment")
        try expect(messages[1].attachments.map(\.kind) == ["pdf", "unsupported"], "sqlite source classifies pdf and unsupported attachments")
        try expect(messages[1].attachments.map(\.exists) == [true, false], "sqlite source records attachment existence")
    }

    private static func testSQLiteMessageSourceReadsAttributedBodyOnlyText() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        let attributed = attributedBodyFixture(text: "Hello?", extraStrings: ["streamtyped", "NSAttributedString", "NSObject", "__kIMMessagePartAttributeName"])
        try runSQLite(db, """
        INSERT INTO handle (ROWID, id, service)
        VALUES (1, '+15551234567', 'iMessage');
        INSERT INTO message (ROWID, guid, text, attributedBody, is_from_me, date, service, handle_id)
        VALUES (20, 'attributed-only', NULL, \(sqliteBlobLiteral(attributed)), 0, 1000000000, 'iMessage', 1);
        """)
        let source = SQLiteMessageSource(
            dbPath: db.path,
            trustedSenders: ["+15551234567"],
            homeDir: paths.homeDir.path
        )

        let latest = try await source.latestMatchingMessage()
        let messages = try await source.fetchNewMessages(afterRowId: 0)

        try expect(latest?.rowId == 20, "sqlite source latest sees attributed-body-only text")
        try expect(messages.count == 1, "sqlite source returns attributed-body-only row")
        try expect(messages[0].text == "Hello?", "sqlite source extracts user text from attributedBody")
        try expect(!messages[0].text.contains("NSAttributedString"), "attributedBody extraction filters archive metadata")
        try expect(!messages[0].text.contains("__kIMMessagePartAttributeName"), "attributedBody extraction filters Messages metadata")
    }

    private static func testPreviousImageReferenceAddsRecentImage() throws {
        let imagePath = NSTemporaryDirectory() + "/bridge-recent-source.png"
        FileManager.default.createFile(atPath: imagePath, contents: Data("image".utf8), attributes: nil)
        let batch = PendingBatch(
            handleId: "+1",
            service: "iMessage",
            startedAt: "2026-05-20T10:00:00.000Z",
            deadlineAt: "2026-05-20T10:00:01.000Z",
            items: [
                MessageItem(rowId: 12, guid: "follow-up", text: "Modify that image to make the background blue.", handleId: "+1", service: "iMessage", receivedAt: "2026-05-20T10:00:00.000Z", attachments: [])
            ]
        )
        let recent = RecentMediaRef(direction: "inbound", rowId: 11, handleId: "+1", service: "iMessage", path: imagePath, transferName: "source.png", kind: "image", createdAt: "2026-05-20T09:59:00.000Z", exists: true)

        let request = buildPromptRequest(from: batch, recentMediaRefs: [recent])

        try expect(request.attachments.map(\.absolutePath) == [imagePath], "previous image reference attaches recent image")
        try expect(request.promptText.contains("Bridge media context:"), "previous image context is explicit")
    }

    private static func testPreviousImageReferenceSkipsUnsupportedRecentImage() throws {
        let supportedPath = NSTemporaryDirectory() + "/bridge-recent-source-supported.png"
        let unsupportedPath = NSTemporaryDirectory() + "/bridge-recent-source-newer.heic"
        FileManager.default.createFile(atPath: supportedPath, contents: Data("png".utf8), attributes: nil)
        FileManager.default.createFile(atPath: unsupportedPath, contents: Data("heic".utf8), attributes: nil)
        let batch = PendingBatch(
            handleId: "+1",
            service: "iMessage",
            startedAt: "2026-05-20T10:00:00.000Z",
            deadlineAt: "2026-05-20T10:00:01.000Z",
            items: [
                MessageItem(rowId: 12, guid: "follow-up", text: "Modify that image to make the background blue.", handleId: "+1", service: "iMessage", receivedAt: "2026-05-20T10:00:00.000Z", attachments: [])
            ]
        )
        let olderSupported = RecentMediaRef(direction: "inbound", rowId: 10, handleId: "+1", service: "iMessage", path: supportedPath, transferName: "source.png", kind: "image", createdAt: "2026-05-20T09:58:00.000Z", exists: true)
        let newerUnsupported = RecentMediaRef(direction: "inbound", rowId: 11, handleId: "+1", service: "iMessage", path: unsupportedPath, transferName: "source.heic", kind: "image", createdAt: "2026-05-20T09:59:00.000Z", exists: true)

        let request = buildPromptRequest(from: batch, recentMediaRefs: [olderSupported, newerUnsupported])

        try expect(request.attachments.map(\.absolutePath) == [supportedPath], "previous image reference skips unsupported newer image and attaches older compatible image")
        try expect(latestEligibleRecentImage(for: "+1", service: "iMessage", in: [newerUnsupported]) == nil, "unsupported recent image is not usable for app-server image input")
        try expect(recentMediaRefsStatusText([newerUnsupported]).contains("app-server-unsupported"), "status marks unsupported image refs")
    }

    private static func testLiveSmokeResultsStatusHighlightsLatestBlocker() throws {
        let results = [
            LiveSmokeResult(
                name: "chrome",
                marker: "MARKER_OLD",
                status: "passed",
                detail: "SUCCESS",
                threadId: nil,
                turnId: nil,
                updatedAt: "2026-05-22T12:00:00.000Z"
            ),
            LiveSmokeResult(
                name: "app-server-callback",
                marker: "MARKER_NEW",
                status: "blocked",
                detail: "request_user_input is unavailable in Default mode",
                threadId: "thread-callback",
                turnId: "turn-callback",
                updatedAt: "2026-05-22T12:10:00.000Z"
            )
        ]

        let text = liveSmokeResultsStatusText(results)

        try expect(text.contains("2 result(s)"), "live smoke status reports result count")
        try expect(text.contains("app-server-callback blocked"), "live smoke status highlights blocked latest result")
        try expect(text.contains("MARKER_NEW"), "live smoke status includes marker")
        try expect(text.contains("thread thread-callback"), "live smoke status includes thread id")
        try expect(text.contains("request_user_input is unavailable in Default mode"), "live smoke status includes blocker detail")
    }

    private static func testLiveSmokeResultsKeepLatestPerSmokeName() throws {
        let older = LiveSmokeResult(name: "chrome", marker: "OLD", status: "passed", detail: "old success", updatedAt: "2026-05-22T12:00:00.000Z")
        let newer = LiveSmokeResult(name: "chrome", marker: "NEW", status: "blocked", detail: "new blocker", updatedAt: "2026-05-22T12:10:00.000Z")
        let browser = LiveSmokeResult(name: "browser", marker: "BROWSER", status: "blocked", detail: "iab", updatedAt: "2026-05-22T12:05:00.000Z")

        let results = updatedLiveSmokeResults([older, browser], with: newer)

        try expect(results.count == 2, "live smoke results keep one result per smoke name")
        try expect(results.contains(where: { $0.name == "chrome" && $0.marker == "NEW" }), "live smoke results replace older same-name result")
        try expect(!results.contains(where: { $0.marker == "OLD" }), "live smoke results drop older same-name result")
        try expect(results.map(\.name) == ["browser", "chrome"], "live smoke results remain sorted by update time")
    }

    private static func testRecordLiveSmokeResultPersistsToState() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.state.save(defaultBridgeState())

        try recordLiveSmokeResult(
            stores: stores,
            name: "computer-use",
            marker: "DOCTOR_MARKER",
            status: "blocked",
            detail: "cgWindowNotFound",
            threadId: "thread-doctor",
            turnId: nil,
            updatedAt: Date(timeIntervalSince1970: 1_778_640_000)
        )

        let reloaded = try stores.state.load()
        try expect(reloaded.liveSmokeResults?.count == 1, "record live smoke result persists one result")
        try expect(reloaded.liveSmokeResults?.first?.name == "computer-use", "record live smoke result persists name")
        try expect(reloaded.liveSmokeResults?.first?.detail == "cgWindowNotFound", "record live smoke result persists detail")
        try expect(reloaded.liveSmokeResults?.first?.updatedAt == "2026-05-13T02:40:00.000Z", "record live smoke result uses supplied timestamp")
    }

    private static func testMissingPreviousImageReferenceAsksForSource() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.activeJobAckEnabled = false
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-image-followup", text: "Can you modify that image to add a hat?", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        let replies = await sink.repliesSnapshot()
        try expect(replies.map(\.text) == ["Please send the image you want me to modify, then tell me the edit you want."], "missing image follow-up asks for source")
    }

    private static func testCodexSmokeAttachmentCommandSendsProbeAndSummary() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-attachment", text: "/codex smoke attachment", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        let attachments = await sink.attachmentsSnapshot()
        let replies = await sink.repliesSnapshot()

        try expect(attachments.count == 1, "codex smoke attachment sends one image probe")
        try expect(attachments.first?.filePath.hasSuffix(".png") == true, "codex smoke attachment creates png probe")
        try expect(replies.count == 1, "codex smoke attachment sends one summary reply")
        try expect(replies.first?.text.contains("Smoke attachment passed: CODEX_BRIDGE_SMOKE_ATTACHMENT_") == true, "codex smoke attachment reports marker")
        try expect(replies.first?.text.contains("Evidence: attachment dbObserved") == true, "codex smoke attachment reports delivery evidence")
        let state = try stores.state.load()
        try expect(state.lastOutboundSend?.kind == "attachment", "codex smoke attachment preserves probe as last outbound send")
    }

    private static func testCodexSmokeBridgeAttachCommandUsesDirectiveHandoff() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-bridge-attach", text: "/codex smoke bridge-attach", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        let attachments = await sink.attachmentsSnapshot()
        let replies = await sink.repliesSnapshot()
        let events = await sink.eventsSnapshot()

        try expect(attachments.count == 1, "codex smoke bridge-attach sends one directive image")
        try expect(replies.count == 2, "codex smoke bridge-attach sends generated text plus summary")
        try expect(replies.first?.text.contains("CODEX_BRIDGE_SMOKE_BRIDGE-ATTACH_") == true, "codex smoke bridge-attach sends generated success text")
        try expect(replies.last?.text.contains("Smoke bridge-attach passed: CODEX_BRIDGE_SMOKE_BRIDGE-ATTACH_") == true, "codex smoke bridge-attach reports summary")
        try expect(events.first == "attachment:\(attachments.first!.filePath)", "codex smoke bridge-attach sends attachment first")
        try expect(!replies.contains { $0.text.contains("BRIDGE_ATTACH:") }, "codex smoke bridge-attach strips directive from Messages text")
    }

    private static func testCodexSmokeGeneratedImageStartsAppServerAndAttachesResult() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-generated-image", text: "/codex smoke generated-image", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let backend = GeneratedImageSmokeCodexBackend()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        _ = try await waitForState(stores, timeout: 3) { noThreadHasActiveJob($0) }
        let attachments = await sink.attachmentsSnapshot()
        let replies = try await waitForReplies(sink, count: 2)
        let events = await sink.eventsSnapshot()
        let promptText = await backend.promptText()
        let state = try stores.state.load()
        let smokeResult = state.liveSmokeResults?.first { $0.name == "messages-generated-image" }

        try expect(promptText?.contains("BRIDGE_ATTACH:") == true, "generated-image smoke prompt asks for bridge attachment")
        try expect(attachments.count == 1, "generated-image smoke sends generated attachment")
        try expect(attachments.first?.filePath.hasSuffix(".png") == true, "generated-image smoke attaches png artifact")
        try expect(replies.contains { $0.text.contains("Smoke generated-image started: CODEX_BRIDGE_SMOKE_GENERATED-IMAGE_") }, "generated-image smoke reports start marker")
        try expect(replies.contains { $0.text.contains("CODEX_BRIDGE_SMOKE_GENERATED-IMAGE_") && $0.text.contains("SUCCESS generated image ready") }, "generated-image smoke sends app-server final text")
        guard let attachmentIndex = events.firstIndex(where: { $0.hasPrefix("attachment:") }),
              let finalTextIndex = events.firstIndex(where: { $0.contains("SUCCESS generated image ready") }) else {
            throw TestFailure(description: "Expected generated image attachment and final success text events")
        }
        try expect(attachmentIndex < finalTextIndex, "generated-image smoke sends attachment before success text")
        try expect(smokeResult?.status == "passed", "generated-image smoke persists final pass status")
        try expect(smokeResult?.threadId == "thread-generated-image", "generated-image smoke persists final thread id")
        try expect(smokeResult?.turnId == "turn-generated-image", "generated-image smoke persists final turn id")
        try expect(smokeResult?.detail.contains("SUCCESS generated image ready") == true, "generated-image smoke persists final response")
    }

    private static func testCodexSmokeEditImageCheckUsesPreviousImageAndAttachesResult() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        let sourceImage = paths.tmpDir.appendingPathComponent("previous-source.png")
        try Data("source image".utf8).write(to: sourceImage)
        var state = defaultBridgeState()
        state.recentMediaRefs = [
            RecentMediaRef(direction: "outbound", rowId: 10, handleId: "+1", service: "iMessage", path: sourceImage.path, transferName: "previous-source.png", kind: "image", createdAt: "2026-01-01T00:00:00.000Z", exists: true)
        ]
        try stores.state.save(state)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-edit-image", text: "/codex smoke edit-image-check", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let backend = GeneratedImageSmokeCodexBackend()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        _ = try await waitForState(stores, timeout: 3) { noThreadHasActiveJob($0) }
        let attachments = await sink.attachmentsSnapshot()
        let replies = try await waitForReplies(sink, count: 1)
        let events = await sink.eventsSnapshot()
        let request = await backend.requestSnapshot()
        let reloaded = try stores.state.load()

        try expect(request?.attachments.map(\.absolutePath) == [sourceImage.path], "edit-image smoke passes previous source image to app-server")
        try expect(request?.promptText.contains("Modify that image") == true, "edit-image smoke uses previous-image prompt")
        try expect(attachments.count == 1, "edit-image smoke sends edited image attachment")
        try expect(attachments.first?.filePath.hasSuffix(".png") == true, "edit-image smoke attaches png artifact")
        try expect(replies.count == 1, "edit-image smoke sends one summary reply")
        try expect(replies.first?.text.contains("Smoke edit-image-check passed: CODEX_BRIDGE_SMOKE_EDIT-IMAGE-CHECK_") == true, "edit-image smoke reports pass marker")
        try expect(replies.first?.text.contains("BRIDGE_ATTACH:") == false, "edit-image smoke strips attachment directive from summary")
        guard let attachmentIndex = events.firstIndex(where: { $0.hasPrefix("attachment:") }),
              let textIndex = events.firstIndex(where: { $0.contains("Smoke edit-image-check passed:") }) else {
            throw TestFailure(description: "Expected edit image attachment and summary events")
        }
        try expect(attachmentIndex < textIndex, "edit-image smoke sends attachment before summary text")
        try expect(reloaded.recentMediaRefs?.contains(where: { $0.direction == "outbound" && $0.path == attachments.first?.filePath }) == true, "edit-image smoke records edited outbound media ref")
    }

    @Test
    static func previousImageFollowUpConvertsNewestHEIC() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        let olderPng = paths.tmpDir.appendingPathComponent("older-source.png")
        let latestHEIC = paths.tmpDir.appendingPathComponent("latest-source.heic")
        try bridgeSmokePNGData().write(to: olderPng)
        try Data("deterministic-heic-source".utf8).write(to: latestHEIC)
        let jpegData = try #require(Data(base64Encoded: "/9j/4AAQSkZJRgABAQAASABIAAD/4QBMRXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAA6ABAAMAAAABAAEAAKACAAQAAAABAAAAAaADAAQAAAABAAAAAQAAAAD/7QA4UGhvdG9zaG9wIDMuMAA4QklNBAQAAAAAAAA4QklNBCUAAAAAABDUHYzZjwCyBOmACZjs+EJ+/8AAEQgAAQABAwEiAAIRAQMRAf/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/EAB8BAAMBAQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKC//EALURAAIBAgQEAwQHBQQEAAECdwABAgMRBAUhMQYSQVEHYXETIjKBCBRCkaGxwQkjM1LwFWJy0QoWJDThJfEXGBkaJicoKSo1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoKDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uLj5OXm5+jp6vLz9PX29/j5+v/bAEMAAgICAgICAwICAwUDAwMFBgUFBQUGCAYGBgYGCAoICAgICAgKCgoKCgoKCgwMDAwMDA4ODg4ODw8PDw8PDw8PD//bAEMBAgICBAQEBwQEBxALCQsQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEP/dAAQAAf/aAAwDAQACEQMRAD8A+lKKKK7D6A//2Q=="))

        var state = defaultBridgeState()
        state.recentMediaRefs = [
            RecentMediaRef(direction: "inbound", rowId: 10, handleId: "+1", service: "iMessage", path: olderPng.path, transferName: "older-source.png", kind: "image", createdAt: "2026-01-01T00:00:00.000Z", exists: true),
            RecentMediaRef(direction: "inbound", rowId: 11, handleId: "+1", service: "iMessage", path: latestHEIC.path, transferName: "latest-source.heic", kind: "image", createdAt: "2026-01-01T00:00:01.000Z", exists: true)
        ]
        try stores.state.save(state)

        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let followUp = MessageItem(rowId: 12, guid: "guid-edit-latest-heic", text: "Modify that image to add a label.", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:02.000Z", attachments: [])
        let batch = PendingBatch(handleId: "+1", service: "iMessage", startedAt: "2026-01-01T00:00:02.000Z", deadlineAt: "2026-01-01T00:00:03.000Z", items: [followUp])
        let ordinaryRequest = buildPromptRequest(from: batch, recentMediaRefs: state.recentMediaRefs ?? [])
        try expect(ordinaryRequest.attachments.map(\.absolutePath) == [olderPng.path], "ordinary recent-image selection falls back to the older compatible PNG")

        let source = QueueMessageSource(messages: [followUp])
        let sink = CapturingReplySink()
        let backend = CapturingCodexBackend(response: "converted latest image")
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            appServerImageConversion: { inputPath, outputPath in
                guard inputPath == latestHEIC.path else {
                    throw TestFailure(description: "Image conversion received the wrong newest source")
                }
                try jpegData.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
            },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        _ = try await waitForState(stores, timeout: 3) { noThreadHasActiveJob($0) }
        let request = await backend.requestSnapshot()
        let reloaded = try stores.state.load()
        let attached = request?.attachments.first?.absolutePath

        try expect(attached != nil, "converted previous-image follow-up attaches an image")
        try expect(attached != olderPng.path, "converted previous-image follow-up does not fall back to older supported image")
        try expect(attached?.hasSuffix(".jpg") == true, "converted previous-image follow-up attaches JPEG conversion")
        try expect(attached.map(appServerSupportedLocalImagePath) == true, "converted previous-image follow-up yields an app-server-supported image")
        if let attached {
            let attachedData = try Data(contentsOf: URL(fileURLWithPath: attached))
            try expect(attachedData == jpegData, "converted previous-image follow-up persists a usable JPEG")
        }
        try expect(reloaded.recentMediaRefs?.contains(where: { $0.rowId == 11 && $0.path == attached }) == true, "converted previous-image follow-up records converted media ref")
    }

    private static func testCodexSmokeCapabilityCommandRunsAppServerProbe() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-chrome", text: "/codex smoke chrome", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let backend = CapturingCodexBackend(response: "placeholder")
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        let replies = await sink.repliesSnapshot()
        let request = await backend.requestSnapshot()
        let state = try stores.state.load()
        let smokeResult = state.liveSmokeResults?.first { $0.name == "messages-chrome" }

        try expect(replies.count == 1, "codex smoke capability sends one summary reply")
        try expect(replies.first?.text.contains("Smoke chrome passed: CODEX_BRIDGE_SMOKE_CHROME_") == true, "codex smoke capability reports marker")
        try expect(replies.first?.text.contains("Thread id: thread-smoke") == true, "codex smoke capability reports thread id")
        try expect(request?.promptText.contains("Use @Chrome") == true, "codex smoke capability prompts app-server for Chrome")
        try expect(smokeResult?.status == "passed", "messages smoke capability persists pass status")
        try expect(smokeResult?.threadId == "thread-smoke", "messages smoke capability persists thread id")
        try expect(smokeResult?.turnId == "turn-smoke", "messages smoke capability persists turn id")
        try expect(smokeResult?.detail.contains("Smoke chrome passed:") == true, "messages smoke capability persists visible summary")
    }

    private static func testCodexSmokeAppServerCommandRunsFinalAnswerProbe() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-app-server", text: "/codex smoke app-server", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let backend = CapturingCodexBackend(response: "normal final answer")
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        let replies = await sink.repliesSnapshot()
        let request = await backend.requestSnapshot()

        try expect(replies.count == 1, "codex smoke app-server sends one summary reply")
        try expect(replies.first?.text.contains("Smoke app-server passed: CODEX_BRIDGE_SMOKE_APP-SERVER_") == true, "codex smoke app-server reports marker")
        try expect(replies.first?.text.contains("Thread id: thread-smoke") == true, "codex smoke app-server reports thread id")
        try expect(request?.promptText.contains("Do not call tools") == true, "codex smoke app-server asks for a no-tool final answer")
    }

    private static func testCodexGatesCommandRepliesWithChecklist() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.allowedSender = "+1"
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-codex-gates", text: "/codex gates", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        let replies = await sink.repliesSnapshot()

        try expect(replies.count == 1, "codex gates sends one checklist reply")
        try expect(replies.first?.text.contains("Apple Messages Bridge gates:") == true, "codex gates reply has concise checklist header")
        try expect(replies.first?.text.contains("\n\nTrusted Messages gates:") == true, "codex gates reply separates paragraphs")
        try expect(replies.first?.text.contains("Live smoke blockers:") == true, "codex gates reply summarizes live blockers")
        try expect(replies.first?.text.contains("Use /codex gates verbose for the full local/CLI gate checklist.") == true, "codex gates reply points to verbose checklist")
    }

    private static func testCodexTrustedGatesCommandRepliesWithEvidence() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let db = try makeSmokeMessagesDb(paths: paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.messagesDbPath = db.path
        config.allowedSender = "+1-520-609-9095"
        config.batchWindowMs = 1
        try stores.config.save(config)
        try runSQLite(db, """
        INSERT INTO handle (ROWID, id, service)
        VALUES (1, '+1 (520) 609-9095', 'iMessage');
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
        VALUES (1, 'guid-codex-trusted-gates', '/codex trusted-gates', 0, 0, 0, 1000000000, 'iMessage', 1);
        """)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-codex-trusted-gates", text: "/codex trusted-gates", handleId: "+1-520-609-9095", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        let replies = await sink.repliesSnapshot()

        try expect(replies.count == 1, "codex trusted-gates sends one evidence reply")
        try expect(replies.first?.text.contains("Trusted Messages gate evidence:") == true, "codex trusted-gates reply has evidence header")
        try expect(replies.first?.text.contains("/codex trusted-gates:") == false, "codex trusted-gates is an observer, not a required gate")
        try expect(replies.first?.text.contains("Next trusted command to send from Apple Messages: /codex status") == true, "codex trusted-gates names next missing command")
    }

    private static func testTrustedGateRunbookListsExactMessagesAndFollowUps() throws {
        let text = trustedGateRunbookText()

        try expect(text.contains("Trusted Messages gate runbook"), "trusted gate runbook has header")
        try expect(text.contains("1. /codex status"), "trusted gate runbook starts with status")
        try expect(text.contains("/codex smoke mcp-elicitation-callback"), "trusted gate runbook includes MCP elicitation command")
        try expect(text.contains("After `/codex smoke callback` prompts, reply exactly: callback smoke reply"), "trusted gate runbook includes callback follow-up")
        try expect(text.contains("After `/codex smoke app-server-callback` prompts, reply exactly: app-server callback smoke reply"), "trusted gate runbook includes app-server callback follow-up")
        try expect(text.contains("After `/codex smoke mcp-elicitation-callback` prompts, reply exactly: mcp elicitation smoke reply"), "trusted gate runbook includes MCP elicitation follow-up")
    }

    private static func testCodexSmokeOutboundImageCheckSendsProbeAndBuildsFollowUp() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-outbound-image", text: "/codex smoke outbound-image-check", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let backend = CapturingCodexBackend(response: "outbound image attached")
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        let attachments = await sink.attachmentsSnapshot()
        let replies = await sink.repliesSnapshot()
        let request = await backend.requestSnapshot()
        let state = try stores.state.load()

        try expect(attachments.count == 1, "codex smoke outbound-image-check sends one image probe")
        try expect(attachments.first?.filePath.hasSuffix(".png") == true, "codex smoke outbound-image-check creates png probe")
        try expect(replies.count == 1, "codex smoke outbound-image-check sends one summary reply")
        try expect(replies.first?.text.contains("Smoke outbound-image-check delivery: CODEX_BRIDGE_SMOKE_OUTBOUND-IMAGE-CHECK_") == true, "codex smoke outbound-image-check reports delivery marker")
        try expect(replies.first?.text.contains("Smoke outbound-image-check passed: CODEX_BRIDGE_SMOKE_OUTBOUND-IMAGE-CHECK_") == true, "codex smoke outbound-image-check reports app-server pass")
        try expect(request?.attachments.count == 1, "codex smoke outbound-image-check passes one image to app-server")
        try expect(request?.attachments.first?.absolutePath == attachments.first?.filePath, "codex smoke outbound-image-check passes the sent image to app-server")
        try expect(state.recentMediaRefs?.contains(where: { $0.direction == "outbound" && $0.path == attachments.first?.filePath }) == true, "codex smoke outbound-image-check records outbound media ref")
    }

    private static func testCodexSmokeCallbackCapturesNextReplyAndClearsState() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-callback", text: "/codex smoke callback", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            now: { Date(timeIntervalSince1970: 1_777_777_777) }
        )

        try await service.initialize()
        try await service.tick()
        var replies = await sink.repliesSnapshot()
        var state = try stores.state.load()
        try expect(replies.count == 1, "codex smoke callback sends pending instructions")
        try expect(replies.first?.text.contains("Smoke callback pending: CODEX_BRIDGE_SMOKE_CALLBACK_") == true, "codex smoke callback reports pending marker")
        try expect(state.pendingInteractiveCallback?.method == "bridge/smoke/interactiveCallback", "codex smoke callback persists pending callback")

        source.append(MessageItem(rowId: 2, guid: "guid-smoke-callback-answer", text: "callback answer", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:01.000Z", attachments: []))
        try await service.tick()
        replies = await sink.repliesSnapshot()
        state = try stores.state.load()

        try expect(replies.count == 2, "codex smoke callback sends completion reply")
        try expect(replies.last?.text.contains("Smoke callback passed: CODEX_BRIDGE_SMOKE_CALLBACK_") == true, "codex smoke callback reports success marker")
        try expect(replies.last?.text.contains("Captured: callback answer") == true, "codex smoke callback reports captured reply")
        try expect(state.pendingInteractiveCallback == nil, "codex smoke callback clears pending state")
        try expect(noThreadHasActiveJob(state), "codex smoke callback does not start a codex job")
    }

    private static func testCodexSmokeAppServerCallbackStartsDefaultBackendTurn() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.timeoutMs = 5_000
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-app-server-callback", text: "/codex smoke app-server-callback", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            makeDefaultCodex: { _, responder in ResponderCodexBackend(responder: responder) },
            useDefaultCodexBackend: true,
            now: Date.init
        )

        try await service.initialize()
        try await service.tick()
        var replies = try await waitForReplies(sink, count: 2)
        try expect(replies.contains { $0.text.contains("Smoke app-server-callback started: CODEX_BRIDGE_SMOKE_APP-SERVER-CALLBACK_") }, "app-server callback smoke reports started marker")
        try expect(replies.contains { $0.text.contains("Codex needs your input to continue:") }, "app-server callback smoke sends real callback prompt")
        var state = try stores.state.load()
        try expect(state.pendingInteractiveCallback?.method == "item/tool/requestUserInput", "app-server callback smoke persists app-server callback")
        try expect(state.oldestRunningJob?.statusKind == .waitingForUser, "app-server callback smoke leaves active job waiting for user")

        source.append(MessageItem(rowId: 2, guid: "guid-smoke-app-server-callback-answer", text: "violet", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:01.000Z", attachments: []))
        try await service.tick()
        replies = try await waitForReplies(sink) { replies in
            replies.contains { $0.text.contains("SUCCESS callback reply: violet") }
        }
        try expect(replies.contains { $0.text == "Got it. I captured that reply for the pending Codex prompt." }, "app-server callback answer is acknowledged")
        try expect(replies.contains { $0.text.contains("SUCCESS callback reply: violet") }, "app-server callback smoke completes original turn")
        state = try await waitForState(stores, timeout: 3) { state in
            state.pendingInteractiveCallback == nil && noThreadHasActiveJob(state)
        }
        try expect(state.threads?.contains { $0.codexThreadId == "thread-callback" } == true, "app-server callback smoke preserves Codex thread id even when its historical receipt-time slice recloses")
        let smokeResult = state.liveSmokeResults?.first { $0.name == "messages-app-server-callback" }
        try expect(smokeResult?.status == "passed", "app-server callback smoke persists final pass status")
        try expect(smokeResult?.threadId == "thread-callback", "app-server callback smoke persists thread id")
        try expect(smokeResult?.turnId == "turn-callback", "app-server callback smoke persists turn id")
        try expect(smokeResult?.detail.contains("SUCCESS callback reply: violet") == true, "app-server callback smoke persists final callback reply")
    }

    private static func testCodexSmokeMcpElicitationCallbackStartsDefaultBackendTurn() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.timeoutMs = 5_000
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-smoke-mcp-elicitation", text: "/codex smoke mcp-elicitation-callback", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            makeDefaultCodex: { _, responder in ResponderCodexBackend(responder: responder) },
            useDefaultCodexBackend: true,
            now: Date.init
        )

        try await service.initialize()
        try await service.tick()
        var replies = try await waitForReplies(sink, count: 2)
        try expect(replies.contains { $0.text.contains("Smoke mcp-elicitation-callback started: CODEX_BRIDGE_SMOKE_MCP-ELICITATION-CALLBACK_") }, "MCP elicitation smoke reports started marker")
        try expect(replies.contains { $0.text.contains("Codex needs your input to continue:") }, "MCP elicitation smoke sends real callback prompt")
        var state = try stores.state.load()
        try expect(state.pendingInteractiveCallback?.method == "mcpServer/elicitation/request", "MCP elicitation smoke persists elicitation callback")
        try expect(state.oldestRunningJob?.statusKind == .waitingForUser, "MCP elicitation smoke leaves active job waiting for user")

        source.append(MessageItem(rowId: 2, guid: "guid-smoke-mcp-elicitation-answer", text: "orange", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:01.000Z", attachments: []))
        try await service.tick()
        replies = try await waitForReplies(sink) { replies in
            replies.contains { $0.text.contains("SUCCESS elicitation reply: orange") }
        }
        try expect(replies.contains { $0.text == "Got it. I captured that reply for the pending Codex prompt." }, "MCP elicitation answer is acknowledged")
        try expect(replies.contains { $0.text.contains("SUCCESS elicitation reply: orange") }, "MCP elicitation smoke completes original turn")
        state = try await waitForState(stores, timeout: 3) { state in
            state.pendingInteractiveCallback == nil && noThreadHasActiveJob(state)
        }
        let smokeResult = state.liveSmokeResults?.first { $0.name == "messages-mcp-elicitation-callback" }
        try expect(smokeResult?.status == "passed", "MCP elicitation smoke persists final pass status")
        try expect(smokeResult?.threadId == "thread-callback", "MCP elicitation smoke persists thread id")
        try expect(smokeResult?.turnId == "turn-callback", "MCP elicitation smoke persists turn id")
        try expect(smokeResult?.detail.contains("SUCCESS elicitation reply: orange") == true, "MCP elicitation smoke persists final reply")
    }

    private static func testInboundImageSmokeBuildsLocalImageRequest() throws {
        let imagePath = NSTemporaryDirectory() + "/bridge-inbound-smoke-source.png"
        FileManager.default.createFile(atPath: imagePath, contents: Data("image".utf8), attributes: nil)
        let olderOutbound = RecentMediaRef(direction: "outbound", rowId: 20, handleId: "+1", service: "iMessage", path: imagePath, transferName: "outbound.png", kind: "image", createdAt: "2026-05-20T09:00:00.000Z", exists: true)
        let inbound = RecentMediaRef(direction: "inbound", rowId: 21, handleId: "+1", service: "iMessage", path: imagePath, transferName: "source.png", kind: "image", createdAt: "2026-05-20T10:00:00.000Z", exists: true)

        let smoke = try buildInboundImageSmokeRequest(
            recipient: "+1",
            service: "iMessage",
            recentMediaRefs: [olderOutbound, inbound],
            now: Date(timeIntervalSince1970: 1_778_640_000),
            marker: "CODEXMSGCTL_SMOKE_INBOUND_IMAGE_TEST"
        )

        try expect(smoke.mediaRef == inbound, "inbound image smoke chooses recent trusted inbound image")
        try expect(smoke.request.attachments.count == 1, "inbound image smoke attaches exactly one image")
        try expect(smoke.request.attachments.first?.absolutePath == imagePath, "inbound image smoke passes local image path")
        try expect(smoke.request.promptText.contains("Bridge media context:"), "inbound image smoke uses previous-image bridge context")
    }

    private static func testOutboundImageSmokeBuildsLocalImageRequest() throws {
        let imagePath = NSTemporaryDirectory() + "/bridge-outbound-smoke-source.png"
        FileManager.default.createFile(atPath: imagePath, contents: Data("image".utf8), attributes: nil)
        let olderInbound = RecentMediaRef(direction: "inbound", rowId: 30, handleId: "+1", service: "iMessage", path: imagePath, transferName: "inbound.png", kind: "image", createdAt: "2026-05-20T09:00:00.000Z", exists: true)
        let outbound = RecentMediaRef(direction: "outbound", rowId: 31, handleId: "+1", service: "iMessage", path: imagePath, transferName: "outbound.png", kind: "image", createdAt: "2026-05-20T10:00:00.000Z", exists: true)

        let smoke = try buildOutboundImageSmokeRequest(
            recipient: "+1",
            service: "iMessage",
            recentMediaRefs: [olderInbound, outbound],
            now: Date(timeIntervalSince1970: 1_778_640_000),
            marker: "CODEXMSGCTL_SMOKE_OUTBOUND_IMAGE_TEST"
        )

        try expect(smoke.mediaRef == outbound, "outbound image smoke chooses recent trusted outbound image")
        try expect(smoke.request.attachments.count == 1, "outbound image smoke attaches exactly one image")
        try expect(smoke.request.attachments.first?.absolutePath == imagePath, "outbound image smoke passes local image path")
        try expect(smoke.request.promptText.contains("Bridge media context:"), "outbound image smoke uses previous-image bridge context")
    }

    private static func testImageEditSmokeBuildsPreviousImageRequest() throws {
        let imagePath = NSTemporaryDirectory() + "/bridge-edit-smoke-source.png"
        let artifactPath = NSTemporaryDirectory() + "/bridge-edit-smoke-output.png"
        FileManager.default.createFile(atPath: imagePath, contents: Data("image".utf8), attributes: nil)
        let olderInbound = RecentMediaRef(direction: "inbound", rowId: 20, handleId: "+1", service: "iMessage", path: imagePath, transferName: "source.png", kind: "image", createdAt: "2026-05-20T09:00:00.000Z", exists: true)
        let newerOutbound = RecentMediaRef(direction: "outbound", rowId: 21, handleId: "+1", service: "iMessage", path: imagePath, transferName: "generated.png", kind: "image", createdAt: "2026-05-20T10:00:00.000Z", exists: true)

        let smoke = try buildImageEditSmokeRequest(
            recipient: "+1",
            service: "iMessage",
            recentMediaRefs: [olderInbound, newerOutbound],
            artifactPath: artifactPath,
            marker: "EDIT_MARKER"
        )

        try expect(smoke.marker == "EDIT_MARKER", "image edit smoke keeps marker")
        try expect(smoke.mediaRef == newerOutbound, "image edit smoke chooses latest usable chat image")
        try expect(smoke.artifactPath == artifactPath, "image edit smoke records output artifact")
        try expect(smoke.request.attachments.map(\.absolutePath) == [imagePath], "image edit smoke attaches source image")
        try expect(smoke.request.promptText.contains("Modify that image"), "image edit smoke uses previous-image language")
        try expect(smoke.request.promptText.contains("BRIDGE_ATTACH: \(artifactPath)"), "image edit smoke asks app-server for attachment directive")
    }

    private static func testAppServerCallbackSmokeResponseShapes() throws {
        let answer = "purple"
        let inputResponse = appServerCallbackSmokeResponse(
            method: "item/tool/requestUserInput",
            params: [
                "questions": [
                    ["id": "choice", "question": "Pick one"],
                    ["id": "note", "question": "Say more"]
                ]
            ],
            answer: answer
        )
        let inputResult = inputResponse["result"] as? [String: Any]
        let answers = inputResult?["answers"] as? [String: Any]
        let choice = answers?["choice"] as? [String: Any]
        let note = answers?["note"] as? [String: Any]
        try expect(choice?["answers"] as? [String] == [answer], "callback smoke fills requestUserInput choice answers")
        try expect(note?["answers"] as? [String] == [answer], "callback smoke fills every requestUserInput question")

        let elicitationResponse = appServerCallbackSmokeResponse(
            method: "mcpServer/elicitation/request",
            params: ["message": "Confirm"],
            answer: answer
        )
        let elicitationResult = elicitationResponse["result"] as? [String: Any]
        let content = elicitationResult?["content"] as? [String: Any]
        try expect(elicitationResult?["action"] as? String == "accept", "callback smoke accepts elicitation")
        try expect(content?["response"] as? String == answer, "callback smoke includes elicitation text response")
        try expect(content?["confirmed"] as? Bool == true, "callback smoke includes confirmation for elicitation schemas")

        let prompt = bridgeAppServerCallbackSmokePrompt(marker: "CALLBACK_MARKER")
        try expect(prompt.contains("CALLBACK_MARKER"), "app-server callback smoke prompt includes marker")
        try expect(prompt.contains("requestUserInput"), "app-server callback smoke prompt asks for requestUserInput")
        let mcpPrompt = bridgeAppServerMcpElicitationSmokePrompt(marker: "MCP_MARKER")
        try expect(mcpPrompt.contains("MCP_MARKER"), "MCP elicitation smoke prompt includes marker")
        try expect(mcpPrompt.contains("MCP elicitation"), "MCP elicitation smoke prompt asks for MCP elicitation")
    }

    private static func testInboundImageSmokeRequiresTrustedInboundImage() throws {
        let unsupportedPath = NSTemporaryDirectory() + "/bridge-inbound-smoke-source.heic"
        FileManager.default.createFile(atPath: unsupportedPath, contents: Data("image".utf8), attributes: nil)
        do {
            _ = try buildInboundImageSmokeRequest(
                recipient: "+1",
                service: "iMessage",
                recentMediaRefs: [
                    RecentMediaRef(direction: "outbound", rowId: 20, handleId: "+1", service: "iMessage", path: "/tmp/missing.png", transferName: "missing.png", kind: "image", createdAt: "2026-05-20T09:00:00.000Z", exists: true),
                    RecentMediaRef(direction: "inbound", rowId: 21, handleId: "+1", service: "iMessage", path: unsupportedPath, transferName: "source.heic", kind: "image", createdAt: "2026-05-20T09:01:00.000Z", exists: true)
                ],
                marker: "CODEXMSGCTL_SMOKE_INBOUND_IMAGE_TEST"
            )
            throw TestFailure(description: "Expected inbound image smoke precondition failure")
        } catch StoreError.validation(let message) {
            try expect(message.contains("no usable app-server-compatible recent inbound image"), "inbound image smoke explains missing compatible inbound image")
        }
    }

    private static func testInboundImageSmokeRecoversLatestTrustedImageFromMessagesDb() async throws {
        let paths = testPaths()
        let db = try makeSmokeMessagesDb(paths: paths)
        let imagePath = paths.tmpDir.appendingPathComponent("inbound-db-image.png")
        try Data("image".utf8).write(to: imagePath)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.messagesDbPath = db.path
        try runSQLite(db, """
        INSERT INTO handle (ROWID, id, service)
        VALUES (1, '+15206099095', 'iMessage');
        INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, service, handle_id)
        VALUES (60, 'inbound-image-guid', '', 0, 0, 0, 'iMessage', 1);
        INSERT INTO attachment (ROWID, transfer_name, filename, mime_type, uti, transfer_state)
        VALUES (15, 'inbound-db-image.png', '\(imagePath.path.replacingOccurrences(of: "'", with: "''"))', 'image/png', 'public.png', 5);
        INSERT INTO message_attachment_join (message_id, attachment_id)
        VALUES (60, 15);
        """)

        let ref = try await latestTrustedInboundImageMediaRef(config: config, recipient: "+1-520-609-9095", service: "iMessage")

        try expect(ref?.rowId == 60, "inbound image DB recovery finds latest trusted image row")
        try expect(ref?.handleId == "+1-520-609-9095", "inbound image DB recovery stores requested recipient identity")
        try expect(ref?.path == imagePath.path, "inbound image DB recovery expands local path")
        let smoke = try buildInboundImageSmokeRequest(recipient: "+1-520-609-9095", service: "iMessage", recentMediaRefs: [ref!])
        try expect(smoke.request.attachments.first?.absolutePath == imagePath.path, "recovered inbound image feeds smoke request")
    }

    private static func testDiagnosticMentionOfDailyBriefingDoesNotCreateAutomation() throws {
        let text = "I'm confused why sometimes computer use works and sometimes it doesn't, also in your last daily morning briefing X wasn't able to be granted, even though we've granted it before - can you look into this?"
        try expect(!promptLooksLikeCodexAutomationRequest(text), "daily briefing diagnostics are not automation requests")
        try expect(!shouldCreateCodexAutomation(from: text), "daily briefing diagnostics do not create automations")
    }

    private static func testAutomationCreationClassifierMatrix() throws {
        let positives = [
            "Create a new automation every morning at 7am that sends a local news and weather digest.",
            "Set up a reminder to ping me tomorrow at 9am.",
            "Schedule a recurring task that checks the bridge status every Friday.",
            "Remind me next week to review the Messages bridge hardening matrix.",
            "Monitor the Codex changelog daily and tell me if app-server changes ship.",
            "Watch this repo weekly and send me a summary.",
            "Check back in two hours and ask me whether the smoke tests passed.",
            "Follow up with me tomorrow morning about this rollout."
        ]
        for text in positives {
            try expect(promptLooksLikeCodexAutomationRequest(text), "automation classifier should route creation-like prompt: \(text)")
            try expect(shouldCreateCodexAutomation(from: text), "automation classifier should create for: \(text)")
        }

        let negatives = [
            "Can you check whether the Morning News automation is running?",
            "Show me my automations and their routes.",
            "List automations that are bridged to Messages.",
            "Why did the automation fail last night?",
            "Please inspect automation.toml for route mismatch issues.",
            "Can you use the browser to check the WWDC schedule?",
            "What is on my schedule today?",
            "Debug the automation delivery evidence without creating anything.",
            "Remove automation Bridge Smoke Test 123."
        ]
        for text in negatives {
            try expect(!shouldCreateCodexAutomation(from: text), "automation classifier should not create for: \(text)")
        }
    }

    private static func testCodexAutomationCreationWritesAppAutomationToml() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.codex.model = "gpt-test"
        config.codex.reasoningEffort = "low"
        let batch = PendingBatch(
            handleId: "+1",
            service: "iMessage",
            startedAt: "2026-05-12T00:00:00.000Z",
            deadlineAt: "2026-05-12T00:00:01.000Z",
            items: [
                MessageItem(rowId: 3, guid: "automation", text: "Can we create a new automation? Every morning at 7am, send a small morning digest with notable local news and weather.", handleId: "+1", service: "iMessage", receivedAt: "2026-05-12T00:00:00.000Z", attachments: [])
            ]
        )

        let created = try createCodexAutomationIfRequested(
            batch: batch,
            config: config,
            paths: paths,
            now: Date(timeIntervalSince1970: 1_778_640_000),
            spec: CodexAutomationSpec(
                name: "Morning News and Weather Digest",
                prompt: "Create a concise morning digest with notable local news and weather.",
                rrule: "FREQ=DAILY;BYHOUR=7;BYMINUTE=0;BYSECOND=0",
                model: "gpt-5.2",
                reasoningEffort: "medium",
                executionEnvironment: "local",
                cwds: ["/Users/moss/Developer/Codex Misc"]
            )
        )

        try expect(created?.id == "morning-news-and-weather-digest", "morning digest automation id")
        try expect(created?.rrule == "FREQ=DAILY;BYHOUR=7;BYMINUTE=0;BYSECOND=0", "morning digest automation schedule")
        let tomlPath = try expectPath(created?.path)
        let toml = try String(contentsOfFile: tomlPath, encoding: .utf8)
        try expect(toml.contains(#"kind = "cron""#), "automation toml kind")
        try expect(toml.contains(#"name = "Morning News and Weather Digest""#), "automation toml name")
        try expect(toml.contains(#"status = "ACTIVE""#), "automation toml active")
        try expect(toml.contains(#"model = "gpt-5.2""#), "automation toml model")
        try expect(toml.contains(#"execution_environment = "local""#), "automation toml local execution")
        try expect(toml.contains(#"cwds = ["/Users/moss/Developer/Codex Misc"]"#), "automation toml cwd comes from interpreted spec")
        try expect(!toml.contains("Can we create a new automation?"), "interpreted automation prompt does not duplicate raw request")
    }

    private static func testCodexAutomationSmokeCreatesRouteAndStatus() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.codex.model = "gpt-test"
        config.codex.reasoningEffort = "low"
        try stores.config.save(config)

        let result = try createCodexAutomationSmoke(
            recipient: "+1",
            service: "iMessage",
            config: config,
            paths: paths,
            stores: stores,
            now: Date(timeIntervalSince1970: 1_778_640_000),
            marker: "CODEXMSGCTL_SMOKE_AUTOMATION_TEST"
        )

        try expect(result.marker == "CODEXMSGCTL_SMOKE_AUTOMATION_TEST", "automation smoke marker is preserved")
        try expect(result.automation.name == "Bridge Smoke Test ION_TEST", "automation smoke name uses marker suffix")
        let toml = try String(contentsOfFile: result.automation.path, encoding: .utf8)
        try expect(toml.contains("CODEXMSGCTL_SMOKE_AUTOMATION_TEST"), "automation smoke prompt contains marker")
        try expect(toml.contains(#"status = "INACTIVE""#), "automation smoke writes inactive automation")
        try expect(toml.contains(#"rrule = "FREQ=YEARLY;BYMONTH=12;BYMONTHDAY=31;BYHOUR=23;BYMINUTE=59;BYSECOND=0""#), "automation smoke uses harmless far-future schedule")
        let state = try stores.state.load()
        try expect(state.automationRoutes?.contains(where: { $0.automationId == result.automation.id && $0.recipient == "+1" }) == true, "automation smoke route persisted")
        try expect(state.automationCreationStatus?.automationId == result.automation.id, "automation smoke creation status automation id")
        try expect(state.automationCreationStatus?.phase == "confirmed", "automation smoke creation status confirmed")
    }

    private static func testActiveBridgeSmokeAutomationDiagnostics() throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        try writeAutomationToml(
            id: "bridge-smoke-test-active",
            name: "Bridge Smoke Test Active",
            status: "ACTIVE",
            paths: paths
        )
        try writeAutomationToml(
            id: "bridge-smoke-test-inactive",
            name: "Bridge Smoke Test Inactive",
            status: "INACTIVE",
            paths: paths
        )
        try writeAutomationToml(
            id: "ordinary-active",
            name: "Ordinary Active",
            status: "ACTIVE",
            paths: paths
        )

        let summaries = activeBridgeSmokeAutomations(in: paths.codexAutomationsDir)
        try expect(summaries.map(\.id) == ["bridge-smoke-test-active"], "only active bridge smoke automations are reported")
        let check = bridgeSmokeAutomationDiagnosticCheck(paths: paths)
        try expect(check.ok, "active bridge smoke automation diagnostic is informational")
        try expect(check.detail.contains("bridge-smoke-test-active"), "active bridge smoke automation diagnostic names active artifact")
        try expect(!check.detail.contains("bridge-smoke-test-inactive"), "active bridge smoke automation diagnostic ignores inactive artifact")

        let dryRun = try deactivateActiveBridgeSmokeAutomations(in: paths.codexAutomationsDir, dryRun: true)
        try expect(dryRun.targets.map(\.id) == ["bridge-smoke-test-active"], "dry run targets active bridge smoke automations")
        try expect(dryRun.changedPaths.isEmpty, "dry run does not change files")
        var activeToml = try String(contentsOf: paths.codexAutomationsDir.appendingPathComponent("bridge-smoke-test-active/automation.toml"), encoding: .utf8)
        try expect(activeToml.contains(#"status = "ACTIVE""#), "dry run preserves active automation status")

        let cleanup = try deactivateActiveBridgeSmokeAutomations(in: paths.codexAutomationsDir, dryRun: false)
        try expect(cleanup.targets.map(\.id) == ["bridge-smoke-test-active"], "cleanup targets active bridge smoke automations")
        try expect(cleanup.changedPaths.count == 1, "cleanup changes active smoke automation file")
        activeToml = try String(contentsOf: paths.codexAutomationsDir.appendingPathComponent("bridge-smoke-test-active/automation.toml"), encoding: .utf8)
        try expect(activeToml.contains(#"status = "INACTIVE""#), "cleanup marks active smoke automation inactive")
        try expect(activeBridgeSmokeAutomations(in: paths.codexAutomationsDir).isEmpty, "cleanup clears active smoke automation diagnostics")
    }

}
}
