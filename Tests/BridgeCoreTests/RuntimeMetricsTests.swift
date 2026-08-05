@testable import BridgeCore
import Foundation
import Testing

@Suite("Runtime metrics", .serialized)
struct RuntimeMetricsTests {
    @Test
    func recordsEveryAggregateFamilyAndDurationMaximum() throws {
        let clock = TestMetricsClock(Date(timeIntervalSince1970: 1_700_000_000))
        let recorder = RuntimeMetricsRecorder(
            role: .helper,
            snapshotDirectory: temporaryMetricsDirectory(),
            processIdentifier: 41,
            now: clock.now
        )

        recorder.recordTick(meaningful: false, durationNanoseconds: 11)
        recorder.recordTick(meaningful: true, durationNanoseconds: 29)
        recorder.recordAutomationScan(filesEnumerated: 7, filesOpened: 3, rolloutBytesRead: 901)
        recorder.recordStateSaveAttempt()
        recorder.recordStateWrite()
        recorder.recordStateSaveSkippedUnchanged()
        recorder.recordProcessLaunch()
        recorder.recordProcessTimeout()
        recorder.recordProcessOutput(stdoutBytes: 13, stderrBytes: 17)
        recorder.recordSQLiteQuery(mode: .cli)
        recorder.recordSQLiteQuery(mode: .native)
        recorder.recordBrokerScan(nodesVisited: 19, receivedEvents: 2, statusWriteAttempts: 3, statusWrites: 1)
        recorder.recordTemporaryFileCreated(bytes: 100)
        recorder.recordTemporaryFileCreated(bytes: 40)
        recorder.recordTemporaryFileRemoved(bytes: 100)

        let metrics = recorder.snapshot().metrics
        #expect(metrics.tickCount == 2)
        #expect(metrics.meaningfulTickCount == 1)
        #expect(metrics.cumulativeTickDurationNanoseconds == 40)
        #expect(metrics.maximumTickDurationNanoseconds == 29)
        #expect(metrics.automationScanCount == 1)
        #expect(metrics.automationFilesEnumerated == 7)
        #expect(metrics.automationFilesOpened == 3)
        #expect(metrics.automationRolloutBytesRead == 901)
        #expect(metrics.stateSaveAttempts == 1)
        #expect(metrics.stateWrites == 1)
        #expect(metrics.stateSkippedUnchangedWrites == 1)
        #expect(metrics.processLaunches == 1)
        #expect(metrics.processTimeouts == 1)
        #expect(metrics.processStdoutBytes == 13)
        #expect(metrics.processStderrBytes == 17)
        #expect(metrics.sqliteCLIQueries == 1)
        #expect(metrics.sqliteNativeQueries == 1)
        #expect(metrics.brokerScans == 1)
        #expect(metrics.brokerNodesVisited == 19)
        #expect(metrics.brokerReceivedEvents == 2)
        #expect(metrics.brokerStatusWriteAttempts == 3)
        #expect(metrics.brokerStatusWrites == 1)
        #expect(metrics.temporaryFilesCreated == 2)
        #expect(metrics.temporaryFilesRemoved == 1)
        #expect(metrics.temporaryFilesCurrent == 1)
        #expect(metrics.temporaryFileBytesCurrent == 40)
    }

    @Test
    func concurrentRecordingLosesNoCounts() {
        let recorder = RuntimeMetricsRecorder(
            role: .helper,
            snapshotDirectory: temporaryMetricsDirectory(),
            processIdentifier: 42
        )
        DispatchQueue.concurrentPerform(iterations: 2_000) { index in
            recorder.recordTick(meaningful: index.isMultiple(of: 2), durationNanoseconds: UInt64(index + 1))
            recorder.recordProcessLaunch()
        }
        let metrics = recorder.snapshot().metrics
        #expect(metrics.tickCount == 2_000)
        #expect(metrics.meaningfulTickCount == 1_000)
        #expect(metrics.processLaunches == 2_000)
        #expect(metrics.maximumTickDurationNanoseconds == 2_000)
        #expect(metrics.cumulativeTickDurationNanoseconds == 2_001_000)
    }

    @Test
    func snapshotsAreProcessScopedAndRateLimitedUntilForcedShutdownFlush() throws {
        let directory = temporaryMetricsDirectory()
        let clock = TestMetricsClock(Date(timeIntervalSince1970: 1_700_000_000))
        let writes = LockedValue<[URL]>([])
        let writer: RuntimeMetricsSnapshotWriter = { data, url in
            writes.withValue { $0.append(url) }
            try RuntimeMetricsRecorder.atomicSnapshotWriter(data, url)
        }
        let helper = RuntimeMetricsRecorder(
            role: .helper,
            snapshotDirectory: directory,
            processIdentifier: 100,
            now: clock.now,
            writer: writer
        )
        let broker = RuntimeMetricsRecorder(
            role: .broker,
            snapshotDirectory: directory,
            processIdentifier: 200,
            now: clock.now,
            writer: writer
        )

        helper.recordTick(meaningful: false, durationNanoseconds: 1)
        #expect(writes.value.isEmpty)
        clock.advance(seconds: 299)
        helper.recordTick(meaningful: false, durationNanoseconds: 1)
        #expect(writes.value.isEmpty)
        clock.advance(seconds: 1)
        helper.recordTick(meaningful: false, durationNanoseconds: 1)
        helper.flushIfDue()
        #expect(writes.value.count == 1)
        helper.recordTick(meaningful: false, durationNanoseconds: 1)
        #expect(writes.value.count == 1)

        broker.recordBrokerScan(nodesVisited: 1)
        broker.flushForCleanShutdown()
        helper.flushForCleanShutdown()
        #expect(writes.value.count == 3)
        #expect(Set(writes.value.map(\.lastPathComponent)) == ["helper-100.json", "broker-200.json"])

        let snapshots = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        #expect(snapshots.count == 2)
        let roles = try Set(snapshots.map { url in
            try JSONDecoder().decode(RuntimeMetricsSnapshot.self, from: Data(contentsOf: url)).processRole
        })
        #expect(roles == [.helper, .broker])
    }

    @Test
    func snapshotOutputIsAtomicRestrictiveAndPrivate() throws {
        let directory = temporaryMetricsDirectory()
        let recorder = RuntimeMetricsRecorder(
            role: .cli,
            snapshotDirectory: directory,
            processIdentifier: 300,
            processStartedAt: Date(timeIntervalSince1970: 1_600_000_000),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        recorder.recordAutomationScan(filesEnumerated: 1, filesOpened: 1, rolloutBytesRead: 20)
        recorder.recordProcessOutput(stdoutBytes: 8, stderrBytes: 9)
        recorder.flushForCleanShutdown()

        let url = directory.appendingPathComponent("cli-300.json")
        let data = try Data(contentsOf: url)
        let snapshot = try JSONDecoder().decode(RuntimeMetricsSnapshot.self, from: data)
        #expect(snapshot.schemaVersion == 1)
        #expect(snapshot.processRole == .cli)
        #expect(snapshot.processStartedAt == Date(timeIntervalSince1970: 1_600_000_000))
        #expect(snapshot.generatedAt == Date(timeIntervalSince1970: 1_700_000_000))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names == ["cli-300.json"])

        let encoded = String(decoding: data, as: UTF8.self)
        for sentinel in ["/Users/secret/private.jsonl", "SENSITIVE MESSAGE TEXT", "+15551234567", "--secret-argument"] {
            #expect(!encoded.contains(sentinel))
        }
        for forbiddenKey in ["path", "filename", "message", "sender", "recipient", "prompt", "arguments", "stdoutContent", "stderrContent"] {
            #expect(!encoded.lowercased().contains("\"\(forbiddenKey.lowercased())\""))
        }
    }

    @Test
    func writeFailuresNeverEscapeIntoBridgeWork() {
        let attempts = LockedValue(0)
        let clock = TestMetricsClock(Date(timeIntervalSince1970: 1_700_000_000))
        let recorder = RuntimeMetricsRecorder(
            role: .app,
            snapshotDirectory: temporaryMetricsDirectory(),
            processIdentifier: 400,
            now: clock.now,
            writer: { _, _ in
                attempts.withValue { $0 += 1 }
                throw TestMetricsError.expectedWriteFailure
            }
        )
        recorder.recordTick(meaningful: true, durationNanoseconds: 5)
        clock.advance(seconds: 300)
        recorder.flushIfDue()
        recorder.flushIfDue()
        #expect(attempts.value == 1)
        recorder.flushForCleanShutdown()
        #expect(attempts.value == 2)
        #expect(recorder.snapshot().metrics.tickCount == 1)
    }

    @Test
    func disabledRecorderAndInstrumentedBoundariesPreserveResults() async throws {
        let directory = temporaryMetricsDirectory()
        let recorder = RuntimeMetricsRecorder(role: .cli, snapshotDirectory: directory, processIdentifier: 500)
        let disabledProcess = try await ProcessRunner().run("/usr/bin/printf", ["same-result"])
        let measuredProcess = try await ProcessRunner(metrics: recorder).run("/usr/bin/printf", ["same-result"])
        #expect(disabledProcess == measuredProcess)
        #expect(recorder.snapshot().metrics.processLaunches == 1)
        #expect(recorder.snapshot().metrics.processStdoutBytes == 11)
        let sqlite = try await ProcessRunner(metrics: recorder).run("/usr/bin/sqlite3", [":memory:", "SELECT 1;"])
        #expect(sqlite.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1")
        #expect(recorder.snapshot().metrics.sqliteCLIQueries == 1)
        #expect(recorder.snapshot().metrics.sqliteNativeQueries == 0)

        let sessions = directory.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let session = sessions.appendingPathComponent("rollout-2026-08-05T00-00-00-019fd389-c420-7502-afaa-5a7b910c9825.jsonl")
        let fixture = """
        {"type":"session_meta","payload":{"id":"019fd389-c420-7502-afaa-5a7b910c9825"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"<heartbeat><automation_id>fixture</automation_id></heartbeat>"}}
        {"timestamp":"2026-08-05T00:00:01.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1","last_agent_message":"same automation result"}}
        """
        try Data(fixture.utf8).write(to: session)
        let route = CodexAutomationRoute(
            automationId: "fixture",
            name: "Fixture",
            recipient: "+1",
            service: "iMessage",
            createdFromGuid: nil,
            createdFromRowId: nil,
            createdAt: "2026-08-05T00:00:00.000Z"
        )
        let disabledScan = completedCodexAutomationRunScan(in: sessions, routes: [route])
        let measuredScan = completedCodexAutomationRunScan(in: sessions, routes: [route], metrics: recorder)
        #expect(disabledScan == measuredScan)
        #expect(recorder.snapshot().metrics.automationScanCount == 1)
        #expect(recorder.snapshot().metrics.automationFilesEnumerated == 1)
        #expect(recorder.snapshot().metrics.automationFilesOpened == 1)
        #expect(recorder.snapshot().metrics.automationRolloutBytesRead == UInt64(Data(fixture.utf8).count))
    }

    @Test
    func instrumentedTickReturnsTheSameResultAndRecordsOneDuration() async throws {
        let baseline = try await runIdleTick(metrics: NoopRuntimeMetricsRecorder.shared)
        let metricsDirectory = temporaryMetricsDirectory()
        let recorder = RuntimeMetricsRecorder(
            role: .helper,
            snapshotDirectory: metricsDirectory,
            processIdentifier: 501
        )
        let instrumented = try await runIdleTick(metrics: recorder)

        #expect(baseline == instrumented)
        #expect(instrumented == false)
        let metrics = recorder.snapshot().metrics
        #expect(metrics.tickCount == 1)
        #expect(metrics.meaningfulTickCount == 0)
        #expect(metrics.cumulativeTickDurationNanoseconds == 50)
        #expect(metrics.maximumTickDurationNanoseconds == 50)
        #expect(metrics.stateSaveAttempts > 0)
        #expect(metrics.stateWrites == metrics.stateSaveAttempts)
        #expect(!FileManager.default.fileExists(atPath: metricsDirectory.appendingPathComponent("helper-501.json").path))
    }
}

@Suite("Runtime metrics benchmark", .serialized)
struct RuntimeMetricsBenchmarkTests {
    @Test
    func enabledRecordingMedianOverheadStaysBelowOnePercent() throws {
        let payload = String(repeating: "a", count: 512)
        let object = #"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"\#(payload)"}}"#
        let fixture = Data(("[" + Array(repeating: object, count: 160).joined(separator: ",") + "]").utf8)
        let iterations = 120
        let samples = 9
        let recorder = RuntimeMetricsRecorder(
            role: .helper,
            snapshotDirectory: temporaryMetricsDirectory(),
            processIdentifier: 600
        )

        for _ in 0..<2 {
            _ = try benchmarkFixture(fixture: fixture, iterations: iterations, metrics: NoopRuntimeMetricsRecorder.shared)
            _ = try benchmarkFixture(fixture: fixture, iterations: iterations, metrics: recorder)
        }
        var baselineSamples: [UInt64] = []
        var instrumentedSamples: [UInt64] = []
        for sample in 0..<samples {
            if sample.isMultiple(of: 2) {
                baselineSamples.append(try benchmarkFixture(fixture: fixture, iterations: iterations, metrics: NoopRuntimeMetricsRecorder.shared).elapsed)
                instrumentedSamples.append(try benchmarkFixture(fixture: fixture, iterations: iterations, metrics: recorder).elapsed)
            } else {
                instrumentedSamples.append(try benchmarkFixture(fixture: fixture, iterations: iterations, metrics: recorder).elapsed)
                baselineSamples.append(try benchmarkFixture(fixture: fixture, iterations: iterations, metrics: NoopRuntimeMetricsRecorder.shared).elapsed)
            }
        }
        let baseline = median(baselineSamples)
        let instrumented = median(instrumentedSamples)
        let overhead = (Double(instrumented) - Double(baseline)) / Double(baseline) * 100
        print("METRICS_BENCHMARK samples=\(samples) iterations=\(iterations) baseline_ns=\(baseline) instrumented_ns=\(instrumented) overhead_percent=\(overhead)")
        #expect(overhead < 1.0)
    }
}

private func benchmarkFixture(
    fixture: Data,
    iterations: Int,
    metrics: any RuntimeMetricsRecording
) throws -> (elapsed: UInt64, checksum: Int) {
    let start = DispatchTime.now().uptimeNanoseconds
    var checksum = 0
    for _ in 0..<iterations {
        let decoded = try JSONSerialization.jsonObject(with: fixture) as? [[String: Any]]
        checksum &+= decoded?.count ?? 0
        metrics.recordTick(meaningful: decoded?.isEmpty == false, durationNanoseconds: UInt64(fixture.count))
    }
    return (DispatchTime.now().uptimeNanoseconds - start, checksum)
}

private func median(_ samples: [UInt64]) -> UInt64 {
    samples.sorted()[samples.count / 2]
}

private final class TestMetricsClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func withValue(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&storage)
        lock.unlock()
    }
}

private enum TestMetricsError: Error {
    case expectedWriteFailure
}

private func temporaryMetricsDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("runtime-metrics-tests-\(UUID().uuidString)")
}

private func runIdleTick(metrics: any RuntimeMetricsRecording) async throws -> Bool {
    let root = temporaryMetricsDirectory()
    let paths = RuntimePaths.current(
        projectRoot: root,
        environment: [
            "MESSAGES_LLM_BRIDGE_HOME": root.appendingPathComponent("app-support").path,
            "MESSAGES_LLM_BRIDGE_LOG_DIR": root.appendingPathComponent("logs").path,
            "MESSAGES_LLM_BRIDGE_LAUNCH_AGENTS_DIR": root.appendingPathComponent("launch-agents").path,
            "CODEX_HOME": root.appendingPathComponent(".codex").path
        ]
    )
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths, metrics: metrics)
    var config = defaultBridgeConfig(paths: paths, codexCommand: "/usr/bin/true")
    config.allowedSender = "+1"
    try stores.config.save(config)
    var state = defaultBridgeState()
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    state.codexSurfaceCheck = CodexSurfaceCheckState(
        lastCheckedAt: DateCodec.iso(now),
        lastVerifiedAt: DateCodec.iso(now),
        lastOutcomeKind: "verified"
    )
    try stores.state.save(state)
    let tickClock = TestTickClock(values: [100, 150])
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in MetricsEmptyMessageSource() },
        makeReplySink: { _ in MetricsUnusedReplySink() },
        makeCodex: { _ in MetricsUnusedCodexBackend() },
        now: { now },
        metrics: metrics,
        tickUptimeNanoseconds: tickClock.next
    )
    try await service.initialize()
    return try await service.tick()
}

private final class TestTickClock: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64]

    init(values: [UInt64]) { self.values = values }

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return values.removeFirst()
    }
}

private final class MetricsEmptyMessageSource: MessageSource {
    func initializeCursor(state: inout BridgeState) async throws {}
    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] { [] }
}

private final class MetricsUnusedReplySink: ReplySink {
    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        OutboundDeliveryEvidence(transport: "test", detail: "unused")
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        OutboundDeliveryEvidence(transport: "test", detail: "unused")
    }
}

private final class MetricsUnusedCodexBackend: CodexBackend {
    func invoke(
        _ request: PromptRequest,
        sessionId: String?,
        onEvent: (@Sendable (CodexStreamEvent) -> Void)?
    ) async throws -> CodexResponse {
        CodexResponse(text: "unused", sessionId: nil, stdout: "", stderr: "", args: [], outputPath: "")
    }
}
