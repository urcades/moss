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
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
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
                onStart: janitor.register,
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
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let probe = InspectorProbe()
        let pidFile = temporaryPIDFile()
        let releaseFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let task = Task {
            try await ProcessRunner(readChunkSize: 1).run(
                "/bin/sh",
                ["-c", "sleep 30 & echo $! > '\(pidFile.path)'; while [ ! -e '\(releaseFile.path)' ]; do :; done; i=0; while [ $i -lt 1000 ]; do printf o; printf e >&2; i=$((i+1)); done; wait"],
                timeoutMs: 10_000,
                outputInspector: { recent in probe.inspect(recent) },
                onStart: { pid in
                    janitor.register(pid)
                    started.withValue { $0 = pid }
                }
            )
        }
        let child = try await waitForPID(in: pidFile)
        janitor.register(child)
        FileManager.default.createFile(atPath: releaseFile.path, contents: Data())
        do {
            _ = try await task.value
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
    func inspectorViewsFollowTheSerializedTwoStreamBufferOrder() async throws {
        let gate = FirstInspectorGate()
        let views = Task4LockedValue<[String]>([])
        let runner = ProcessRunner(
            readChunkSize: 1,
            seams: ProcessRunnerSeams(beforeInspectorInvocation: gate.pauseFirst)
        )
        let task = Task {
            try await runner.run(
                "/bin/sh",
                ["-c", "printf A; printf B >&2"],
                outputInspector: { recent in
                    views.withValue { $0.append(recent) }
                    return nil
                }
            )
        }

        #expect(gate.waitUntilPaused())
        try await Task.sleep(for: .milliseconds(50))
        gate.resume()
        _ = try await task.value

        #expect(views.value.count == 2)
        #expect(views.value.first == "A" || views.value.first == "B")
        #expect(views.value.last == "A\nB")
    }

    @Test
    func crossStreamOutputHandlersRunOutsideInspectorOrderingLock() async throws {
        let probe = CrossStreamHandlerProbe()
        let result = try await ProcessRunner(readChunkSize: 1).run(
            "/bin/sh",
            ["-c", "(printf A) & (printf B >&2) & wait"],
            timeoutMs: 2_000,
            outputInspector: { _ in nil },
            outputHandler: probe.handle
        )

        #expect(result.stdout == "A")
        #expect(result.stderr == "B")
        #expect(probe.stdout == "A")
        #expect(probe.stderr == "B")
        #expect(!probe.waitTimedOut)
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
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let command = "trap '' TERM; /bin/sh -c 'trap \"\" TERM; while :; do :; done' & echo $! > '\(pidFile.path)'; while :; do :; done"
        let task = Task {
            try await ProcessRunner().run(
                "/bin/sh",
                ["-c", command],
                onStart: { pid in
                    janitor.register(pid)
                    started.withValue { $0 = pid }
                }
            )
        }
        let child = try await waitForPID(in: pidFile)
        janitor.register(child)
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
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let command = "trap '' TERM; /bin/sh -c 'trap \"\" TERM; while :; do :; done' & echo $! > '\(pidFile.path)'; while :; do :; done"
        let start = ContinuousClock.now
        let task = Task {
            try await ProcessRunner().run(
                "/bin/sh",
                ["-c", command],
                timeoutMs: 500,
                onStart: { pid in
                    janitor.register(pid)
                    started.withValue { $0 = pid }
                }
            )
        }
        let child = try await waitForPID(in: pidFile)
        janitor.register(child)
        do {
            _ = try await task.value
            Issue.record("Expected timeout")
        } catch let error as ProcessRunnerError {
            guard case .timedOut = error else {
                Issue.record("Expected timedOut, got \(error)")
                return
            }
        }
        let elapsed = start.duration(to: .now)
        let root = try #require(started.value)
        #expect(elapsed >= .seconds(2))
        #expect(await eventuallyGone(root))
        #expect(await eventuallyGone(child))
    }

    @Test
    func timeoutTerminatesResponsiveRootAndDescendantBeforeKillGraceAndRecordsMetrics() async throws {
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let metrics = RuntimeMetricsRecorder(
            role: .cli,
            snapshotDirectory: temporaryProcessMetricsDirectory(),
            processIdentifier: Int32.random(in: 30_001...40_000)
        )
        let start = ContinuousClock.now
        let task = Task {
            try await ProcessRunner(metrics: metrics).run(
                "/bin/sh",
                ["-c", "sleep 30 & echo $! > '\(pidFile.path)'; wait"],
                timeoutMs: 500,
                onStart: { pid in
                    janitor.register(pid)
                    started.withValue { $0 = pid }
                }
            )
        }
        let child = try await waitForPID(in: pidFile)
        janitor.register(child)
        do {
            _ = try await task.value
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
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let start = ContinuousClock.now
        let task = Task {
            try await ProcessRunner().run(
                "/bin/sh",
                ["-c", "sleep 5 & echo $! > '\(pidFile.path)'; sleep 0.15"],
                timeoutMs: 300,
                onStart: { pid in
                    janitor.register(pid)
                    started.withValue { $0 = pid }
                }
            )
        }
        let child = try await waitForPID(in: pidFile)
        janitor.register(child)
        do {
            _ = try await task.value
            Issue.record("Expected timeout while the descendant retained the output pipes")
        } catch let error as ProcessRunnerError {
            guard case .timedOut = error else {
                Issue.record("Expected timedOut, got \(error)")
                return
            }
        } catch {
            Issue.record("Expected timedOut, got \(error)")
        }

        _ = try #require(started.value)
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(await eventuallyGone(child))
    }

    @Test
    func immediateForkAndRootExitNeverSucceedsWhileChildRetainsBothPipes() async throws {
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let pidFile = temporaryPIDFile()
        let started = Task4LockedValue<Int32?>(nil)
        let start = ContinuousClock.now
        let task = Task {
            try await ProcessRunner().run(
                "/bin/sh",
                ["-c", "sleep 2 & echo $! > '\(pidFile.path)'"],
                timeoutMs: 100,
                onStart: { pid in
                    janitor.register(pid)
                    started.withValue { $0 = pid }
                }
            )
        }
        let child = try await waitForPID(in: pidFile)
        janitor.register(child)

        var timedOutWithCleanup = false
        do {
            _ = try await task.value
            Issue.record("A root exit must not report success while its child retains both pipes")
        } catch let error as ProcessRunnerError {
            switch error {
            case .timedOut:
                timedOutWithCleanup = true
            case .unsafeToTerminate:
                break
            default:
                Issue.record("Expected timedOut or unsafeToTerminate, got \(error)")
            }
        } catch {
            Issue.record("Expected timedOut or unsafeToTerminate, got \(error)")
        }

        #expect(start.duration(to: .now) < .seconds(1))
        if timedOutWithCleanup { #expect(await eventuallyGone(child)) }
        _ = started.value
    }

    @Test
    func naturalExitWinsTimeoutRaceAndNoLateTimerChangesResult() async throws {
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        for _ in 0..<40 {
            let result = try await ProcessRunner().run(
                "/usr/bin/true",
                [],
                timeoutMs: 500,
                onStart: janitor.register
            )
            #expect(result.exitCode == 0)
        }
        try await Task.sleep(for: .milliseconds(600))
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
        var now: UInt64 = 1_000

        _ = DirectProcessTree.terminate(
            rootPid: root.pid,
            rootIdentity: root,
            graceSeconds: 2,
            pollIntervalSeconds: 1,
            monotonicNow: { now },
            sleep: { now += UInt64($0 * 1_000_000_000) },
            snapshots: snapshots.next,
            signal: { identity, signal in
                signals.append(identity, signal)
                return true
            }
        )

        #expect(signals.values.prefix(2).map(\.identity) == [child, root])
        #expect(signals.values.contains { $0.identity == lateChild && $0.signal == .terminate })
        #expect(!signals.values.contains { $0.identity == reusedChild })
        #expect(!signals.values.contains { $0.identity == child && $0.signal == .kill })
        #expect(signals.values.filter { $0.signal == .kill }.map(\.identity) == [lateChild, root])
        #expect(now == 2_000_001_000)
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
        var now: UInt64 = 2_000

        _ = DirectProcessTree.terminate(
            rootPid: root.pid,
            rootIdentity: root,
            graceSeconds: 2,
            pollIntervalSeconds: 1,
            monotonicNow: { now },
            sleep: { now += UInt64($0 * 1_000_000_000) },
            snapshots: snapshots.next,
            signal: { identity, signal in
                signals.append(identity, signal)
                return true
            }
        )

        #expect(signals.values.contains { $0.identity == lateChild && $0.signal == .terminate })
        #expect(signals.values.filter { $0.signal == .kill }.map(\.identity) == [lateChild, child])
    }

    @Test(arguments: [-86_400.0, 86_400.0])
    func processTreeGraceIsIndependentOfBackwardAndForwardWallTime(jump: Double) {
        let root = ProcessIdentity(pid: 120, startToken: "root")
        let snapshots = LockedSnapshots(Array(repeating: processSnapshot([(root, 1)]), count: 5))
        let signals = LockedSignals()
        var monotonic: UInt64 = 7
        var wall = Date(timeIntervalSince1970: 10_000)

        _ = DirectProcessTree.terminate(
            rootPid: root.pid,
            rootIdentity: root,
            graceSeconds: 2,
            pollIntervalSeconds: 1,
            monotonicNow: { monotonic },
            sleep: { seconds in
                monotonic += UInt64(seconds * 1_000_000_000)
                wall.addTimeInterval(jump)
            },
            snapshots: snapshots.next,
            signal: { identity, signal in
                signals.append(identity, signal)
                return true
            }
        )

        #expect(monotonic == 2_000_000_007)
        #expect(wall != Date(timeIntervalSince1970: 10_000))
        #expect(signals.values.map(\.signal) == [.terminate, .kill])
    }

    @Test
    func processTreeGraceHandlesUptimeCrossingDeadlineBetweenReads() {
        let root = ProcessIdentity(pid: 121, startToken: "root")
        let snapshots = LockedSnapshots(Array(repeating: processSnapshot([(root, 1)]), count: 4))
        let signals = LockedSignals()
        let reads = LockedMonotonicReads([0, 1_999_999_999, 2_000_000_001, 2_000_000_001])

        _ = DirectProcessTree.terminate(
            rootPid: root.pid,
            rootIdentity: root,
            graceSeconds: 2,
            monotonicNow: reads.next,
            sleep: { _ in },
            snapshots: snapshots.next,
            signal: { identity, signal in
                signals.append(identity, signal)
                return true
            }
        )

        #expect(signals.values.map(\.signal) == [.terminate, .kill])
    }

    @Test(arguments: [
        (0.0, UInt64(0)),
        (-1.0, UInt64(0)),
        (Double.nan, UInt64(0)),
        (-Double.infinity, UInt64(0)),
        (Double.infinity, UInt64.max),
        (18_446_744_073.0, UInt64(18_446_744_073_000_000_000)),
        (18_446_744_073.5, UInt64(18_446_744_073_500_000_000)),
        (18_446_744_073.75, UInt64.max),
        (18_446_744_074.0, UInt64.max),
        (Double.greatestFiniteMagnitude, UInt64.max),
    ])
    func graceSecondsConvertToSaturatingNanoseconds(input: Double, expected: UInt64) {
        #expect(DirectProcessTree.graceNanoseconds(for: input) == expected)
    }

    @Test(arguments: [
        (UInt64(0), UInt64(0), UInt64(0)),
        (UInt64.max - 10, UInt64(10), UInt64.max),
        (UInt64.max - 10, UInt64(11), UInt64.max),
        (UInt64(42), UInt64.max, UInt64.max),
    ])
    func monotonicDeadlineAdditionSaturates(start: UInt64, grace: UInt64, expected: UInt64) {
        #expect(DirectProcessTree.saturatingDeadline(startingAt: start, graceNanoseconds: grace) == expected)
    }

    @Test
    func transientRootIdentityFailureRetriesAndStillTerminatesSafely() async throws {
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let attempts = Task4LockedValue(0)
        let runner = ProcessRunner(seams: ProcessRunnerSeams(identityProvider: { pid in
            let attempt = attempts.withValue { value -> Int in
                value += 1
                return value
            }
            return attempt < 3 ? nil : DirectProcessTree.identity(of: pid)
        }))
        let started = Task4LockedValue<Int32?>(nil)

        do {
            _ = try await runner.run(
                "/bin/sleep",
                ["30"],
                timeoutMs: 100,
                onStart: { pid in
                    janitor.register(pid)
                    started.withValue { $0 = pid }
                }
            )
            Issue.record("Expected timeout")
        } catch let error as ProcessRunnerError {
            guard case .timedOut = error else {
                Issue.record("Expected timedOut, got \(error)")
                return
            }
        }

        let root = try #require(started.value)
        #expect(attempts.value >= 3)
        #expect(await eventuallyGone(root))
        #expect(janitor.registrationFailures.isEmpty)
    }

    @Test
    func permanentRootIdentityFailureReturnsUnsafeErrorAndSupervisesNaturalExit() async throws {
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let started = Task4LockedValue<Int32?>(nil)
        let start = ContinuousClock.now
        let runner = ProcessRunner(seams: ProcessRunnerSeams(identityProvider: { _ in nil }))

        do {
            _ = try await runner.run(
                "/bin/sleep",
                ["0.5"],
                timeoutMs: 50,
                onStart: { pid in
                    janitor.register(pid)
                    started.withValue { $0 = pid }
                }
            )
            Issue.record("Expected unsafeToTerminate")
        } catch let error as ProcessRunnerError {
            guard case .unsafeToTerminate = error else {
                Issue.record("Expected unsafeToTerminate, got \(error)")
                return
            }
        }

        let root = try #require(started.value)
        #expect(start.duration(to: .now) < .milliseconds(300))
        #expect(DirectProcessTree.identity(of: root) != nil)
        #expect(await eventuallyGone(root))
        #expect(janitor.registrationFailures.isEmpty)
    }

    @Test
    func permanentRootRevalidationFailureNeverSignalsAndReturnsUnsafeError() async throws {
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let started = Task4LockedValue<Int32?>(nil)
        let attempts = Task4LockedValue(0)
        let runner = ProcessRunner(seams: ProcessRunnerSeams(identityProvider: { pid in
            let attempt = attempts.withValue { value -> Int in
                value += 1
                return value
            }
            return attempt == 1 ? DirectProcessTree.identity(of: pid) : nil
        }))

        do {
            _ = try await runner.run(
                "/bin/sleep",
                ["0.5"],
                timeoutMs: 50,
                onStart: { pid in
                    janitor.register(pid)
                    started.withValue { $0 = pid }
                }
            )
            Issue.record("Expected unsafeToTerminate")
        } catch let error as ProcessRunnerError {
            guard case .unsafeToTerminate = error else {
                Issue.record("Expected unsafeToTerminate, got \(error)")
                return
            }
        }

        let root = try #require(started.value)
        #expect(DirectProcessTree.identity(of: root) != nil)
        #expect(await eventuallyGone(root))
        #expect(janitor.registrationFailures.isEmpty)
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
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let bytes = 256 * 1_024
        let result = try ProcessRunner.runSyncResult(
            "/bin/sh",
            ["-c", "(/usr/bin/head -c \(bytes) /dev/zero | /usr/bin/tr '\\0' S) & (/usr/bin/head -c \(bytes) /dev/zero | /usr/bin/tr '\\0' E >&2) & wait"],
            timeoutMs: 5_000,
            captureLimit: ProcessCaptureLimit(stdoutBytes: bytes + 1, stderrBytes: bytes + 1)
        )
        #expect(result.stdout == String(repeating: "S", count: bytes))
        #expect(result.stderr == String(repeating: "E", count: bytes))

        let chunk = String(repeating: "X", count: 1_024)
        #expect(throws: ProcessRunnerError.self) {
            _ = try ProcessRunner.runSyncResult(
                "/bin/sh",
                ["-c", "trap '' TERM; i=0; while [ $i -lt 64 ]; do printf '\(chunk)'; i=$((i+1)); done"],
                timeoutMs: 5_000,
                captureLimit: ProcessCaptureLimit(stdoutBytes: 1_024, stderrBytes: 1_024),
                onStart: janitor.register
            )
        }
        #expect(janitor.registrationFailures.isEmpty)
    }

    @Test
    func synchronousRunnerTimeoutTerminatesItsValidatedProcess() throws {
        let janitor = ExactProcessFixtureJanitor()
        defer { janitor.cleanup() }
        let start = ContinuousClock.now
        #expect(throws: ProcessRunnerError.self) {
            _ = try ProcessRunner.runSyncResult(
                "/bin/sleep",
                ["30"],
                timeoutMs: 100,
                onStart: janitor.register
            )
        }
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(janitor.registrationFailures.isEmpty)
    }

    @Test
    func cancellationWinsWhenItPrecedesInjectedLaunchFailure() async {
        let gate = LaunchPreparationGate()
        let runner = ProcessRunner(seams: ProcessRunnerSeams(processLauncher: { _ in
            gate.pause()
            throw InjectedLaunchFailure()
        }))
        let task = Task { try await runner.run("/usr/bin/true", []) }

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
    }

    @Test
    func launchFailureWinsWhenItPrecedesConcurrentCancellation() async {
        let recorded = LaunchPreparationGate()
        let runner = ProcessRunner(seams: ProcessRunnerSeams(
            processLauncher: { _ in throw InjectedLaunchFailure() },
            afterLaunchFailureRecorded: recorded.pause
        ))
        let task = Task { try await runner.run("/usr/bin/true", []) }

        #expect(recorded.waitUntilEntered())
        task.cancel()
        recorded.resume()
        do {
            _ = try await task.value
            Issue.record("Expected failedToStart")
        } catch let error as ProcessRunnerError {
            guard case .failedToStart = error else {
                Issue.record("Expected failedToStart, got \(error)")
                return
            }
        } catch {
            Issue.record("Expected failedToStart, got \(error)")
        }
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

private final class FirstInspectorGate: @unchecked Sendable {
    private let lock = NSLock()
    private let paused = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private var hasPaused = false

    func pauseFirst(_ stream: ProcessOutputStream) {
        let shouldPause = lock.withLock { () -> Bool in
            guard !hasPaused else { return false }
            hasPaused = true
            return true
        }
        guard shouldPause else { return }
        paused.signal()
        release.wait()
    }

    func waitUntilPaused() -> Bool { paused.wait(timeout: .now() + 2) == .success }
    func resume() { release.signal() }
}

private final class CrossStreamHandlerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let stdoutEntered = DispatchSemaphore(value: 0)
    private let stderrEntered = DispatchSemaphore(value: 0)
    private var stdoutStorage = ""
    private var stderrStorage = ""
    private var timedOut = false

    var stdout: String { lock.withLock { stdoutStorage } }
    var stderr: String { lock.withLock { stderrStorage } }
    var waitTimedOut: Bool { lock.withLock { timedOut } }

    func handle(_ stream: ProcessOutputStream, _ chunk: String) {
        let other: DispatchSemaphore
        switch stream {
        case .stdout:
            lock.withLock { stdoutStorage += chunk }
            stdoutEntered.signal()
            other = stderrEntered
        case .stderr:
            lock.withLock { stderrStorage += chunk }
            stderrEntered.signal()
            other = stdoutEntered
        }
        if other.wait(timeout: .now() + 0.25) != .success {
            lock.withLock { timedOut = true }
        }
    }
}

private struct InjectedLaunchFailure: Error {}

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

private final class LockedMonotonicReads: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64]
    private var index = 0
    init(_ values: [UInt64]) { self.values = values }
    func next() -> UInt64 {
        lock.withLock {
            let value = values[min(index, values.count - 1)]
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
