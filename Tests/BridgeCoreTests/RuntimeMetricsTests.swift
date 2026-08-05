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
            role: .helper,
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
        #expect(Set(writes.value.map(\.lastPathComponent)) == ["helper-100.json", "helper-200.json"])

        let snapshots = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        #expect(snapshots.count == 2)
        let roles = try Set(snapshots.map { url in
            try JSONDecoder().decode(RuntimeMetricsSnapshot.self, from: Data(contentsOf: url)).processRole
        })
        #expect(roles == [.helper])
    }

    @Test
    func snapshotOutputIsAtomicRestrictiveAndPrivate() async throws {
        let directory = temporaryMetricsDirectory()
        let recorder = RuntimeMetricsRecorder(
            role: .cli,
            snapshotDirectory: directory,
            processIdentifier: 300,
            processStartedAt: Date(timeIntervalSince1970: 1_600_000_000),
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let sentinelPath = directory.appendingPathComponent("private-secret-rollout.jsonl")
        let sentinelText = "SENSITIVE MESSAGE TEXT +15551234567"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(sentinelText.utf8).write(to: sentinelPath)
        recordBridgeOwnedTemporaryFileWrite(at: sentinelPath, previousBytes: nil, metrics: recorder)
        _ = try await ProcessRunner(metrics: recorder).run(
            "/usr/bin/printf",
            ["%s%s", "--secret-argument", sentinelText]
        )
        recorder.recordAutomationScan(filesEnumerated: 1, filesOpened: 1, rolloutBytesRead: UInt64(sentinelText.utf8.count))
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
        let directoryMode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        #expect(directoryMode?.intValue == 0o700)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(Set(names) == ["cli-300.json", "private-secret-rollout.jsonl"])

        let encoded = String(decoding: data, as: UTF8.self)
        for sentinel in [sentinelPath.path, "private-secret-rollout.jsonl", "SENSITIVE MESSAGE TEXT", "+15551234567", "--secret-argument"] {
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
    func orderlyLifecycleFlushesExactlyOnceAndFailureDoesNotFlush() async throws {
        let directory = temporaryMetricsDirectory()
        let writes = LockedValue(0)
        let recorder = RuntimeMetricsRecorder(
            role: .helper,
            snapshotDirectory: directory,
            processIdentifier: 401,
            writer: { data, url in
                writes.withValue { $0 += 1 }
                try RuntimeMetricsRecorder.atomicSnapshotWriter(data, url)
            }
        )
        let termination = RuntimeTerminationController()
        var iterations = 0
        try await runRuntimeMetricsLifecycle(metrics: recorder) {
            try await runOrderlyRuntimeLoop(termination: termination) {
                iterations += 1
                termination.requestTermination()
                return 1
            }
        }
        #expect(iterations == 1)
        #expect(writes.value == 1)

        let failingWrites = LockedValue(0)
        let failingRecorder = RuntimeMetricsRecorder(
            role: .helper,
            snapshotDirectory: directory,
            processIdentifier: 402,
            writer: { _, _ in failingWrites.withValue { $0 += 1 } }
        )
        do {
            try await runRuntimeMetricsLifecycle(metrics: failingRecorder) {
                throw TestMetricsError.expectedRuntimeFailure
            }
            Issue.record("Expected runtime failure to escape the lifecycle boundary")
        } catch TestMetricsError.expectedRuntimeFailure {
            // Expected: failed helper work is not a clean shutdown.
        }
        #expect(failingWrites.value == 0)
    }

    @Test
    func cliCommandLifecycleFlushesOnlyAfterSuccessfulDispatch() async throws {
        let successfulWrites = LockedValue(0)
        let successfulRecorder = RuntimeMetricsRecorder(
            role: .cli,
            snapshotDirectory: temporaryMetricsDirectory(),
            processIdentifier: 407,
            writer: { _, _ in successfulWrites.withValue { $0 += 1 } }
        )
        let value = await runCLIRuntimeMetricsLifecycle(metrics: successfulRecorder) {
            "success"
        }
        #expect(value == "success")
        #expect(successfulWrites.value == 1)

        let failingWrites = LockedValue(0)
        let failingRecorder = RuntimeMetricsRecorder(
            role: .cli,
            snapshotDirectory: temporaryMetricsDirectory(),
            processIdentifier: 408,
            writer: { _, _ in failingWrites.withValue { $0 += 1 } }
        )
        do {
            try await runCLIRuntimeMetricsLifecycle(metrics: failingRecorder) {
                throw TestMetricsError.expectedRuntimeFailure
            }
            Issue.record("Expected command dispatch failure")
        } catch TestMetricsError.expectedRuntimeFailure {
            // Expected: a failed command is not a clean CLI completion.
        }
        #expect(failingWrites.value == 0)
    }

    @Test
    func terminationInterruptsTenSecondBetweenTickWaitWithin250Milliseconds() async {
        let termination = RuntimeTerminationController()
        let iterationFinished = TestAsyncLatch()
        let terminationRequested = TestAsyncLatch()
        let requestedAt = LockedValue<UInt64?>(nil)

        let requester = Task {
            await iterationFinished.wait()
            try? await Task.sleep(nanoseconds: 10_000_000)
            requestedAt.withValue { $0 = DispatchTime.now().uptimeNanoseconds }
            termination.requestTermination()
            await terminationRequested.signal()
        }

        let completedBeforeDeadline = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    try await runOrderlyRuntimeLoop(termination: termination) {
                        await iterationFinished.signal()
                        return 10_000_000_000
                    }
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                await terminationRequested.wait()
                try? await Task.sleep(nanoseconds: 250_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        _ = await requester.result

        let elapsed = requestedAt.value.map { DispatchTime.now().uptimeNanoseconds - $0 } ?? UInt64.max
        #expect(completedBeforeDeadline)
        #expect(elapsed < 250_000_000)
    }

    @Test
    func terminationWaitResumesExactlyOnceUnderSignalTimeoutAndCancellationRaces() async {
        for index in 0..<200 {
            let termination = RuntimeTerminationController()
            let waiter = Task {
                await termination.waitForTermination(
                    timeoutNanoseconds: index.isMultiple(of: 2) ? 0 : 1_000_000
                )
            }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { termination.requestTermination() }
                group.addTask { waiter.cancel() }
            }
            _ = await waiter.result
        }
    }

    @Test
    func terminationDoesNotCancelAnInProgressIteration() async {
        let termination = RuntimeTerminationController()
        let iterationStarted = TestAsyncLatch()
        let releaseIteration = TestAsyncLatch()
        let iterationCompleted = LockedValue(false)

        let loop = Task {
            try? await runOrderlyRuntimeLoop(termination: termination) {
                await iterationStarted.signal()
                await releaseIteration.wait()
                iterationCompleted.withValue { $0 = true }
                return 10_000_000_000
            }
        }

        await iterationStarted.wait()
        termination.requestTermination()
        #expect(!iterationCompleted.value)
        await releaseIteration.signal()
        _ = await loop.result
        #expect(iterationCompleted.value)
    }

    @Test
    func ownedTemporaryFilesTrackCreationOverwriteAndConfirmedRemoval() throws {
        let directory = temporaryMetricsDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("owned-private-file.txt")
        let recorder = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: directory, processIdentifier: 403)

        try Data(repeating: 1, count: 10).write(to: file)
        recordBridgeOwnedTemporaryFileWrite(at: file, previousBytes: nil, metrics: recorder)
        #expect(recorder.snapshot().metrics.temporaryFilesCreated == 1)
        #expect(recorder.snapshot().metrics.temporaryFilesCurrent == 1)
        #expect(recorder.snapshot().metrics.temporaryFileBytesCurrent == 10)

        try Data(repeating: 2, count: 4).write(to: file)
        recordBridgeOwnedTemporaryFileWrite(at: file, previousBytes: 10, metrics: recorder)
        #expect(recorder.snapshot().metrics.temporaryFilesCreated == 1)
        #expect(recorder.snapshot().metrics.temporaryFilesCurrent == 1)
        #expect(recorder.snapshot().metrics.temporaryFileBytesCurrent == 4)

        recordBridgeOwnedTemporaryFileRemovalIfConfirmed(at: file, previousBytes: 4, metrics: recorder)
        #expect(recorder.snapshot().metrics.temporaryFilesRemoved == 0)
        #expect(recorder.snapshot().metrics.temporaryFilesCurrent == 1)
        #expect(recorder.snapshot().metrics.temporaryFileBytesCurrent == 4)

        try FileManager.default.removeItem(at: file)
        recordBridgeOwnedTemporaryFileRemovalIfConfirmed(at: file, previousBytes: 4, metrics: recorder)
        #expect(recorder.snapshot().metrics.temporaryFilesRemoved == 1)
        #expect(recorder.snapshot().metrics.temporaryFilesCurrent == 0)
        #expect(recorder.snapshot().metrics.temporaryFileBytesCurrent == 0)
    }

    @Test
    func freshRecorderAdoptsPreexistingOwnedFileThenTracksOverwriteAndDeletion() throws {
        let directory = temporaryMetricsDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("restart-private-sentinel.txt")
        try Data(repeating: 1, count: 10).write(to: file)
        let recorder = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: directory, processIdentifier: 406)

        try Data(repeating: 2, count: 4).write(to: file)
        recordBridgeOwnedTemporaryFileWrite(at: file, previousBytes: 10, metrics: recorder)
        var metrics = recorder.snapshot().metrics
        #expect(metrics.temporaryFilesCreated == 0)
        #expect(metrics.temporaryFilesCurrent == 1)
        #expect(metrics.temporaryFileBytesCurrent == 4)

        try Data(repeating: 3, count: 7).write(to: file)
        recordBridgeOwnedTemporaryFileWrite(at: file, previousBytes: 4, metrics: recorder)
        metrics = recorder.snapshot().metrics
        #expect(metrics.temporaryFilesCreated == 0)
        #expect(metrics.temporaryFilesCurrent == 1)
        #expect(metrics.temporaryFileBytesCurrent == 7)

        try FileManager.default.removeItem(at: file)
        recordBridgeOwnedTemporaryFileRemovalIfConfirmed(at: file, previousBytes: 7, metrics: recorder)
        metrics = recorder.snapshot().metrics
        #expect(metrics.temporaryFilesRemoved == 1)
        #expect(metrics.temporaryFilesCurrent == 0)
        #expect(metrics.temporaryFileBytesCurrent == 0)

        let encoded = try JSONEncoder().encode(recorder.snapshot())
        #expect(!String(decoding: encoded, as: UTF8.self).contains("restart-private-sentinel"))
    }

    @Test
    func concurrentReadersSeeOnlyCompleteAtomicSnapshots() throws {
        let directory = temporaryMetricsDirectory()
        let recorder = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: directory, processIdentifier: 404)
        recorder.recordTick(meaningful: false, durationNanoseconds: 1)
        recorder.flushForCleanShutdown()
        let url = directory.appendingPathComponent("helper-404.json")
        let failures = LockedValue<[String]>([])

        DispatchQueue.concurrentPerform(iterations: 200) { index in
            if index.isMultiple(of: 2) {
                recorder.recordTick(meaningful: true, durationNanoseconds: UInt64(index + 1))
                recorder.flushForCleanShutdown()
            } else {
                do {
                    _ = try JSONDecoder().decode(RuntimeMetricsSnapshot.self, from: Data(contentsOf: url))
                } catch {
                    failures.withValue { $0.append(String(describing: error)) }
                }
            }
        }
        #expect(failures.value.isEmpty)
    }

    @Test
    func replacementFailureLeavesPreviousSnapshotReadable() throws {
        let directory = temporaryMetricsDirectory()
        let writes = LockedValue(0)
        let recorder = RuntimeMetricsRecorder(
            role: .helper,
            snapshotDirectory: directory,
            processIdentifier: 405,
            writer: { data, url in
                let call = writes.value
                writes.withValue { $0 += 1 }
                if call == 0 {
                    try RuntimeMetricsRecorder.atomicSnapshotWriter(data, url)
                } else {
                    throw TestMetricsError.expectedWriteFailure
                }
            }
        )
        recorder.recordTick(meaningful: false, durationNanoseconds: 1)
        recorder.flushForCleanShutdown()
        recorder.recordTick(meaningful: true, durationNanoseconds: 2)
        recorder.flushForCleanShutdown()

        let data = try Data(contentsOf: directory.appendingPathComponent("helper-405.json"))
        let snapshot = try JSONDecoder().decode(RuntimeMetricsSnapshot.self, from: data)
        #expect(snapshot.metrics.tickCount == 1)
        #expect(snapshot.metrics.meaningfulTickCount == 0)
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
    func capabilityProbeUsesOneExplicitRecorderForProcessesAndOwnedFiles() async throws {
        let root = temporaryMetricsDirectory()
        let paths = runtimeMetricsTestPaths(root: root)
        try ensureRuntimeDirectories(paths)
        let command = root.appendingPathComponent("fake-codex")
        let script = #"""
        #!/bin/zsh
        if [[ "$1" == "--version" ]]; then
          print "codex-cli 0.200.0"
          exit 0
        fi
        if [[ "$1" == "app-server" && "$2" == "--help" ]]; then
          exit 1
        fi
        if [[ "$1" == "remote-control" && "$2" == "--help" ]]; then
          exit 0
        fi
        if [[ "$1" == "app-server" && "$2" == "generate-ts" && "$3" == "--out" ]]; then
          mkdir -p "$4"
          print 'export type ClientRequest = { method: "thread/read" };' > "$4/ClientRequest.ts"
          exit 0
        fi
        exit 1
        """#
        try Data(script.utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)

        let injected = RuntimeMetricsRecorder(role: .cli, snapshotDirectory: paths.runtimeMetricsDir, processIdentifier: 409)

        let capabilities = await probeCodexCapabilities(
            command: command.path,
            runner: ProcessRunner(metrics: injected),
            paths: paths,
            metrics: injected
        )

        #expect(capabilities.version == "0.200.0")
        #expect(capabilities.threadReadAvailable)
        let injectedMetrics = injected.snapshot().metrics
        #expect(injectedMetrics.processLaunches == 4)
        #expect(injectedMetrics.temporaryFilesCreated == 1)
        #expect(injectedMetrics.temporaryFilesRemoved == 1)
        #expect(injectedMetrics.temporaryFilesCurrent == 0)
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
#if DEBUG
    @Test(.disabled("The overhead gate requires an optimized build; run with swift test -c release."))
#else
    @Test
#endif
    func enabledRecordingMedianOverheadStaysBelowOnePercent() async throws {
        let fixture = try RuntimeMetricsTickBenchmarkFixture()
        let iterations = 60
        let samples = 11
        let recorder = RuntimeMetricsRecorder(
            role: .helper,
            snapshotDirectory: temporaryMetricsDirectory(),
            processIdentifier: 600
        )

        for _ in 0..<2 {
            _ = try await benchmarkFixture(fixture: fixture, iterations: iterations, metrics: NoopRuntimeMetricsRecorder.shared)
            _ = try await benchmarkFixture(fixture: fixture, iterations: iterations, metrics: recorder)
        }
        var pairedSamples: [(baseline: UInt64, instrumented: UInt64, overhead: Double)] = []
        for sample in 0..<samples {
            var baselineElapsed: UInt64 = 0
            var instrumentedElapsed: UInt64 = 0
            var baselineChecksum = 0
            var instrumentedChecksum = 0
            for iteration in 0..<iterations {
                let baseline: (elapsed: UInt64, checksum: Int)
                let instrumented: (elapsed: UInt64, checksum: Int)
                if (sample + iteration).isMultiple(of: 2) {
                    baseline = try await benchmarkFixture(fixture: fixture, iterations: 1, metrics: NoopRuntimeMetricsRecorder.shared)
                    instrumented = try await benchmarkFixture(fixture: fixture, iterations: 1, metrics: recorder)
                } else {
                    instrumented = try await benchmarkFixture(fixture: fixture, iterations: 1, metrics: recorder)
                    baseline = try await benchmarkFixture(fixture: fixture, iterations: 1, metrics: NoopRuntimeMetricsRecorder.shared)
                }
                baselineElapsed &+= baseline.elapsed
                instrumentedElapsed &+= instrumented.elapsed
                baselineChecksum &+= baseline.checksum
                instrumentedChecksum &+= instrumented.checksum
            }
            #expect(baselineChecksum == instrumentedChecksum)
            #expect(baselineChecksum == iterations)
            let overhead = (Double(instrumentedElapsed) - Double(baselineElapsed)) / Double(baselineElapsed) * 100
            pairedSamples.append((baselineElapsed, instrumentedElapsed, overhead))
        }
        let medianPair = pairedSamples.sorted { $0.overhead < $1.overhead }[samples / 2]
        print("METRICS_BENCHMARK samples=\(samples) iterations=\(iterations) baseline_ns=\(medianPair.baseline) instrumented_ns=\(medianPair.instrumented) overhead_percent=\(medianPair.overhead)")
        #expect(medianPair.overhead < 1.0)
    }
}

private func benchmarkFixture(
    fixture: RuntimeMetricsTickBenchmarkFixture,
    iterations: Int,
    metrics: any RuntimeMetricsRecording
) async throws -> (elapsed: UInt64, checksum: Int) {
    let start = DispatchTime.now().uptimeNanoseconds
    var checksum = 0
    for _ in 0..<iterations {
        let result = try await measureBridgeRuntimeTick(metrics: metrics) {
            try fixture.performRepresentativeTickWork(metrics: metrics)
        }
        checksum &+= result ? 1 : 0
    }
    return (DispatchTime.now().uptimeNanoseconds - start, checksum)
}

private struct RuntimeMetricsTickBenchmarkFixture {
    let sessionsDirectory: URL
    let route: CodexAutomationRoute
    let stateData: Data

    init() throws {
        let directory = temporaryMetricsDirectory()
        sessionsDirectory = directory.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
        route = CodexAutomationRoute(
            automationId: "benchmark-fixture",
            name: "Benchmark",
            recipient: "+1",
            service: "iMessage",
            createdFromGuid: nil,
            createdFromRowId: nil,
            createdAt: "2026-08-05T00:00:00.000Z"
        )
        var lines = [#"{"type":"session_meta","payload":{"id":"019fd389-c420-7502-afaa-5a7b910c9825"}}"#]
        for index in 0..<320 {
            lines.append(#"{"type":"event_msg","payload":{"type":"user_message","message":"<heartbeat><automation_id>benchmark-fixture</automation_id></heartbeat>"}}"#)
            lines.append(#"{"timestamp":"2026-08-05T00:00:01.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-\#(index)","last_agent_message":"benchmark result \#(index)"}}"#)
        }
        let session = sessionsDirectory.appendingPathComponent("rollout-2026-08-05T00-00-00-019fd389-c420-7502-afaa-5a7b910c9825.jsonl")
        try Data(lines.joined(separator: "\n").utf8).write(to: session)
        stateData = try JSONEncoder().encode(defaultBridgeState())
    }

    func performRepresentativeTickWork(metrics: any RuntimeMetricsRecording) throws -> Bool {
        let state = try JSONDecoder().decode(BridgeState.self, from: stateData)
        let encodedState = try JSONEncoder().encode(state)
        let scan = completedCodexAutomationRunScan(
            in: sessionsDirectory,
            routes: [route],
            options: CodexAutomationScanOptions(sessionIdLowerBound: ""),
            metrics: metrics
        )
        return state.lastProcessedRowId == 0 && !encodedState.isEmpty && scan.readFileCount == 1
    }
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

private actor TestAsyncLatch {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !signaled else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func signal() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private enum TestMetricsError: Error {
    case expectedWriteFailure
    case expectedRuntimeFailure
}

private func temporaryMetricsDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("runtime-metrics-tests-\(UUID().uuidString)")
}

private func runtimeMetricsTestPaths(root: URL) -> RuntimePaths {
    RuntimePaths.current(
        projectRoot: root,
        environment: [
            "MESSAGES_LLM_BRIDGE_HOME": root.appendingPathComponent("app-support").path,
            "MESSAGES_LLM_BRIDGE_LOG_DIR": root.appendingPathComponent("logs").path,
            "MESSAGES_LLM_BRIDGE_LAUNCH_AGENTS_DIR": root.appendingPathComponent("launch-agents").path,
            "CODEX_HOME": root.appendingPathComponent(".codex").path
        ]
    )
}

private func runIdleTick(metrics: any RuntimeMetricsRecording) async throws -> Bool {
    let root = temporaryMetricsDirectory()
    let paths = runtimeMetricsTestPaths(root: root)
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
