import Darwin
import Foundation

package final class RuntimeTerminationController: @unchecked Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Bool, Never>
        let timer: DispatchSourceTimer
    }

    private let lock = NSLock()
    private var requested = false
    private var waiters: [UUID: Waiter] = [:]

    package init() {}

    package var isTerminationRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    package func requestTermination() {
        lock.lock()
        guard !requested else {
            lock.unlock()
            return
        }
        requested = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    /// Suspends without polling until termination, timeout, or task
    /// cancellation. Every race removes one waiter under the lock before its
    /// timer is cancelled and its continuation is resumed.
    package func waitForTermination(timeoutNanoseconds: UInt64) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.setEventHandler { [weak self] in
                    self?.resolveWaiter(id: id, terminated: false)
                }

                lock.lock()
                if requested {
                    lock.unlock()
                    timer.cancel()
                    timer.resume()
                    continuation.resume(returning: true)
                    return
                }
                waiters[id] = Waiter(continuation: continuation, timer: timer)
                lock.unlock()

                let interval = Int(min(timeoutNanoseconds, UInt64(Int.max)))
                timer.schedule(deadline: .now() + .nanoseconds(interval))
                timer.resume()
                if Task.isCancelled {
                    resolveWaiter(id: id, terminated: false)
                }
            }
        } onCancel: {
            self.resolveWaiter(id: id, terminated: false)
        }
    }

    private func resolveWaiter(id: UUID, terminated: Bool) {
        lock.lock()
        guard let waiter = waiters.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        lock.unlock()
        waiter.timer.cancel()
        waiter.continuation.resume(returning: terminated)
    }
}

/// Runs a long-lived process loop until an explicit termination request,
/// iteration-directed stop, or task cancellation. Cancellation is an orderly
/// exit; all other iteration failures escape to the executable boundary.
package func runOrderlyRuntimeLoop(
    termination: RuntimeTerminationController,
    iteration: () async throws -> UInt64?
) async throws {
    while !termination.isTerminationRequested && !Task.isCancelled {
        do {
            guard let delay = try await iteration() else { return }
            guard !termination.isTerminationRequested && !Task.isCancelled else { return }
            let terminated = await termination.waitForTermination(timeoutNanoseconds: delay)
            guard !terminated && !Task.isCancelled else { return }
        } catch is CancellationError {
            return
        }
    }
}

/// Owns the only clean-shutdown forced flush for helper and broker process
/// composition. A thrown runtime failure deliberately bypasses the flush.
@discardableResult
@MainActor
package func runRuntimeMetricsLifecycle<Result>(
    metrics: any RuntimeMetricsRecording,
    operation: () async throws -> Result
) async rethrows -> Result {
    let result = try await operation()
    metrics.flushForCleanShutdown()
    return result
}

/// CLI composition seam: a command snapshot is forced only after dispatch
/// returns successfully. A thrown command remains a failed process run.
@discardableResult
@MainActor
package func runCLIRuntimeMetricsLifecycle<Result>(
    metrics: any RuntimeMetricsRecording,
    dispatch: () async throws -> Result
) async rethrows -> Result {
    try await runRuntimeMetricsLifecycle(metrics: metrics, operation: dispatch)
}

/// Measures the same tick operation used by `BridgeService`. The aggregate
/// update and periodic-flush check happen even when a tick throws, while the
/// result and error semantics remain unchanged.
@discardableResult
internal func measureBridgeRuntimeTick(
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

package final class RuntimeTerminationSignalObserver: @unchecked Sendable {
    private let sources: [DispatchSourceSignal]

    package init(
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

    package func cancel() {
        sources.forEach { $0.cancel() }
    }

    deinit {
        cancel()
    }
}
