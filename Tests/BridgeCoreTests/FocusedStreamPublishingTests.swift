@testable import BridgeCore
import Foundation
import Testing

extension BridgeCoreFocusedTests {
@Suite("Stream publishing")
struct FocusedStreamPublishingTests {
    @Test
    static func focusedChecks() async throws {
        try testStreamPublishInvocationUsesAbsoluteNPMAndPathParent()
        try await testStreamPublisherProcessDrainsLargeStdoutAndStderr()
        try testStreamPublishCrosspostSummaryFormatsAllTargetsOK()
        try testStreamPublishCrosspostSummaryFormatsFailedTarget()
        try testStreamPublishCrosspostSummaryFormatsSkippedTarget()
        try await testStreamPublishMarkerRunsWebsiteWrapperAndRepliesWithResult()
        try await testStreamPublishReplyIncludesCrosspostSummaryAfterCommit()
        try await testStreamPublishDuplicateGuidDoesNotRepublish()
        try await testStreamPublishJobsRunSingleFlight()
        try await testStreamPublishFailureRepliesAndMarksLedgerFailed()
        try await testStreamPublishPushFailureReplyPrioritizesCredentialError()
        try await testStreamPublishNPMResolutionFailureRepliesAndMarksLedgerFailed()
        try await testStreamPublishWaitsForStableMediaAndIncludesIt()
        try await testStreamPublishUnsupportedMediaFailsWithoutWrapper()
        try await testDoubleFerrisWaitsForNextTrustedMediaAndPublishesCombinedEvent()
        try await testDoubleFerrisTimesOutWaitingForMedia()
        try await testDoubleFerrisUnsupportedNextMediaFailsWithoutWrapper()
    }

    private static func testStreamPublishInvocationUsesAbsoluteNPMAndPathParent() throws {
        let npmPath = "/Users/moss/.nvm/versions/node/v25.8.2/bin/npm"
        let invocation = streamPublishInvocation(eventJsonPath: "/tmp/event.json", resultJsonPath: "/tmp/result.json", npmPath: npmPath)

        try expect(invocation.cwd == "/Users/moss/Developer/urcad.es", "stream publish wrapper cwd is website repo")
        try expect(invocation.executable == "/usr/bin/env", "stream publish wrapper uses env executable")
        try expect(invocation.arguments == [
            "PATH=/Users/moss/.nvm/versions/node/v25.8.2/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            npmPath, "run", "publish:stream:run", "--",
            "--event", "/tmp/event.json",
            "--result-json", "/tmp/result.json"
        ], "stream publish invocation uses absolute npm and PATH with npm parent first")
    }

    private static func testStreamPublisherProcessDrainsLargeStdoutAndStderr() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let script = paths.tmpDir.appendingPathComponent("noisy-stream-publisher.py")
        let payloadSize = 2 * 1024 * 1024
        let scriptText = """
        import signal
        import sys

        def fail_fast(signum, frame):
            sys.exit(86)

        signal.signal(signal.SIGALRM, fail_fast)
        signal.alarm(2)
        sys.stdout.write("O" * \(payloadSize))
        sys.stdout.flush()
        sys.stderr.write("E" * \(payloadSize))
        sys.stderr.flush()
        signal.alarm(0)
        """
        try Data(scriptText.utf8).write(to: script)
        let invocation = StreamPublishInvocation(
            cwd: paths.tmpDir.path,
            executable: "/usr/bin/python3",
            arguments: [script.path],
            eventJsonPath: paths.tmpDir.appendingPathComponent("event.json").path,
            resultJsonPath: paths.tmpDir.appendingPathComponent("result.json").path
        )

        let result = await runStreamPublisherProcess(invocation)

        try expect(result.exitCode == 0, "noisy stream publisher exits successfully")
        try expect(result.stdout.count == payloadSize, "captures full stdout without pipe backpressure")
        try expect(result.stderr.count == payloadSize, "captures full stderr without pipe backpressure")
    }

    private static func testStreamPublishCrosspostSummaryFormatsAllTargetsOK() throws {
        let summary = try parseStreamPublishResultForTest("""
        {
          "ok": true,
          "phase": "complete",
          "publicUrl": "https://urcad.es/writing/all-ok",
          "commit": "abcdef1234567890",
          "crossposts": {
            "attempted": true,
            "bluesky": { "ok": true, "skipped": false, "error": null },
            "arena": { "ok": true, "skipped": false, "error": null },
            "gotosocial": { "ok": true, "skipped": false, "error": null }
          }
        }
        """)

        try expect(summary.crosspostSummary == "Cross-posts: Bluesky ok, Are.na ok, GoToSocial ok", "all-ok crossposts are summarized compactly")
    }

    private static func testStreamPublishCrosspostSummaryFormatsFailedTarget() throws {
        let summary = try parseStreamPublishResultForTest("""
        {
          "ok": true,
          "phase": "complete",
          "publicUrl": "https://urcad.es/writing/one-failed",
          "commit": "abcdef1234567890",
          "crossposts": {
            "attempted": true,
            "bluesky": { "ok": true, "skipped": false, "error": null },
            "arena": { "ok": true, "skipped": false, "error": null },
            "gotosocial": { "ok": false, "skipped": false, "error": "status 401: unauthorized" }
          }
        }
        """)

        try expect(summary.crosspostSummary == "Cross-posts: Bluesky ok, Are.na ok, GoToSocial failed (401)", "failed crosspost includes status code without raw error text")
    }

    private static func testStreamPublishCrosspostSummaryFormatsSkippedTarget() throws {
        let summary = try parseStreamPublishResultForTest("""
        {
          "ok": true,
          "phase": "complete",
          "publicUrl": "https://urcad.es/writing/skipped",
          "commit": "abcdef1234567890",
          "crossposts": {
            "attempted": true,
            "bluesky": { "ok": false, "skipped": true, "error": "not configured" },
            "arena": { "ok": true, "skipped": false, "error": null },
            "gotosocial": { "ok": true, "skipped": false, "error": null }
          }
        }
        """)

        try expect(summary.crosspostSummary == "Cross-posts: Bluesky skipped, Are.na ok, GoToSocial ok", "skipped crosspost target is summarized without raw reason")
    }

    private static func testStreamPublishMarkerRunsWebsiteWrapperAndRepliesWithResult() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.activeJobAckEnabled = false
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 10, guid: "imsg-guid/with space", text: "🎡 battery 1%", handleId: "+15551234567", service: "iMessage", receivedAt: "2026-05-30T12:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let backend = CapturingCodexBackend(response: "should not run")
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://urcad.es/writing/battery-1", commitHash: "abcdef1234567890"))
        let npmPath = "/Users/moss/.nvm/versions/node/v25.8.2/bin/npm"
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            streamPublisher: publisher.run,
            resolveStreamPublisherNPM: { .success(npmPath) }
        )

        try await service.initialize()
        try await service.tick()

        let invocations = await publisher.invocationsSnapshot()
        try expect(invocations.count == 1, "stream publish marker invokes website wrapper once")
        let invocation = try unwrap(invocations.first, "missing stream publisher invocation")
        try expect(invocation.cwd == "/Users/moss/Developer/urcad.es", "stream publish wrapper cwd is website repo")
        try expect(invocation.executable == "/usr/bin/env", "stream publish wrapper uses env executable")
        try expect(invocation.arguments == [
            "PATH=/Users/moss/.nvm/versions/node/v25.8.2/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            npmPath, "run", "publish:stream:run", "--",
            "--event", invocation.eventJsonPath,
            "--result-json", invocation.resultJsonPath
        ], "stream publish wrapper args use absolute npm and exact wrapper arguments")
        try expect(invocation.eventJsonPath.hasPrefix(paths.tmpDir.appendingPathComponent("stream-events").path), "event JSON is under bridge tmp stream-events")
        try expect(invocation.resultJsonPath.hasPrefix(paths.tmpDir.appendingPathComponent("stream-events").path), "result JSON is under bridge tmp stream-events")
        try expect(URL(fileURLWithPath: invocation.eventJsonPath).lastPathComponent.hasSuffix(".json"), "event JSON has json extension")
        try expect(!URL(fileURLWithPath: invocation.eventJsonPath).lastPathComponent.hasSuffix(".event.json"), "event JSON path uses the bridge contract filename shape")
        try expect(!invocation.eventJsonPath.hasPrefix("/Users/moss/Developer/urcad.es"), "event JSON is outside website repo")
        try expect(!invocation.resultJsonPath.hasPrefix("/Users/moss/Developer/urcad.es"), "result JSON is outside website repo")

        let event = try readJsonObject(invocation.eventJsonPath)
        try expect(event["id"] as? String == "imsg-guid/with space", "event id preserves message guid")
        try expect(event["source"] as? String == "imessage", "event source is imessage")
        try expect(event["sender"] as? String == "+15551234567", "event sender preserves trusted sender")
        try expect(event["receivedAt"] as? String == "2026-05-30T12:00:00.000Z", "event receivedAt is message timestamp")
        try expect(event["text"] as? String == "🎡 battery 1%", "event text preserves raw marker")
        try expect((event["media"] as? [[String: Any]])?.isEmpty == true, "text-only stream event has empty media")

        let replies = await sink.repliesSnapshot()
        try expect(replies.map(\.text).contains("Published: https://urcad.es/writing/battery-1\nCommit: abcdef1"), "success reply includes URL and short commit")
        try expect(replies.map(\.text).contains { !$0.contains("Cross-posts:") }, "missing crossposts preserves current success reply")
        let request = await backend.requestSnapshot()
        try expect(request == nil, "stream publish message does not enter normal Codex prompt queue")
        let record = try unwrap(try stores.state.load().streamPublishLedger?["imsg-guid/with space"], "missing stream publish ledger record")
        try expect(record.status == "succeeded", "stream publish ledger is succeeded")
        try expect(record.publicUrl == "https://urcad.es/writing/battery-1", "stream publish ledger records public URL")
        try expect(record.commitHash == "abcdef1234567890", "stream publish ledger records commit hash")
    }

    private static func testStreamPublishReplyIncludesCrosspostSummaryAfterCommit() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 15, guid: "crosspost-guid", text: "🎡 crosspost me", handleId: "+1", service: "iMessage", receivedAt: "2026-05-31T12:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let crossposts = """
        {
          "attempted": true,
          "bluesky": { "ok": true, "skipped": false, "error": null },
          "arena": { "ok": true, "skipped": false, "error": null },
          "gotosocial": { "ok": true, "skipped": false, "error": null }
        }
        """
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://urcad.es/writing/crosspost", commitHash: "123456789abcdef", crosspostsJson: crossposts))
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in sink }, makeCodex: { _ in CapturingCodexBackend(response: "unused") }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") })

        try await service.initialize()
        try await service.tick()

        let replies = await sink.repliesSnapshot()
        try expect(replies.map(\.text).contains("Published: https://urcad.es/writing/crosspost\nCommit: 1234567\nCross-posts: Bluesky ok, Are.na ok, GoToSocial ok"), "success reply appends crosspost summary after commit")
    }

    private static func testStreamPublishDuplicateGuidDoesNotRepublish() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        var state = defaultBridgeState()
        state.streamPublishLedger = [
            "dup-guid": StreamPublishRecord(
                rowId: 7,
                guid: "dup-guid",
                receivedAt: "2026-05-30T12:00:00.000Z",
                rawTextHash: "hash",
                attachmentIds: [],
                eventJsonPath: "/tmp/event.json",
                resultJsonPath: "/tmp/result.json",
                status: "succeeded",
                startedAt: "2026-05-30T12:00:00.000Z",
                finishedAt: "2026-05-30T12:01:00.000Z",
                exitCode: 0,
                stdoutTail: nil,
                stderrTail: nil,
                publicUrl: "https://urcad.es/writing/already",
                commitHash: "abcdef1",
                failureReason: nil
            )
        ]
        try stores.state.save(state)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 8, guid: "dup-guid", text: "🎡 duplicate", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T12:02:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://example.invalid/new", commitHash: "1111111"))
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in sink }, makeCodex: { _ in CapturingCodexBackend(response: "unused") }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") })

        try await service.initialize()
        try await service.tick()

        let invocations = await publisher.invocationsSnapshot()
        let savedState = try stores.state.load()
        try expect(invocations.isEmpty, "duplicate stream publish guid does not invoke wrapper")
        try expect(savedState.lastProcessedRowId == 8, "duplicate stream publish still advances cursor")
    }

    private static func testStreamPublishJobsRunSingleFlight() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "single-1", text: "🎡 first", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T12:00:00.000Z", attachments: []),
            MessageItem(rowId: 2, guid: "single-2", text: "🎡 second", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T12:00:01.000Z", attachments: [])
        ])
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://urcad.es/writing/single", commitHash: "2222222"), delayNanoseconds: 100_000_000)
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in CapturingReplySink() }, makeCodex: { _ in CapturingCodexBackend(response: "unused") }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") })

        try await service.initialize()
        try await service.tick()

        let maxConcurrent = await publisher.maxConcurrentSnapshot()
        let invocationCount = await publisher.invocationsSnapshot().count
        try expect(maxConcurrent == 1, "stream publish wrapper runs single-flight")
        try expect(invocationCount == 2, "both stream publish jobs run sequentially")
    }

    private static func testStreamPublishFailureRepliesAndMarksLedgerFailed() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 11, guid: "fail-guid", text: "🎡 fail me", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T12:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let publisher = CapturingStreamPublisher(mode: .failure(phase: "deploy", error: "CF_API_TOKEN=super-secret-token failed", stderr: "Authorization: Bearer secret-value"))
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in sink }, makeCodex: { _ in CapturingCodexBackend(response: "unused") }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") })

        try await service.initialize()
        try await service.tick()

        let replies = await sink.repliesSnapshot()
        try expect(replies.last?.text.contains("Publish failed during deploy:") == true, "failure reply includes failing phase")
        try expect(replies.last?.text.contains("super-secret-token") == false, "failure reply redacts token values")
        try expect(replies.last?.text.contains("secret-value") == false, "failure reply redacts bearer token values")
        let record = try unwrap(try stores.state.load().streamPublishLedger?["fail-guid"], "missing failed stream publish record")
        try expect(record.status == "failed", "failed stream publish updates ledger status")
        try expect(record.exitCode == 1, "failed stream publish records exit code")
        try expect(record.failureReason?.contains("deploy") == true, "failed stream publish records phase")
    }

    private static func testStreamPublishPushFailureReplyPrioritizesCredentialError() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 12, guid: "push-fail-guid", text: "🎡 fail push", handleId: "+1", service: "iMessage", receivedAt: "2026-08-25T11:01:59.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let astroProgress = String(repeating: "11:01:59   ▶ /_astro/7_UxcUF.webp (revalidated cache entry) (1151/1151)\n", count: 80)
        let credentialError = """
        git: credential-osxkeychain died of signal 9
        CSSMERR_CSP_OPERATION_AUTH_DENIED
        fatal: could not read Username for 'https://github.com': terminal prompts disabled
        API_TOKEN=bridge-secret
        """
        let publisher = CapturingStreamPublisher(mode: .noisyFailure(
            phase: "push",
            error: "Push failed.",
            stdout: astroProgress,
            stderr: credentialError
        ))
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in sink }, makeCodex: { _ in CapturingCodexBackend(response: "unused") }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") })

        try await service.initialize()
        try await service.tick()

        let reply = try unwrap(await sink.repliesSnapshot().last?.text, "missing push failure reply")
        try expect(reply.contains("Publish failed during push: Push failed."), "failure reply keeps the structured push error")
        try expect(reply.contains("CSSMERR_CSP_OPERATION_AUTH_DENIED"), "failure reply keeps the actionable credential error")
        try expect(reply.contains("could not read Username"), "failure reply keeps the actionable Git failure")
        try expect(!reply.contains("/_astro/"), "failure reply omits routine Astro progress")
        try expect(!reply.contains("bridge-secret"), "failure reply redacts token values")
        try expect(reply.count <= 1_200, "failure reply fits one configured Messages chunk")
    }

    private static func testStreamPublishNPMResolutionFailureRepliesAndMarksLedgerFailed() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 14, guid: "npm-missing-guid", text: "🎡 missing npm", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T12:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://example.invalid/should-not-run", commitHash: "5555555"))
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in CapturingCodexBackend(response: "unused") },
            streamPublisher: publisher.run,
            resolveStreamPublisherNPM: { .failure("npm not found from /bin/zsh -lc 'command -v npm'") }
        )

        try await service.initialize()
        try await service.tick()

        let invocations = await publisher.invocationsSnapshot()
        let replies = await sink.repliesSnapshot()
        try expect(invocations.isEmpty, "missing npm does not invoke wrapper")
        try expect(replies.last?.text.contains("Publish failed during wrapper:") == true, "missing npm replies with wrapper phase")
        try expect(replies.last?.text.contains("npm not found") == true, "missing npm reply is clear")
        let record = try unwrap(try stores.state.load().streamPublishLedger?["npm-missing-guid"], "missing npm failure ledger record")
        try expect(record.status == "failed", "missing npm marks ledger failed")
        try expect(record.failureReason?.contains("wrapper") == true, "missing npm records wrapper failure phase")
        try expect(record.failureReason?.contains("npm not found") == true, "missing npm records clear failure reason")
    }

    private static func testStreamPublishWaitsForStableMediaAndIncludesIt() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let image = paths.tmpDir.appendingPathComponent("photo.jpg")
        try Data("image bytes".utf8).write(to: image)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 12, guid: "media-guid", text: "🎡 image post", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T12:00:00.000Z", attachments: [
                AttachmentRef(attachmentId: 44, transferName: "photo.jpg", mimeType: "image/jpeg", uti: nil, absolutePath: image.path, kind: "image", exists: true)
            ])
        ])
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://urcad.es/writing/media", commitHash: "3333333"))
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in CapturingReplySink() }, makeCodex: { _ in CapturingCodexBackend(response: "unused") }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") })

        try await service.initialize()
        try await service.tick()

        let invocations = await publisher.invocationsSnapshot()
        let invocation = try unwrap(invocations.first, "missing media stream invocation")
        let event = try readJsonObject(invocation.eventJsonPath)
        let media = try unwrap(event["media"] as? [[String: Any]], "missing media array")
        let firstMedia = try unwrap(media.first, "missing first media item")
        try expect(media.count == 1, "stream event includes ready media")
        try expect(firstMedia["path"] as? String == image.path, "stream media path is absolute")
        try expect(firstMedia["mimeType"] as? String == "image/jpeg", "stream media preserves mime type")
        try expect(firstMedia["alt"] as? String == "", "stream media alt defaults empty")
        let record = try unwrap(try stores.state.load().streamPublishLedger?["media-guid"], "missing media ledger record")
        try expect(record.status == "succeeded", "media stream publish succeeds after readiness")
    }

    private static func testStreamPublishUnsupportedMediaFailsWithoutWrapper() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let pdf = paths.tmpDir.appendingPathComponent("paper.pdf")
        try Data("%PDF".utf8).write(to: pdf)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 13, guid: "unsupported-guid", text: "🎡 pdf post", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T12:00:00.000Z", attachments: [
                AttachmentRef(attachmentId: 45, transferName: "paper.pdf", mimeType: "application/pdf", uti: nil, absolutePath: pdf.path, kind: "pdf", exists: true)
            ])
        ])
        let sink = CapturingReplySink()
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://example.invalid/should-not-run", commitHash: "4444444"))
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in sink }, makeCodex: { _ in CapturingCodexBackend(response: "unused") }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") })

        try await service.initialize()
        try await service.tick()

        let invocations = await publisher.invocationsSnapshot()
        let replies = await sink.repliesSnapshot()
        try expect(invocations.isEmpty, "unsupported media does not invoke wrapper")
        try expect(replies.last?.text.contains("Publish failed during media:") == true, "unsupported media failure replies")
        let record = try unwrap(try stores.state.load().streamPublishLedger?["unsupported-guid"], "missing unsupported media ledger record")
        try expect(record.status == "failed", "unsupported media marks ledger failed")
        try expect(record.failureReason?.contains("Unsupported attachment") == true, "unsupported media records clear failure")
    }

    private static func testDoubleFerrisWaitsForNextTrustedMediaAndPublishesCombinedEvent() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let image = paths.tmpDir.appendingPathComponent("physical-memory.jpg")
        try Data("image bytes".utf8).write(to: image)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 20, guid: "text-guid", text: "🎡🎡 physical memory", handleId: "+15551234567", service: "iMessage", receivedAt: "2026-05-30T21:39:00.000Z", attachments: []),
            MessageItem(rowId: 21, guid: "media-guid", text: "", handleId: "+15551234567", service: "iMessage", receivedAt: "2026-05-30T21:40:00.000Z", attachments: [
                AttachmentRef(attachmentId: 99, transferName: "physical-memory.jpg", mimeType: "image/jpeg", uti: nil, absolutePath: image.path, kind: "image", exists: true)
            ])
        ])
        let sink = CapturingReplySink()
        let backend = CapturingCodexBackend(response: "should not run")
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://urcad.es/writing/260530/", commitHash: "9999999abcdef"))
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in sink }, makeCodex: { _ in backend }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") })

        try await service.initialize()
        try await service.tick()

        let replies = await sink.repliesSnapshot()
        try expect(replies.map(\.text).contains("Waiting for media for: physical memory"), "double ferris replies that it is waiting for media")
        try expect(replies.map(\.text).contains("Published: https://urcad.es/writing/260530/\nCommit: 9999999"), "double ferris success reply includes URL and short commit")
        let request = await backend.requestSnapshot()
        try expect(request == nil, "double ferris messages do not enter normal Codex prompt queue")
        let invocations = await publisher.invocationsSnapshot()
        try expect(invocations.count == 1, "double ferris invokes website wrapper once after media arrives")
        let invocation = try unwrap(invocations.first, "missing double ferris stream invocation")
        let event = try readJsonObject(invocation.eventJsonPath)
        try expect(event["id"] as? String == "text-guid+media-guid+99", "double ferris event id derives from text guid, media guid, and attachment id")
        try expect(event["source"] as? String == "imessage", "double ferris event source is imessage")
        try expect(event["sender"] as? String == "+15551234567", "double ferris event sender comes from original trusted sender")
        try expect(event["receivedAt"] as? String == "2026-05-30T21:39:00.000Z", "double ferris event receivedAt comes from original text")
        try expect(event["text"] as? String == "🎡🎡 physical memory", "double ferris event preserves original raw text")
        let media = try unwrap(event["media"] as? [[String: Any]], "missing double ferris media array")
        let firstMedia = try unwrap(media.first, "missing double ferris media item")
        try expect(media.count == 1, "double ferris event includes one media item")
        try expect(firstMedia["path"] as? String == image.path, "double ferris media path is absolute")
        try expect(firstMedia["mimeType"] as? String == "image/jpeg", "double ferris media preserves MIME type")
        try expect(firstMedia["alt"] as? String == "", "double ferris media alt defaults empty")
        let record = try unwrap(try stores.state.load().streamPublishLedger?["text-guid"], "missing double ferris text ledger record")
        try expect(record.status == "succeeded", "double ferris ledger under text guid succeeds")
        try expect(record.attachmentIds == [99], "double ferris ledger records consumed attachment id")
        try expect(record.eventJsonPath == invocation.eventJsonPath, "double ferris ledger records combined event path")
    }

    private static func testDoubleFerrisTimesOutWaitingForMedia() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 30, guid: "timeout-text-guid", text: "🎡🎡 no media", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T22:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://example.invalid/should-not-run", commitHash: "0000000"))
        var currentDate = Date(timeIntervalSince1970: 100)
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in sink }, makeCodex: { _ in CapturingCodexBackend(response: "unused") }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") }, now: { currentDate })

        try await service.initialize()
        try await service.tick()
        currentDate = Date(timeIntervalSince1970: 701)
        try await service.tick()

        let invocations = await publisher.invocationsSnapshot()
        try expect(invocations.isEmpty, "double ferris timeout does not invoke wrapper")
        let replies = await sink.repliesSnapshot()
        try expect(replies.map(\.text).contains("Waiting for media for: no media"), "double ferris timeout starts with waiting reply")
        try expect(replies.last?.text.contains("Timed out waiting for media for: no media") == true, "double ferris timeout replies clearly")
        let record = try unwrap(try stores.state.load().streamPublishLedger?["timeout-text-guid"], "missing timed out double ferris ledger record")
        try expect(record.status == "failed", "double ferris timeout marks ledger failed")
        try expect(record.failureReason?.contains("Timed out waiting for media") == true, "double ferris timeout records clear failure")
    }

    private static func testDoubleFerrisUnsupportedNextMediaFailsWithoutWrapper() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        let pdf = paths.tmpDir.appendingPathComponent("physical-memory.pdf")
        try Data("%PDF".utf8).write(to: pdf)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 40, guid: "unsupported-text-guid", text: "🎡🎡 physical memory", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T23:00:00.000Z", attachments: []),
            MessageItem(rowId: 41, guid: "unsupported-media-guid", text: "", handleId: "+1", service: "iMessage", receivedAt: "2026-05-30T23:01:00.000Z", attachments: [
                AttachmentRef(attachmentId: 101, transferName: "physical-memory.pdf", mimeType: "application/pdf", uti: nil, absolutePath: pdf.path, kind: "pdf", exists: true)
            ])
        ])
        let sink = CapturingReplySink()
        let publisher = CapturingStreamPublisher(mode: .success(publicUrl: "https://example.invalid/should-not-run", commitHash: "0000000"))
        let service = BridgeService(paths: paths, stores: stores, makeSource: { _ in source }, makeReplySink: { _ in sink }, makeCodex: { _ in CapturingCodexBackend(response: "unused") }, streamPublisher: publisher.run, resolveStreamPublisherNPM: { .success("/Users/moss/.nvm/versions/node/v25.8.2/bin/npm") })

        try await service.initialize()
        try await service.tick()

        let invocations = await publisher.invocationsSnapshot()
        try expect(invocations.isEmpty, "double ferris unsupported media does not invoke wrapper")
        let replies = await sink.repliesSnapshot()
        try expect(replies.map(\.text).contains("Waiting for media for: physical memory"), "double ferris unsupported media starts with waiting reply")
        try expect(replies.last?.text.contains("Publish failed during media:") == true, "double ferris unsupported media replies clearly")
        try expect(replies.last?.text.contains("Unsupported attachment") == true, "double ferris unsupported media names unsupported attachment")
        let record = try unwrap(try stores.state.load().streamPublishLedger?["unsupported-text-guid"], "missing unsupported double ferris ledger record")
        try expect(record.status == "failed", "double ferris unsupported media marks ledger failed")
        try expect(record.attachmentIds == [101], "double ferris unsupported media records consumed attachment id")
        try expect(record.failureReason?.contains("Unsupported attachment") == true, "double ferris unsupported media records clear failure")
    }

}
}
