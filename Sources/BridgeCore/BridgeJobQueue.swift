import Foundation

public enum BridgeJob: Sendable {
    case localCommand(String, MessageItem)
    case interactiveCallbackReply(MessageItem)
    case streamPublish(MessageItem)
    case promptBatch(PendingBatch)
}

public final class BridgeJobQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [BridgeJob] = []

    public init() {}

    public var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return jobs.isEmpty
    }

    public func enqueueLocalCommand(_ command: String, _ message: MessageItem) {
        enqueue(.localCommand(command, message))
    }

    public func enqueueInteractiveCallbackReply(_ message: MessageItem) {
        enqueue(.interactiveCallbackReply(message))
    }

    public func enqueueStreamPublish(_ message: MessageItem) {
        enqueue(.streamPublish(message))
    }

    public func enqueuePromptBatch(_ batch: PendingBatch) {
        enqueue(.promptBatch(batch))
    }

    public func enqueue(_ job: BridgeJob) {
        lock.lock()
        jobs.append(job)
        lock.unlock()
    }

    /// Returns the first job the caller's gating policy does not block,
    /// leaving blocked jobs queued in order. The caller recomputes the
    /// policy (running threads, concurrency cap) before each call.
    public func dequeueNext(isBlocked: (BridgeJob) -> Bool) -> BridgeJob? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = jobs.firstIndex(where: { !isBlocked($0) }) else { return nil }
        return jobs.remove(at: index)
    }
}
