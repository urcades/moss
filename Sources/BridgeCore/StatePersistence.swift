import Foundation

internal enum StateSaveUrgency: Sendable {
    case critical
    case noncritical
}

internal protocol StatePersistenceScheduledTask: AnyObject, Sendable {
    func cancel()
}

internal protocol StatePersistenceScheduling: Sendable {
    func schedule(
        after delay: TimeInterval,
        _ action: @escaping @Sendable () -> Void
    ) -> any StatePersistenceScheduledTask
}

private final class DispatchStatePersistenceTask: StatePersistenceScheduledTask, @unchecked Sendable {
    private let workItem: DispatchWorkItem
    init(_ workItem: DispatchWorkItem) { self.workItem = workItem }
    func cancel() { workItem.cancel() }
}

internal final class DispatchStatePersistenceScheduler: StatePersistenceScheduling, @unchecked Sendable {
    private let queue: DispatchQueue
    internal init(queue: DispatchQueue = DispatchQueue(label: "MessagesCodexBridge.state-persistence")) {
        self.queue = queue
    }
    internal func schedule(
        after delay: TimeInterval,
        _ action: @escaping @Sendable () -> Void
    ) -> any StatePersistenceScheduledTask {
        let item = DispatchWorkItem(block: action)
        queue.asyncAfter(deadline: .now() + delay, execute: item)
        return DispatchStatePersistenceTask(item)
    }
}

internal final class SerializedStatePersistenceCoordinator: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let maximumCoalescingDelay: TimeInterval
    private let scheduler: any StatePersistenceScheduling
    private let writer: @Sendable (BridgeState) throws -> Bool
    private let metrics: any RuntimeMetricsRecording
    private var lastEncoded: Data?
    private var pending: BridgeState?
    private var scheduledTask: (any StatePersistenceScheduledTask)?
    private var deferredError: Error?

    internal init(
        maximumCoalescingDelay: TimeInterval = 5,
        scheduler: any StatePersistenceScheduling = DispatchStatePersistenceScheduler(),
        metrics: any RuntimeMetricsRecording = NoopRuntimeMetricsRecorder.shared,
        persist: @escaping @Sendable (BridgeState) throws -> Void
    ) {
        self.maximumCoalescingDelay = min(5, max(0, maximumCoalescingDelay))
        self.scheduler = scheduler
        self.metrics = metrics
        self.writer = { state in try persist(state); return true }
    }

    internal init(
        store: JSONFileStore<BridgeState>,
        maximumCoalescingDelay: TimeInterval = 5,
        scheduler: any StatePersistenceScheduling = DispatchStatePersistenceScheduler(),
        metrics: any RuntimeMetricsRecording = NoopRuntimeMetricsRecorder.shared
    ) {
        self.maximumCoalescingDelay = min(5, max(0, maximumCoalescingDelay))
        self.scheduler = scheduler
        self.metrics = metrics
        self.writer = { state in try store.saveIfChangedUnmetered(state) }
    }

    internal func establishBaseline(_ state: BridgeState) throws {
        lock.lock()
        defer { lock.unlock() }
        lastEncoded = try JSONEncoder.pretty.encode(state)
    }

    internal func save(_ state: BridgeState, urgency: StateSaveUrgency) throws {
        lock.lock()
        defer { lock.unlock() }
        metrics.recordStateSaveAttempt()
        let encoded = try JSONEncoder.pretty.encode(state)
        if encoded == lastEncoded {
            metrics.recordStateSaveSkippedUnchanged()
            return
        }
        if encoded == pending.flatMap({ try? JSONEncoder.pretty.encode($0) }) {
            if urgency == .critical {
                scheduledTask?.cancel()
                scheduledTask = nil
                pending = nil
                try writeNow(state, encoded: encoded)
            } else if scheduledTask == nil, deferredError != nil {
                scheduledTask = scheduler.schedule(after: maximumCoalescingDelay) { [weak self] in
                    self?.fireScheduledSave()
                }
            } else {
                metrics.recordStateSaveSkippedUnchanged()
            }
            return
        }
        switch urgency {
        case .critical:
            scheduledTask?.cancel()
            scheduledTask = nil
            pending = nil
            try writeNow(state, encoded: encoded)
        case .noncritical:
            pending = state
            deferredError = nil
            guard scheduledTask == nil else { return }
            scheduledTask = scheduler.schedule(after: maximumCoalescingDelay) { [weak self] in
                self?.fireScheduledSave()
            }
        }
    }

    internal func flushForCleanShutdown() throws {
        lock.lock()
        defer { lock.unlock() }
        scheduledTask?.cancel()
        scheduledTask = nil
        if let state = pending {
            let encoded = try JSONEncoder.pretty.encode(state)
            pending = nil
            try writeNow(state, encoded: encoded)
        } else if let deferredError {
            throw deferredError
        }
    }

    internal func abandonForFailureExit() {
        lock.lock()
        scheduledTask?.cancel()
        scheduledTask = nil
        pending = nil
        lock.unlock()
    }

    private func fireScheduledSave() {
        lock.lock()
        defer { lock.unlock() }
        scheduledTask = nil
        guard let state = pending else { return }
        do {
            let encoded = try JSONEncoder.pretty.encode(state)
            pending = nil
            try writeNow(state, encoded: encoded)
        } catch {
            pending = state
            deferredError = error
        }
    }

    private func writeNow(_ state: BridgeState, encoded: Data) throws {
        do {
            if try writer(state) {
                metrics.recordStateWrite()
            } else {
                metrics.recordStateSaveSkippedUnchanged()
            }
            lastEncoded = encoded
            deferredError = nil
        } catch {
            deferredError = error
            throw error
        }
    }
}
