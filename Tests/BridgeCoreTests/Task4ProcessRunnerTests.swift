@testable import BridgeCore
import Darwin
import Foundation
import Testing

@Suite("Process runner hardening", .serialized)
struct Task4ProcessRunnerTests {
    @Test
    func drainsLargeStdoutAndStderrConcurrentlyWithoutDeadlock() async throws {
        let bytes = 512 * 1_024
        let command = "(/usr/bin/head -c \(bytes) /dev/zero | /usr/bin/tr '\\0' A) & (/usr/bin/head -c \(bytes) /dev/zero | /usr/bin/tr '\\0' B >&2) & wait"
        let result = try await ProcessRunner().run(
            "/bin/sh",
            ["-c", command],
            captureLimit: ProcessCaptureLimit(stdoutBytes: bytes + 1, stderrBytes: bytes + 1)
        )

        #expect(result.stdout == String(repeating: "A", count: bytes))
        #expect(result.stderr == String(repeating: "B", count: bytes))
        #expect(result.stdoutObservedBytes == bytes)
        #expect(result.stderrObservedBytes == bytes)
        #expect(!result.stdoutTruncated)
        #expect(!result.stderrTruncated)
    }

    @Test
    func beginsDrainingBeforeInvokingTheProcessStartCallback() async throws {
        let firstOutput = DispatchSemaphore(value: 0)
        let observedDuringStart = Task4LockedValue(false)
        let bytes = 256 * 1_024

        _ = try await ProcessRunner().run(
            "/bin/sh",
            ["-c", "/usr/bin/head -c \(bytes) /dev/zero"],
            outputHandler: { _, _ in firstOutput.signal() },
            onStart: { _ in
                observedDuringStart.withValue {
                    $0 = firstOutput.wait(timeout: .now() + 1) == .success
                }
            }
        )

        #expect(observedDuringStart.value)
    }

    @Test(arguments: [ProcessOutputStream.stdout, .stderr])
    func reportsIndependentBoundedCaptureAndFullObservedMetrics(stream: ProcessOutputStream) async throws {
        let limit = 4_096
        let total = 64 * 1_024
        let metrics = RuntimeMetricsRecorder(
            role: .cli,
            snapshotDirectory: temporaryProcessMetricsDirectory(),
            processIdentifier: Int32.random(in: 20_000...30_000)
        )
        let redirect = stream == .stdout ? "" : " >&2"
        let chunk = String(repeating: "X", count: 1_024)
        let command = "trap '' TERM; i=0; while [ $i -lt 64 ]; do printf '\(chunk)'\(redirect); i=$((i+1)); done"
        do {
            _ = try await ProcessRunner(metrics: metrics).run(
                "/bin/sh",
                ["-c", command],
                captureLimit: ProcessCaptureLimit(stdoutBytes: limit, stderrBytes: limit)
            )
            Issue.record("Expected the selected stream to exceed its capture bound")
        } catch let error as ProcessRunnerError {
            guard case .outputLimitExceeded(_, let result) = error else {
                Issue.record("Expected outputLimitExceeded, got \(error)")
                return
            }
            if stream == .stdout {
                #expect(result.stdout.utf8.count == limit)
                #expect(result.stderr.isEmpty)
                #expect(result.stdoutObservedBytes == total)
                #expect(result.stderrObservedBytes == 0)
                #expect(result.stdoutTruncated)
                #expect(!result.stderrTruncated)
            } else {
                #expect(result.stderr.utf8.count == limit)
                #expect(result.stdout.isEmpty)
                #expect(result.stderrObservedBytes == total)
                #expect(result.stdoutObservedBytes == 0)
                #expect(result.stderrTruncated)
                #expect(!result.stdoutTruncated)
            }
        }
        let snapshot = metrics.snapshot().metrics
        #expect(snapshot.processLaunches == 1)
        #expect(snapshot.processStdoutBytes == (stream == .stdout ? UInt64(total) : 0))
        #expect(snapshot.processStderrBytes == (stream == .stderr ? UInt64(total) : 0))
    }

    @Test
    func outputHandlersDecodeSplitUTF8AndIncompleteEOFDeterministically() async throws {
        let chunks = LockedChunks()
        let runner = ProcessRunner(readChunkSize: 1)
        let result = try await runner.run(
            "/bin/sh",
            ["-c", "/usr/bin/printf '\\360\\237\\230\\200\\342\\202'; /usr/bin/printf '\\360\\237\\230\\200\\342\\202' >&2"],
            outputHandler: { stream, chunk in chunks.append(stream: stream, chunk: chunk) }
        )

        #expect(chunks.text(for: .stdout) == "😀�")
        #expect(chunks.text(for: .stderr) == "😀�")
        #expect(result.stdout == "😀�")
        #expect(result.stderr == "😀�")
    }

    @Test
    func invalidUTF8DiagnosticsNeverExpandPastCaptureBound() async throws {
        let result = try await ProcessRunner(readChunkSize: 1).run(
            "/usr/bin/printf",
            ["\\377\\377\\377\\377"],
            captureLimit: ProcessCaptureLimit(stdoutBytes: 4, stderrBytes: 4)
        )

        #expect(result.stdoutRetainedBytes <= 4)
        #expect(result.stdout.utf8.count <= 4)
        #expect(result.stdoutObservedBytes == 4)
    }

    @Test
    func serializesInspectorAcrossStreamsAndReturnsBlockedResult() async throws {
        let probe = InspectorProbe()
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        do {
            _ = try await ProcessRunner(readChunkSize: 1).run(
                "/bin/sh",
                ["-c", "sleep 30 & echo $! > '\(pidFile.path)'; i=0; while [ $i -lt 1000 ]; do printf o; printf e >&2; i=$((i+1)); done; wait"],
                timeoutMs: 10_000,
                outputInspector: { recent in probe.inspect(recent) },
                onStart: { pid in started.withValue { $0 = pid } }
            )
            Issue.record("Expected inspector cancellation")
        } catch let error as ProcessRunnerError {
            guard case .blocked(let message, let result) = error else {
                Issue.record("Expected blocked error, got \(error)")
                return
            }
            #expect(message == "inspection stopped")
            #expect(!result.stdout.isEmpty)
            #expect(!result.stderr.isEmpty)
        }
        #expect(probe.maximumConcurrentCalls == 1)
        let child = try await waitForPID(in: pidFile)
        let root = try #require(started.value)
        #expect(await eventuallyGone(root))
        #expect(await eventuallyGone(child))
    }

    @Test
    func serializesInspectorAcrossActiveStreamsWithoutCancellation() async throws {
        let probe = InspectorSerializationProbe()
        _ = try await ProcessRunner(readChunkSize: 1).run(
            "/bin/sh",
            ["-c", "i=0; while [ $i -lt 200 ]; do printf o; printf e >&2; i=$((i+1)); done"],
            outputInspector: probe.inspect
        )

        #expect(probe.callCount > 10)
        #expect(probe.maximumConcurrentCalls == 1)
    }

    @Test
    func cancellationBeforeLaunchThrowsCancellationErrorWithoutLaunching() async {
        let launches = LockedInvocations()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProcessRunner(commandObserver: launches.append).run("/usr/bin/true", [])
        }
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(launches.values.isEmpty)
    }

    @Test
    func cancellationDuringLaunchPreparationDoesNotStartProcess() async {
        let gate = LaunchPreparationGate()
        let started = Task4LockedValue<Int32?>(nil)
        let task = Task {
            try await ProcessRunner(commandObserver: { _ in gate.pause() }).run(
                "/usr/bin/true",
                [],
                onStart: { pid in started.withValue { $0 = pid } }
            )
        }
        #expect(gate.waitUntilEntered())
        task.cancel()
        gate.resume()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(started.value == nil)
    }

    @Test
    func asyncCancellationTerminatesRootAndDescendant() async throws {
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let command = "trap '' TERM; /bin/sh -c 'trap \"\" TERM; while :; do sleep 1; done' & echo $! > '\(pidFile.path)'; while :; do sleep 1; done"
        let task = Task {
            try await ProcessRunner().run(
                "/bin/sh",
                ["-c", command],
                onStart: { pid in started.withValue { $0 = pid } }
            )
        }
        let child = try await waitForPID(in: pidFile)
        let root = try #require(started.value)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(await eventuallyGone(root))
        #expect(await eventuallyGone(child))
    }

    @Test
    func timeoutKillsTermIgnoringRootAndDescendantAfterTwoSecondGrace() async throws {
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let command = "trap '' TERM; /bin/sh -c 'trap \"\" TERM; while :; do sleep 1; done' & echo $! > '\(pidFile.path)'; while :; do sleep 1; done"
        let start = ContinuousClock.now
        do {
            _ = try await ProcessRunner().run(
                "/bin/sh",
                ["-c", command],
                timeoutMs: 100,
                onStart: { pid in started.withValue { $0 = pid } }
            )
            Issue.record("Expected timeout")
        } catch let error as ProcessRunnerError {
            guard case .timedOut = error else {
                Issue.record("Expected timedOut, got \(error)")
                return
            }
        }
        let elapsed = start.duration(to: .now)
        let child = try await waitForPID(in: pidFile)
        let root = try #require(started.value)
        #expect(elapsed >= .seconds(2))
        #expect(await eventuallyGone(root))
        #expect(await eventuallyGone(child))
    }

    @Test
    func timeoutTerminatesResponsiveRootAndDescendantBeforeKillGraceAndRecordsMetrics() async throws {
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let metrics = RuntimeMetricsRecorder(
            role: .cli,
            snapshotDirectory: temporaryProcessMetricsDirectory(),
            processIdentifier: Int32.random(in: 30_001...40_000)
        )
        let start = ContinuousClock.now
        do {
            _ = try await ProcessRunner(metrics: metrics).run(
                "/bin/sh",
                ["-c", "sleep 30 & echo $! > '\(pidFile.path)'; wait"],
                timeoutMs: 100,
                onStart: { pid in started.withValue { $0 = pid } }
            )
            Issue.record("Expected timeout")
        } catch let error as ProcessRunnerError {
            guard case .timedOut = error else {
                Issue.record("Expected timedOut, got \(error)")
                return
            }
        } catch {
            Issue.record("Expected timedOut, got \(error)")
        }

        let elapsed = start.duration(to: .now)
        let child = try await waitForPID(in: pidFile)
        let root = try #require(started.value)
        #expect(elapsed < .seconds(2))
        #expect(await eventuallyGone(root))
        #expect(await eventuallyGone(child))
        let snapshot = metrics.snapshot().metrics
        #expect(snapshot.processLaunches == 1)
        #expect(snapshot.processTimeouts == 1)
    }

    @Test
    func timeoutAfterRootExitTerminatesTrackedDescendantHoldingPipes() async throws {
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let start = ContinuousClock.now
        do {
            _ = try await ProcessRunner().run(
                "/bin/sh",
                ["-c", "sleep 5 & echo $! > '\(pidFile.path)'; sleep 0.15"],
                timeoutMs: 300,
                onStart: { pid in started.withValue { $0 = pid } }
            )
            Issue.record("Expected timeout while the descendant retained the output pipes")
        } catch let error as ProcessRunnerError {
            guard case .timedOut = error else {
                Issue.record("Expected timedOut, got \(error)")
                return
            }
        } catch {
            Issue.record("Expected timedOut, got \(error)")
        }

        let child = try await waitForPID(in: pidFile)
        _ = try #require(started.value)
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(await eventuallyGone(child))
    }

    @Test
    func naturalExitWinsTimeoutRaceAndNoLateTimerChangesResult() async throws {
        for _ in 0..<40 {
            let result = try await ProcessRunner().run("/usr/bin/true", [], timeoutMs: 50)
            #expect(result.exitCode == 0)
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    @Test
    func treeTraversalRediscoversForksAndNeverSignalsReusedIdentity() {
        let root = ProcessIdentity(pid: 100, startToken: "root-A")
        let child = ProcessIdentity(pid: 200, startToken: "child-A")
        let lateChild = ProcessIdentity(pid: 300, startToken: "late-A")
        let reusedChild = ProcessIdentity(pid: 200, startToken: "child-B")
        let snapshots = LockedSnapshots([
            processSnapshot([(root, 1), (child, 100)]),
            processSnapshot([(root, 1), (child, 100), (lateChild, 200)]),
            processSnapshot([(root, 1), (reusedChild, 100), (lateChild, 200)]),
        ])
        let signals = LockedSignals()
        var now = Date(timeIntervalSince1970: 1_000)

        DirectProcessTree.terminate(
            rootPid: root.pid,
            rootIdentity: root,
            graceSeconds: 2,
            pollIntervalSeconds: 1,
            now: { now },
            sleep: { now.addTimeInterval($0) },
            snapshots: snapshots.next,
            signal: signals.append
        )

        #expect(signals.values.prefix(2).map(\.identity) == [child, root])
        #expect(signals.values.contains { $0.identity == lateChild && $0.signal == .terminate })
        #expect(!signals.values.contains { $0.identity == reusedChild })
        #expect(!signals.values.contains { $0.identity == child && $0.signal == .kill })
        #expect(signals.values.filter { $0.signal == .kill }.map(\.identity) == [lateChild, root])
        #expect(now == Date(timeIntervalSince1970: 1_002))
    }

    @Test
    func treeTraversalFollowsValidatedDetachedDescendantsDuringGrace() {
        let root = ProcessIdentity(pid: 110, startToken: "root")
        let child = ProcessIdentity(pid: 220, startToken: "child")
        let lateChild = ProcessIdentity(pid: 330, startToken: "late")
        let initial = processSnapshot([(root, 1), (child, root.pid)])
        let detached = processSnapshot([(child, 1), (lateChild, child.pid)])
        let snapshots = LockedSnapshots([initial, detached, detached, detached])
        let signals = LockedSignals()
        var now = Date(timeIntervalSince1970: 2_000)

        DirectProcessTree.terminate(
            rootPid: root.pid,
            rootIdentity: root,
            graceSeconds: 2,
            pollIntervalSeconds: 1,
            now: { now },
            sleep: { now.addTimeInterval($0) },
            snapshots: snapshots.next,
            signal: signals.append
        )

        #expect(signals.values.contains { $0.identity == lateChild && $0.signal == .terminate })
        #expect(signals.values.filter { $0.signal == .kill }.map(\.identity) == [lateChild, child])
    }

    @Test
    func systemSignalAdapterRevalidatesStartIdentityImmediatelyBeforeExactPIDSignal() {
        let expected = ProcessIdentity(pid: 4242, startToken: "start-A")
        let reused = ProcessIdentity(pid: 4242, startToken: "start-B")
        let signals = Task4LockedValue<[(Int32, Int32)]>([])

        let rejected = DirectProcessTree.signalIfIdentityMatches(
            expected,
            signal: .terminate,
            identity: { _ in reused },
            send: { pid, rawSignal in
                signals.withValue { $0.append((pid, rawSignal)) }
                return 0
            }
        )
        let delivered = DirectProcessTree.signalIfIdentityMatches(
            expected,
            signal: .kill,
            identity: { _ in expected },
            send: { pid, rawSignal in
                signals.withValue { $0.append((pid, rawSignal)) }
                return 0
            }
        )

        #expect(!rejected)
        #expect(delivered)
        #expect(signals.value.count == 1)
        #expect(signals.value.first?.0 == expected.pid)
        #expect(signals.value.first?.1 == SIGKILL)
    }

    @Test
    func synchronousRunnerDrainsBothStreamsAndEnforcesBounds() throws {
        let bytes = 256 * 1_024
        let result = try ProcessRunner.runSyncResult(
            "/bin/sh",
            ["-c", "(/usr/bin/head -c \(bytes) /dev/zero | /usr/bin/tr '\\0' S) & (/usr/bin/head -c \(bytes) /dev/zero | /usr/bin/tr '\\0' E >&2) & wait"],
            timeoutMs: 5_000,
            captureLimit: ProcessCaptureLimit(stdoutBytes: bytes + 1, stderrBytes: bytes + 1)
        )
        #expect(result.stdout == String(repeating: "S", count: bytes))
        #expect(result.stderr == String(repeating: "E", count: bytes))

        #expect(throws: ProcessRunnerError.self) {
            _ = try ProcessRunner.runSyncResult(
                "/bin/sh",
                ["-c", "/usr/bin/head -c \(bytes) /dev/zero"],
                timeoutMs: 5_000,
                captureLimit: ProcessCaptureLimit(stdoutBytes: 1_024, stderrBytes: 1_024)
            )
        }
    }

    @Test
    func synchronousRunnerTimeoutTerminatesItsValidatedProcess() throws {
        let start = ContinuousClock.now
        #expect(throws: ProcessRunnerError.self) {
            _ = try ProcessRunner.runSyncResult(
                "/bin/sleep",
                ["30"],
                timeoutMs: 100
            )
        }
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test
    func commandBoundariesCarryExplicitTimeoutPolicies() async throws {
        let invocations = LockedInvocations()
        let runner = ProcessRunner(commandObserver: invocations.append)

        _ = try await runSQLiteCompatibilityQuery([":memory:", "SELECT 1;"], runner: runner)
        _ = try runSQLiteCompatibilityQuerySync([":memory:", "SELECT 1;"], runner: runner)
        let sink = AppleMessagesReplySink(osascriptCommand: "/usr/bin/true", messagesDbPath: nil, runner: runner)
        _ = try await sink.sendReply(recipient: "+15555550123", service: "iMessage", text: "policy")
        let attachment = FileManager.default.temporaryDirectory.appendingPathComponent("task4-policy-\(UUID().uuidString).txt")
        try Data("attachment".utf8).write(to: attachment)
        _ = try await sink.sendAttachment(recipient: "+15555550123", service: "iMessage", filePath: attachment.path)
        let bitmap = FileManager.default.temporaryDirectory.appendingPathComponent("task4-policy-\(UUID().uuidString).bmp")
        try Data(base64Encoded: "Qk1GAAAAAAAAADYAAAAoAAAAAQAAAAEAAAABABgAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAA////AA==")!.write(to: bitmap)
        _ = try? await sink.sendAttachment(recipient: "+15555550123", service: "iMessage", filePath: bitmap.path)
        let unsupportedImage = FileManager.default.temporaryDirectory.appendingPathComponent("task4-policy-\(UUID().uuidString).bmp")
        try Data("not-an-image".utf8).write(to: unsupportedImage)
        _ = try? await appServerCompatibleImagePath(unsupportedImage.path, runner: runner)

        #expect(invocations.timeouts(forExecutableSuffix: "sqlite3") == [10_000, 10_000])
        #expect(invocations.timeouts(forExecutableSuffix: "true").contains(30_000))
        #expect(invocations.timeouts(forExecutableSuffix: "true").contains(60_000))
        #expect(invocations.timeouts(forExecutableSuffix: "sips") == [20_000, 20_000])
    }
}

private final class LockedChunks: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [ProcessOutputStream: [String]] = [:]

    func append(stream: ProcessOutputStream, chunk: String) {
        lock.withLock { chunks[stream, default: []].append(chunk) }
    }

    func text(for stream: ProcessOutputStream) -> String {
        lock.withLock { chunks[stream, default: []].joined() }
    }
}

private final class Task4LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { storage = value }
    var value: Value { lock.withLock { storage } }
    func withValue<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock { try body(&storage) }
    }
}

private final class LaunchPreparationGate: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    func pause() {
        entered.signal()
        release.wait()
    }
    func waitUntilEntered() -> Bool { entered.wait(timeout: .now() + 2) == .success }
    func resume() { release.signal() }
}

private final class InspectorProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var maximum = 0
    private var calls = 0

    var maximumConcurrentCalls: Int { lock.withLock { maximum } }

    func inspect(_ recent: String) -> String? {
        lock.lock()
        active += 1
        maximum = max(maximum, active)
        calls += 1
        let shouldStop = calls >= 40 && recent.contains("o") && recent.contains("e")
        lock.unlock()
        Thread.sleep(forTimeInterval: 0.0001)
        lock.withLock { active -= 1 }
        return shouldStop ? "inspection stopped" : nil
    }
}

private final class InspectorSerializationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var maximum = 0
    private var calls = 0
    var maximumConcurrentCalls: Int { lock.withLock { maximum } }
    var callCount: Int { lock.withLock { calls } }

    func inspect(_ recent: String) -> String? {
        lock.withLock {
            active += 1
            calls += 1
            maximum = max(maximum, active)
        }
        Thread.sleep(forTimeInterval: 0.0002)
        lock.withLock { active -= 1 }
        return nil
    }
}

private struct ObservedInvocation: Sendable {
    var executable: String
    var timeoutMs: Int?
}

private final class LockedInvocations: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ObservedInvocation] = []
    var values: [ObservedInvocation] { lock.withLock { storage } }
    func append(_ invocation: ProcessInvocation) {
        lock.withLock { storage.append(ObservedInvocation(executable: invocation.executable, timeoutMs: invocation.timeoutMs)) }
    }
    func timeout(forExecutableSuffix suffix: String) -> Int? {
        values.first { $0.executable.hasSuffix(suffix) }?.timeoutMs
    }
    func timeouts(forExecutableSuffix suffix: String) -> [Int] {
        values.filter { $0.executable.hasSuffix(suffix) }.compactMap(\.timeoutMs)
    }
}

private struct RecordedSignal: Equatable, Sendable {
    var identity: ProcessIdentity
    var signal: ProcessTreeSignal
}

private final class LockedSignals: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RecordedSignal] = []
    var values: [RecordedSignal] { lock.withLock { storage } }
    func append(_ identity: ProcessIdentity, _ signal: ProcessTreeSignal) {
        lock.withLock { storage.append(RecordedSignal(identity: identity, signal: signal)) }
    }
}

private final class LockedSnapshots: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[Int32: ProcessSnapshot]]
    private var index = 0
    init(_ values: [[Int32: ProcessSnapshot]]) { storage = values }
    func next() -> [Int32: ProcessSnapshot] {
        lock.withLock {
            let value = storage[min(index, storage.count - 1)]
            index += 1
            return value
        }
    }
}

private func processSnapshot(_ pairs: [(ProcessIdentity, Int32)]) -> [Int32: ProcessSnapshot] {
    var result: [Int32: ProcessSnapshot] = [:]
    for (identity, parent) in pairs {
        result[identity.pid] = ProcessSnapshot(identity: identity, parentPid: parent)
    }
    return result
}

private func temporaryProcessMetricsDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Task4ProcessMetrics-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func temporaryPIDFile() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("Task4PID-\(UUID().uuidString)")
}

private func waitForPID(in file: URL) async throws -> Int32 {
    for _ in 0..<200 {
        if let text = try? String(contentsOf: file, encoding: .utf8),
           let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return pid
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw CocoaError(.fileReadNoSuchFile)
}

private func eventuallyGone(_ pid: Int32) async -> Bool {
    for _ in 0..<200 {
        if kill(pid, 0) != 0 && errno == ESRCH { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}
