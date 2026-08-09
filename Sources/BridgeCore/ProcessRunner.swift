import Darwin
import Foundation

internal enum ProcessTimeoutPolicy {
    static let sqliteCompatibilityMilliseconds = 10_000
    static let textAppleScriptMilliseconds = 30_000
    static let attachmentAppleScriptMilliseconds = 60_000
    static let imageConversionMilliseconds = 20_000
}

package struct ProcessCaptureLimit: Equatable, Sendable {
    package static let `default` = ProcessCaptureLimit(stdoutBytes: 8 * 1_024 * 1_024, stderrBytes: 8 * 1_024 * 1_024)

    package var stdoutBytes: Int
    package var stderrBytes: Int

    package init(stdoutBytes: Int = 8 * 1_024 * 1_024, stderrBytes: Int = 8 * 1_024 * 1_024) {
        self.stdoutBytes = max(1, stdoutBytes)
        self.stderrBytes = max(1, stderrBytes)
    }
}

package struct ProcessResult: Equatable, Sendable {
    package var stdout: String
    package var stderr: String
    package var exitCode: Int32
    package var stdoutTruncated: Bool
    package var stderrTruncated: Bool
    package var stdoutObservedBytes: Int
    package var stderrObservedBytes: Int
    package var stdoutRetainedBytes: Int
    package var stderrRetainedBytes: Int

    package init(
        stdout: String,
        stderr: String,
        exitCode: Int32,
        stdoutTruncated: Bool = false,
        stderrTruncated: Bool = false,
        stdoutObservedBytes: Int? = nil,
        stderrObservedBytes: Int? = nil,
        stdoutRetainedBytes: Int? = nil,
        stderrRetainedBytes: Int? = nil
    ) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
        self.stdoutObservedBytes = stdoutObservedBytes ?? stdout.utf8.count
        self.stderrObservedBytes = stderrObservedBytes ?? stderr.utf8.count
        self.stdoutRetainedBytes = stdoutRetainedBytes ?? stdout.utf8.count
        self.stderrRetainedBytes = stderrRetainedBytes ?? stderr.utf8.count
    }

    package var truncationDescription: String? {
        var descriptions: [String] = []
        if stdoutTruncated {
            descriptions.append("stdout truncated: retained \(stdoutRetainedBytes) of \(stdoutObservedBytes) bytes")
        }
        if stderrTruncated {
            descriptions.append("stderr truncated: retained \(stderrRetainedBytes) of \(stderrObservedBytes) bytes")
        }
        return descriptions.isEmpty ? nil : descriptions.joined(separator: "; ")
    }
}

package enum ProcessRunnerError: Error, CustomStringConvertible, Sendable {
    case failedToStart(String)
    case timedOut(String)
    case unsafeToTerminate(String)
    case outputLimitExceeded(String, ProcessResult)
    case blocked(String, ProcessResult)
    case nonZero(String, ProcessResult)

    package var description: String {
        switch self {
        case .failedToStart(let message), .timedOut(let message), .unsafeToTerminate(let message):
            return message
        case .outputLimitExceeded(let message, let result),
             .blocked(let message, let result),
             .nonZero(let message, let result):
            let detail = [result.truncationDescription, result.stdout, result.stderr]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return detail.isEmpty ? message : "\(message): \(detail)"
        }
    }
}

package enum ProcessOutputStream: Hashable, Sendable {
    case stdout
    case stderr
}

internal struct ProcessInvocation: Equatable, Sendable {
    var executable: String
    var arguments: [String]
    var cwd: String?
    var timeoutMs: Int?
}

package typealias ProcessOutputInspector = @Sendable (_ recentOutput: String) -> String?
package typealias ProcessOutputHandler = @Sendable (_ stream: ProcessOutputStream, _ chunk: String) -> Void
package typealias ProcessStartHandler = @Sendable (_ processIdentifier: Int32) -> Void
internal typealias ProcessCommandObserver = @Sendable (_ invocation: ProcessInvocation) -> Void

internal struct ProcessRunnerSeams: @unchecked Sendable {
    var identityProvider: @Sendable (Int32) -> ProcessIdentity?
    var processLauncher: @Sendable (Process) throws -> Void
    var afterLaunchFailureRecorded: @Sendable () -> Void
    var beforeInspectorInvocation: @Sendable (ProcessOutputStream) -> Void

    init(
        identityProvider: @escaping @Sendable (Int32) -> ProcessIdentity? = { DirectProcessTree.identity(of: $0) },
        processLauncher: @escaping @Sendable (Process) throws -> Void = { try $0.run() },
        afterLaunchFailureRecorded: @escaping @Sendable () -> Void = {},
        beforeInspectorInvocation: @escaping @Sendable (ProcessOutputStream) -> Void = { _ in }
    ) {
        self.identityProvider = identityProvider
        self.processLauncher = processLauncher
        self.afterLaunchFailureRecorded = afterLaunchFailureRecorded
        self.beforeInspectorInvocation = beforeInspectorInvocation
    }

    static let production = ProcessRunnerSeams()
}

@discardableResult
internal func runSQLiteCompatibilityQuery(
    _ arguments: [String],
    runner: ProcessRunner = ProcessRunner()
) async throws -> ProcessResult {
    try await runner.run(
        "/usr/bin/sqlite3",
        arguments,
        timeoutMs: ProcessTimeoutPolicy.sqliteCompatibilityMilliseconds
    )
}

@discardableResult
internal func runSQLiteCompatibilityQuerySync(
    _ arguments: [String],
    runner: ProcessRunner = ProcessRunner()
) throws -> String {
    try runner.runSync(
        "/usr/bin/sqlite3",
        arguments,
        timeoutMs: ProcessTimeoutPolicy.sqliteCompatibilityMilliseconds
    )
}

package final class ProcessRunner: @unchecked Sendable {
    private let metrics: any RuntimeMetricsRecording
    private let readChunkSize: Int
    private let commandObserver: ProcessCommandObserver?
    private let seams: ProcessRunnerSeams

    package init(metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current) {
        self.metrics = metrics
        self.readChunkSize = 64 * 1_024
        self.commandObserver = nil
        self.seams = .production
    }

    internal init(
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current,
        readChunkSize: Int
    ) {
        self.metrics = metrics
        self.readChunkSize = max(1, readChunkSize)
        self.commandObserver = nil
        self.seams = .production
    }

    internal init(
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current,
        readChunkSize: Int = 64 * 1_024,
        commandObserver: @escaping ProcessCommandObserver
    ) {
        self.metrics = metrics
        self.readChunkSize = max(1, readChunkSize)
        self.commandObserver = commandObserver
        self.seams = .production
    }

    internal init(
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current,
        readChunkSize: Int = 64 * 1_024,
        commandObserver: ProcessCommandObserver? = nil,
        seams: ProcessRunnerSeams
    ) {
        self.metrics = metrics
        self.readChunkSize = max(1, readChunkSize)
        self.commandObserver = commandObserver
        self.seams = seams
    }

    package func run(
        _ executable: String,
        _ arguments: [String],
        cwd: String? = nil,
        stdin: String? = nil,
        timeoutMs: Int? = nil,
        outputInspector: ProcessOutputInspector? = nil,
        outputHandler: ProcessOutputHandler? = nil,
        onStart: ProcessStartHandler? = nil,
        captureLimit: ProcessCaptureLimit = .default
    ) async throws -> ProcessResult {
        if Task.isCancelled { throw CancellationError() }
        if URL(fileURLWithPath: executable).lastPathComponent == "sqlite3" {
            metrics.recordSQLiteQuery(mode: .cli)
        }
        let execution = ProcessExecution(identityProvider: seams.identityProvider)
        return try await withTaskCancellationHandler {
            try await Task.detached {
                try Self.runBlocking(
                    executable,
                    arguments,
                    cwd: cwd,
                    stdin: stdin,
                    timeoutMs: timeoutMs,
                    outputInspector: outputInspector,
                    outputHandler: outputHandler,
                    onStart: onStart,
                    captureLimit: captureLimit,
                    readChunkSize: self.readChunkSize,
                    metrics: self.metrics,
                    commandObserver: self.commandObserver,
                    seams: self.seams,
                    execution: execution,
                    rejectNonZero: true,
                    trimOutput: false
                )
            }.value
        } onCancel: {
            execution.request(.cancelled)
        }
    }

    private static func runBlocking(
        _ executable: String,
        _ arguments: [String],
        cwd: String?,
        stdin: String?,
        timeoutMs: Int?,
        outputInspector: ProcessOutputInspector?,
        outputHandler: ProcessOutputHandler?,
        onStart: ProcessStartHandler?,
        captureLimit: ProcessCaptureLimit,
        readChunkSize: Int,
        metrics: any RuntimeMetricsRecording,
        commandObserver: ProcessCommandObserver?,
        seams: ProcessRunnerSeams,
        execution: ProcessExecution,
        rejectNonZero: Bool,
        trimOutput: Bool
    ) throws -> ProcessResult {
        try execution.throwIfCancelledBeforeLaunch()

        let process = Process()
        if executable.contains("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
        }
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let inputPipe = stdin == nil ? nil : Pipe()
        if let inputPipe { process.standardInput = inputPipe }

        let collector = ProcessOutputCollector(
            limit: captureLimit,
            inspector: outputInspector,
            handler: outputHandler,
            beforeInspectorInvocation: seams.beforeInspectorInvocation,
            terminalRequest: { reason in execution.request(reason) }
        )
        commandObserver?(ProcessInvocation(executable: executable, arguments: arguments, cwd: cwd, timeoutMs: timeoutMs))
        try execution.throwIfCancelledBeforeLaunch()
        process.terminationHandler = { _ in execution.rootDidExit() }

        do {
            try seams.processLauncher(process)
        } catch {
            let message = "Failed to start \(executable): \(error.localizedDescription)"
            let winner = execution.recordLaunchFailure(message)
            seams.afterLaunchFailureRecorded()
            if winner == .cancelled { throw CancellationError() }
            if case .launchFailure(let winningMessage) = winner {
                throw ProcessRunnerError.failedToStart(winningMessage)
            }
            throw ProcessRunnerError.failedToStart(message)
        }
        metrics.recordProcessLaunch()
        let completion = ProcessRunCompletion()
        execution.attachCompletion(completion)
        let rootIdentity = acquireProcessIdentity(process.processIdentifier, using: seams.identityProvider)
        execution.didLaunch(process, rootIdentity: rootIdentity)

        let drainGroup = DispatchGroup()
        startDrain(
            stdoutPipe.fileHandleForReading,
            stream: .stdout,
            chunkSize: readChunkSize,
            collector: collector,
            group: drainGroup,
            onEOF: { execution.streamDidReachEOF(.stdout) }
        )
        startDrain(
            stderrPipe.fileHandleForReading,
            stream: .stderr,
            chunkSize: readChunkSize,
            collector: collector,
            group: drainGroup,
            onEOF: { execution.streamDidReachEOF(.stderr) }
        )

        if let timeoutMs, timeoutMs > 0 {
            if rootIdentity == nil {
                execution.refuseUnsafeRootIdentity(process.processIdentifier)
            } else {
                execution.scheduleTimeout(milliseconds: timeoutMs)
            }
        }
        onStart?(process.processIdentifier)

        if let stdin, let inputPipe {
            inputPipe.fileHandleForWriting.write(Data(stdin.utf8))
            try? inputPipe.fileHandleForWriting.close()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            process.waitUntilExit()
            drainGroup.wait()
            collector.finish()
            execution.processDidExit()
            execution.waitForCleanup()

            var result = collector.result(exitCode: process.terminationStatus)
            if trimOutput {
                result.stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                result.stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                result.stdoutRetainedBytes = result.stdout.utf8.count
                result.stderrRetainedBytes = result.stderr.utf8.count
            }
            metrics.recordProcessOutput(
                stdoutBytes: result.stdoutObservedBytes,
                stderrBytes: result.stderrObservedBytes
            )
            completion.complete(result)
        }

        let result: ProcessResult
        switch completion.wait() {
        case .completed(let completed): result = completed
        case .unsafeToTerminate(let message):
            throw ProcessRunnerError.unsafeToTerminate(message)
        }

        switch execution.terminalReason {
        case .cancelled:
            throw CancellationError()
        case .timeout(let milliseconds):
            metrics.recordProcessTimeout()
            throw ProcessRunnerError.timedOut("\(executable) timed out after \(milliseconds)ms")
        case .blocked(let message):
            throw ProcessRunnerError.blocked(message, result)
        case .outputLimit:
            throw ProcessRunnerError.outputLimitExceeded(
                "\(executable) exceeded its bounded output capture (\(result.truncationDescription ?? "output truncated"))",
                result
            )
        case .launchFailure(let message):
            throw ProcessRunnerError.failedToStart(message)
        case .none, .ordinaryExit:
            break
        }

        if rejectNonZero, process.terminationStatus != 0 {
            throw ProcessRunnerError.nonZero("\(executable) exited with code \(process.terminationStatus)", result)
        }
        return result
    }

    private static func startDrain(
        _ handle: FileHandle,
        stream: ProcessOutputStream,
        chunkSize: Int,
        collector: ProcessOutputCollector,
        group: DispatchGroup,
        onEOF: @escaping @Sendable () -> Void
    ) {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                onEOF()
                group.leave()
            }
            let descriptor = handle.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            while true {
                let count = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(descriptor, bytes.baseAddress, chunkSize)
                }
                if count > 0 {
                    collector.consume(Data(buffer.prefix(count)), stream: stream)
                } else if count == 0 {
                    break
                } else if errno != EINTR {
                    break
                }
            }
        }
    }

    /// Synchronous run for call sites that cannot await (doctor probes and
    /// cleanup signalling). Non-zero exit remains caller-inspected behavior.
    package func runSync(
        _ executable: String,
        _ arguments: [String],
        timeoutMs: Int? = ProcessTimeoutPolicy.sqliteCompatibilityMilliseconds,
        captureLimit: ProcessCaptureLimit = .default
    ) throws -> String {
        if URL(fileURLWithPath: executable).lastPathComponent == "sqlite3" {
            metrics.recordSQLiteQuery(mode: .cli)
        }
        return try Self.runSyncResult(
            executable,
            arguments,
            timeoutMs: timeoutMs,
            captureLimit: captureLimit,
            metrics: metrics,
            readChunkSize: readChunkSize,
            commandObserver: commandObserver
        ).stdout
    }

    static func runSyncResult(
        _ executable: String,
        _ arguments: [String],
        timeoutMs: Int?,
        captureLimit: ProcessCaptureLimit = .default,
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current,
        readChunkSize: Int = 64 * 1_024,
        commandObserver: ProcessCommandObserver? = nil,
        onStart: ProcessStartHandler? = nil,
        seams: ProcessRunnerSeams = .production
    ) throws -> ProcessResult {
        try runBlocking(
            executable,
            arguments,
            cwd: nil,
            stdin: nil,
            timeoutMs: timeoutMs,
            outputInspector: nil,
            outputHandler: nil,
            onStart: onStart,
            captureLimit: captureLimit,
            readChunkSize: readChunkSize,
            metrics: metrics,
            commandObserver: commandObserver,
            seams: seams,
            execution: ProcessExecution(identityProvider: seams.identityProvider),
            rejectNonZero: false,
            trimOutput: true
        )
    }
}

private func acquireProcessIdentity(
    _ pid: Int32,
    using provider: @Sendable (Int32) -> ProcessIdentity?
) -> ProcessIdentity? {
    for attempt in 0..<3 {
        if let identity = provider(pid), identity.pid == pid { return identity }
        if attempt < 2 { Thread.sleep(forTimeInterval: 0.005) }
    }
    return nil
}

private enum ProcessTerminalReason: Equatable {
    case ordinaryExit
    case launchFailure(String)
    case timeout(Int)
    case cancelled
    case blocked(String)
    case outputLimit

    var requiresTermination: Bool {
        switch self {
        case .ordinaryExit, .launchFailure: false
        default: true
        }
    }
}

private final class ProcessExecution: @unchecked Sendable {
    private let lock = NSLock()
    private let cleanupGroup = DispatchGroup()
    private var process: Process?
    private var rootIdentity: ProcessIdentity?
    private var treeTracker: ProcessTreeTracker?
    private var treeSeed: ProcessTreeSeed?
    private var reason: ProcessTerminalReason?
    private var timeoutTimer: DispatchSourceTimer?
    private var cleanupScheduled = false
    private var rootExited = false
    private var drainedStreams: Set<ProcessOutputStream> = []
    private let identityProvider: @Sendable (Int32) -> ProcessIdentity?
    private var completion: ProcessRunCompletion?

    init(identityProvider: @escaping @Sendable (Int32) -> ProcessIdentity?) {
        self.identityProvider = identityProvider
    }

    var terminalReason: ProcessTerminalReason? { lock.withLock { reason } }

    func throwIfCancelledBeforeLaunch() throws {
        if lock.withLock({ reason == .cancelled }) { throw CancellationError() }
    }

    func didLaunch(_ process: Process, rootIdentity: ProcessIdentity?) {
        let tracker = rootIdentity.map { identity -> ProcessTreeTracker in
            let tracker = ProcessTreeTracker(rootIdentity: identity)
            tracker.start()
            return tracker
        }
        var shouldTerminate = false
        lock.lock()
        self.process = process
        self.rootIdentity = rootIdentity
        self.treeTracker = tracker
        if reason?.requiresTermination == true, process.isRunning {
            shouldTerminate = scheduleCleanupLocked()
        }
        lock.unlock()
        if shouldTerminate { startCleanup(process: process, rootIdentity: rootIdentity, tracker: tracker) }
    }

    func recordLaunchFailure(_ message: String) -> ProcessTerminalReason {
        lock.withLock {
            if reason == nil { reason = .launchFailure(message) }
            timeoutTimer?.cancel()
            timeoutTimer = nil
            return reason ?? .launchFailure(message)
        }
    }

    func attachCompletion(_ completion: ProcessRunCompletion) {
        lock.withLock { self.completion = completion }
    }

    func scheduleTimeout(milliseconds: Int) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + .milliseconds(milliseconds))
        timer.setEventHandler { [weak self] in self?.request(.timeout(milliseconds)) }
        timer.resume()
        lock.withLock {
            if reason == nil {
                timeoutTimer = timer
            } else {
                timer.cancel()
            }
        }
    }

    func request(_ requested: ProcessTerminalReason) {
        var cleanup: (Process, ProcessIdentity?, ProcessTreeTracker?)?
        lock.lock()
        if reason == nil {
            reason = requested
            timeoutTimer?.cancel()
            timeoutTimer = nil
            if requested.requiresTermination, let process, scheduleCleanupLocked() {
                cleanup = (process, rootIdentity, treeTracker)
            }
        }
        lock.unlock()
        if let cleanup { startCleanup(process: cleanup.0, rootIdentity: cleanup.1, tracker: cleanup.2) }
    }

    func rootDidExit() {
        let tracker = lock.withLock { treeTracker }
        let seed = tracker?.stopAndSeed()
        lock.withLock {
            if let seed { treeSeed = seed }
            rootExited = true
            recordOrdinaryExitIfCompleteLocked()
        }
    }

    func streamDidReachEOF(_ stream: ProcessOutputStream) {
        lock.withLock {
            drainedStreams.insert(stream)
            recordOrdinaryExitIfCompleteLocked()
        }
    }

    func processDidExit() {
        let tracker = lock.withLock { () -> ProcessTreeTracker? in
            if reason == nil { reason = .ordinaryExit }
            timeoutTimer?.cancel()
            timeoutTimer = nil
            return treeTracker
        }
        if let seed = tracker?.stopAndSeed() {
            lock.withLock { treeSeed = treeSeed ?? seed }
        }
    }

    func waitForCleanup() { cleanupGroup.wait() }

    func refuseUnsafeRootIdentity(_ pid: Int32) {
        reportUnsafeToTerminate(pid: pid)
    }

    private func scheduleCleanupLocked() -> Bool {
        guard !cleanupScheduled else { return false }
        cleanupScheduled = true
        cleanupGroup.enter()
        return true
    }

    private func recordOrdinaryExitIfCompleteLocked() {
        guard rootExited,
              drainedStreams == Set([ProcessOutputStream.stdout, .stderr]),
              reason == nil else { return }
        reason = .ordinaryExit
        timeoutTimer?.cancel()
        timeoutTimer = nil
    }

    private func startCleanup(
        process: Process,
        rootIdentity: ProcessIdentity?,
        tracker: ProcessTreeTracker?
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { cleanupGroup.leave() }
            let validatedRoot = rootIdentity ?? acquireProcessIdentity(process.processIdentifier, using: identityProvider)
            guard let validatedRoot else {
                reportUnsafeToTerminate(pid: process.processIdentifier)
                return
            }
            let preservedSeed = lock.withLock { treeSeed }
            let cleanupSeed = preservedSeed ?? tracker?.stopAndSeed()
            let rootWasGoneBeforeTermination = lock.withLock { rootExited } || !process.isRunning
            let status = DirectProcessTree.terminate(
                rootPid: process.processIdentifier,
                rootIdentity: validatedRoot,
                seed: cleanupSeed,
                graceSeconds: 2,
                signal: { identity, signal in
                    DirectProcessTree.signalIfIdentityMatches(
                        identity,
                        signal: signal,
                        identity: identityProvider
                    )
                }
            )
            if case .unsafeToTerminate(let pid) = status {
                reportUnsafeToTerminate(pid: pid)
            } else if shouldReportUnattributedPipeHolder(
                rootWasGoneBeforeTermination: rootWasGoneBeforeTermination,
                rootPid: process.processIdentifier,
                seed: cleanupSeed
            ) {
                reportUnsafeToTerminate(pid: process.processIdentifier)
            }
        }
    }

    private func shouldReportUnattributedPipeHolder(
        rootWasGoneBeforeTermination: Bool,
        rootPid: Int32,
        seed: ProcessTreeSeed?
    ) -> Bool {
        let completion = lock.withLock { self.completion }
        let capturedDescendant = seed?.identities.keys.contains { $0 != rootPid } ?? false
        return rootWasGoneBeforeTermination
            && !capturedDescendant
            && completion?.isPending == true
    }

    private func reportUnsafeToTerminate(pid: Int32) {
        let completion = lock.withLock { self.completion }
        completion?.failUnsafeToTerminate(
            "Refused to terminate PID \(pid) because its exact process identity was unavailable or changed"
        )
    }
}

private enum ProcessRunCompletionValue {
    case completed(ProcessResult)
    case unsafeToTerminate(String)
}

private final class ProcessRunCompletion: @unchecked Sendable {
    private let condition = NSCondition()
    private var value: ProcessRunCompletionValue?

    var isPending: Bool {
        condition.lock()
        let pending = value == nil
        condition.unlock()
        return pending
    }

    func complete(_ result: ProcessResult) {
        resolve(.completed(result))
    }

    func failUnsafeToTerminate(_ message: String) {
        resolve(.unsafeToTerminate(message))
    }

    func wait() -> ProcessRunCompletionValue {
        condition.lock()
        while value == nil { condition.wait() }
        let resolved = value!
        condition.unlock()
        return resolved
    }

    private func resolve(_ resolved: ProcessRunCompletionValue) {
        condition.lock()
        if value == nil {
            value = resolved
            condition.broadcast()
        }
        condition.unlock()
    }
}

private final class ProcessOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let inspectorLock = NSLock()
    private let limit: ProcessCaptureLimit
    private let inspector: ProcessOutputInspector?
    private let handler: ProcessOutputHandler?
    private let beforeInspectorInvocation: @Sendable (ProcessOutputStream) -> Void
    private let terminalRequest: @Sendable (ProcessTerminalReason) -> Void
    private var stdout = StreamCapture()
    private var stderr = StreamCapture()

    init(
        limit: ProcessCaptureLimit,
        inspector: ProcessOutputInspector?,
        handler: ProcessOutputHandler?,
        beforeInspectorInvocation: @escaping @Sendable (ProcessOutputStream) -> Void,
        terminalRequest: @escaping @Sendable (ProcessTerminalReason) -> Void
    ) {
        self.limit = limit
        self.inspector = inspector
        self.handler = handler
        self.beforeInspectorInvocation = beforeInspectorInvocation
        self.terminalRequest = terminalRequest
    }

    func consume(_ data: Data, stream: ProcessOutputStream) {
        var handlerText = ""
        var recent = ""
        var exceeded = false
        var inspectorMessage: String?
        if inspector != nil { inspectorLock.lock() }
        lock.lock()
        switch stream {
        case .stdout:
            exceeded = stdout.append(data, limit: limit.stdoutBytes)
            if handler != nil { handlerText = stdout.decoder.consume(data) }
        case .stderr:
            exceeded = stderr.append(data, limit: limit.stderrBytes)
            if handler != nil { handlerText = stderr.decoder.consume(data) }
        }
        if inspector != nil { recent = recentCombinedLocked(maxBytes: 64 * 1_024) }
        lock.unlock()

        if let inspector {
            beforeInspectorInvocation(stream)
            inspectorMessage = inspector(recent)
            inspectorLock.unlock()
        }
        if !handlerText.isEmpty { handler?(stream, handlerText) }
        if exceeded { terminalRequest(.outputLimit) }
        if let inspectorMessage { terminalRequest(.blocked(inspectorMessage)) }
    }

    func finish() {
        var stdoutTail = ""
        var stderrTail = ""
        if handler != nil {
            lock.withLock {
                stdoutTail = stdout.decoder.finish()
                stderrTail = stderr.decoder.finish()
            }
        }
        if !stdoutTail.isEmpty { handler?(.stdout, stdoutTail) }
        if !stderrTail.isEmpty { handler?(.stderr, stderrTail) }
    }

    func result(exitCode: Int32) -> ProcessResult {
        lock.withLock {
            let stdoutText = boundedDecodedString(stdout.retained, byteLimit: limit.stdoutBytes)
            let stderrText = boundedDecodedString(stderr.retained, byteLimit: limit.stderrBytes)
            return ProcessResult(
                stdout: stdoutText,
                stderr: stderrText,
                exitCode: exitCode,
                stdoutTruncated: stdout.observed > stdout.retained.count,
                stderrTruncated: stderr.observed > stderr.retained.count,
                stdoutObservedBytes: stdout.observed,
                stderrObservedBytes: stderr.observed,
                stdoutRetainedBytes: stdoutText.utf8.count,
                stderrRetainedBytes: stderrText.utf8.count
            )
        }
    }

    private func recentCombinedLocked(maxBytes: Int) -> String {
        let out = String(decoding: stdout.retained.suffix(maxBytes / 2), as: UTF8.self)
        let err = String(decoding: stderr.retained.suffix(maxBytes / 2), as: UTF8.self)
        return [out, err].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

private func boundedDecodedString(_ data: Data, byteLimit: Int) -> String {
    let decoded = String(decoding: data, as: UTF8.self)
    guard decoded.utf8.count > byteLimit else { return decoded }
    var retained = String.UnicodeScalarView()
    var retainedBytes = 0
    for scalar in decoded.unicodeScalars {
        let scalarBytes = scalar.utf8.count
        guard retainedBytes + scalarBytes <= byteLimit else { break }
        retained.append(scalar)
        retainedBytes += scalarBytes
    }
    return String(retained)
}

private struct StreamCapture {
    var retained = Data()
    var observed = 0
    var decoder = IncrementalUTF8Decoder()

    mutating func append(_ data: Data, limit: Int) -> Bool {
        observed += data.count
        let available = max(0, limit - retained.count)
        if available > 0 { retained.append(data.prefix(available)) }
        return observed > limit
    }
}

private struct IncrementalUTF8Decoder {
    private var pending: [UInt8] = []

    mutating func consume(_ data: Data) -> String {
        pending.append(contentsOf: data)
        return decode(terminal: false)
    }

    mutating func finish() -> String { decode(terminal: true) }

    private mutating func decode(terminal: Bool) -> String {
        var output = ""
        var index = 0
        while index < pending.count {
            let first = pending[index]
            let length: Int
            switch first {
            case 0x00...0x7f: length = 1
            case 0xc2...0xdf: length = 2
            case 0xe0...0xef: length = 3
            case 0xf0...0xf4: length = 4
            default:
                output.append("�")
                index += 1
                continue
            }
            guard pending.count - index >= length else { break }
            let candidate = Data(pending[index..<(index + length)])
            if let scalar = String(data: candidate, encoding: .utf8) {
                output.append(scalar)
                index += length
            } else {
                output.append("�")
                index += 1
            }
        }
        if index > 0 { pending.removeFirst(index) }
        if terminal, !pending.isEmpty {
            output.append(String(decoding: pending, as: UTF8.self))
            pending.removeAll(keepingCapacity: false)
        }
        return output
    }
}
