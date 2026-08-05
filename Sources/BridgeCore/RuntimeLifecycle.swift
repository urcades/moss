import Darwin
import Foundation

public final class RuntimeTerminationController: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false

    public init() {}

    public var isTerminationRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    public func requestTermination() {
        lock.lock()
        requested = true
        lock.unlock()
    }
}

public typealias RuntimeLoopSleep = (_ nanoseconds: UInt64) async throws -> Void

/// Runs a long-lived process loop until an explicit termination request,
/// iteration-directed stop, or task cancellation. Cancellation is an orderly
/// exit; all other iteration failures escape to the executable boundary.
public func runOrderlyRuntimeLoop(
    termination: RuntimeTerminationController,
    sleep: RuntimeLoopSleep = { try await Task.sleep(nanoseconds: $0) },
    iteration: () async throws -> UInt64?
) async throws {
    while !termination.isTerminationRequested && !Task.isCancelled {
        do {
            guard let delay = try await iteration() else { return }
            guard !termination.isTerminationRequested && !Task.isCancelled else { return }
            try await sleep(delay)
        } catch is CancellationError {
            return
        }
    }
}

/// Owns the only clean-shutdown forced flush for helper and broker process
/// composition. A thrown runtime failure deliberately bypasses the flush.
@discardableResult
@MainActor
public func runRuntimeMetricsLifecycle<Result>(
    metrics: any RuntimeMetricsRecording,
    operation: () async throws -> Result
) async rethrows -> Result {
    let result = try await operation()
    metrics.flushForCleanShutdown()
    return result
}

/// Measures the same tick operation used by `BridgeService`. The aggregate
/// update and periodic-flush check happen even when a tick throws, while the
/// result and error semantics remain unchanged.
@discardableResult
public func measureBridgeRuntimeTick(
    metrics: any RuntimeMetricsRecording,
    uptimeNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
    operation: () async throws -> Bool
) async rethrows -> Bool {
    let startedAt = uptimeNanoseconds()
    var meaningful = false
    defer {
        metrics.recordTick(
            meaningful: meaningful,
            durationNanoseconds: uptimeNanoseconds() &- startedAt
        )
        metrics.flushIfDue()
    }
    meaningful = try await operation()
    return meaningful
}

public final class RuntimeTerminationSignalObserver: @unchecked Sendable {
    private let sources: [DispatchSourceSignal]

    public init(
        termination: RuntimeTerminationController,
        signals: [Int32] = [SIGTERM, SIGINT]
    ) {
        sources = signals.map { signalNumber in
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global(qos: .utility))
            source.setEventHandler { termination.requestTermination() }
            source.resume()
            return source
        }
    }

    public func cancel() {
        sources.forEach { $0.cancel() }
    }

    deinit {
        cancel()
    }
}
