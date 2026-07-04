import Foundation

/// Bounds the keyed recoverable-batch list (one slot per destination,
/// replaced by recency).
public let maxRecoverablePromptBatchEntries = 8

/// Destination identity for recoverable/pending batches.
func recoverableBatchDestinationMatches(_ lhs: PendingBatch, _ rhs: PendingBatch) -> Bool {
    lhs.threadKey == rhs.threadKey
        && lhs.handleId == rhs.handleId
        && lhs.service == rhs.service
}

extension BridgeState {
    /// Folds the legacy singular pendingBatch into the keyed set so a batch
    /// persisted by an older build can never be stranded.
    mutating func foldLegacyPendingBatchIfNeeded() {
        guard let legacy = pendingBatch else { return }
        pendingBatch = nil
        var batches = pendingBatches ?? []
        if let index = batches.firstIndex(where: { $0.threadKey == nil && $0.handleId == legacy.handleId && $0.service == legacy.service }) {
            batches[index].items = legacy.items + batches[index].items
            // Parse rather than compare strings: legacy states may carry
            // non-fractional ISO stamps that order wrong lexicographically.
            if let legacyDeadline = DateCodec.parse(legacy.deadlineAt) {
                let currentDeadline = DateCodec.parse(batches[index].deadlineAt)
                if currentDeadline == nil || legacyDeadline > currentDeadline! {
                    batches[index].deadlineAt = legacy.deadlineAt
                }
            }
            if let legacyStarted = DateCodec.parse(legacy.startedAt) {
                let currentStarted = DateCodec.parse(batches[index].startedAt)
                if currentStarted == nil || legacyStarted < currentStarted! {
                    batches[index].startedAt = legacy.startedAt
                }
            }
        } else {
            batches.insert(legacy, at: 0)
        }
        pendingBatches = batches
    }

    public mutating func appendPendingBatchMessage(
        _ message: MessageItem,
        threadKey: String?,
        batchWindowMs: Int,
        messageDate: Date
    ) -> PendingBatch? {
        foldLegacyPendingBatchIfNeeded()
        let deadline = DateCodec.iso(messageDate.addingTimeInterval(Double(batchWindowMs) / 1000))
        var batches = pendingBatches ?? []
        guard let index = batches.firstIndex(where: { $0.threadKey == threadKey && $0.handleId == message.handleId && $0.service == message.service }) else {
            var batch = PendingBatch(
                handleId: message.handleId,
                service: message.service,
                startedAt: DateCodec.iso(messageDate),
                deadlineAt: deadline,
                items: [message]
            )
            batch.threadKey = threadKey
            batches.append(batch)
            pendingBatches = batches
            return nil
        }
        if let currentDeadline = DateCodec.parse(batches[index].deadlineAt), messageDate > currentDeadline {
            let finalized = batches.remove(at: index)
            var batch = PendingBatch(
                handleId: message.handleId,
                service: message.service,
                startedAt: DateCodec.iso(messageDate),
                deadlineAt: deadline,
                items: [message]
            )
            batch.threadKey = threadKey
            batches.append(batch)
            pendingBatches = batches
            return finalized
        }
        batches[index].items.append(message)
        batches[index].deadlineAt = deadline
        pendingBatches = batches
        return nil
    }

    public mutating func finalizeExpiredPendingBatches(now: Date) -> [PendingBatch] {
        foldLegacyPendingBatchIfNeeded()
        var batches = pendingBatches ?? []
        var finalized: [PendingBatch] = []
        batches.removeAll { batch in
            guard let deadline = DateCodec.parse(batch.deadlineAt) else {
                finalized.append(batch)
                return true
            }
            if deadline <= now { finalized.append(batch); return true }
            return false
        }
        pendingBatches = batches.isEmpty ? nil : batches
        return finalized
    }

    public mutating func finalizeAllPendingBatches() -> [PendingBatch] {
        foldLegacyPendingBatchIfNeeded()
        let batches = pendingBatches ?? []
        pendingBatches = nil
        return batches
    }

    /// Folds the legacy singular recoverable batch into the keyed list so a
    /// batch persisted by an older build (or written directly by repair) can
    /// never be stranded. The singular field doubles as a mirror of the most
    /// recent keyed entry (maintained by set/take below), so a nil mirror
    /// alongside surviving entries means an external writer cleared the slot
    /// — honor that clear rather than resurrecting a stale replay.
    mutating func foldLegacyRecoverablePromptBatchIfNeeded() {
        var batches = lastRecoverablePromptBatches ?? []
        if let legacy = lastRecoverablePromptBatch {
            if !batches.contains(legacy) {
                batches.removeAll { recoverableBatchDestinationMatches($0, legacy) }
                batches.append(legacy)
                if batches.count > maxRecoverablePromptBatchEntries {
                    batches.removeFirst(batches.count - maxRecoverablePromptBatchEntries)
                }
            }
        } else if !batches.isEmpty {
            batches = []
        }
        lastRecoverablePromptBatches = batches.isEmpty ? nil : batches
    }

    /// Consumes the recoverable batch for a "try again": an anchored retry
    /// takes its own thread's batch; an unanchored retry takes the most
    /// recent batch recorded for the sender.
    mutating func takeLastRecoverablePromptBatch(for message: MessageItem, anchorKey: String? = nil) -> PendingBatch? {
        foldLegacyRecoverablePromptBatchIfNeeded()
        var batches = lastRecoverablePromptBatches ?? []
        let matchesSender: (PendingBatch) -> Bool = {
            $0.handleId == message.handleId && $0.service == message.service
        }
        let index: Int?
        if let anchorKey {
            index = batches.lastIndex { $0.threadKey == anchorKey && matchesSender($0) }
        } else {
            index = batches.lastIndex(where: matchesSender)
        }
        guard let index else { return nil }
        let batch = batches.remove(at: index)
        lastRecoverablePromptBatches = batches.isEmpty ? nil : batches
        lastRecoverablePromptBatch = batches.last
        // Clear only the pending batch that shares the recoverable batch's
        // destination (threadKey/handleId/service): the replayed batch already
        // contains any repair-staged rows for that destination, while other
        // destinations' batches are unrelated and dropping them would lose
        // messages (the row cursor has already advanced past them).
        foldLegacyPendingBatchIfNeeded()
        var pending = pendingBatches ?? []
        pending.removeAll { recoverableBatchDestinationMatches($0, batch) }
        pendingBatches = pending.isEmpty ? nil : pending
        return batch
    }

    /// Records a failed job's batch keyed by destination (replace-by-
    /// destination, newest last, capped) and mirrors the most recent entry
    /// into the legacy singular field for external readers. A nil batch is a
    /// no-op on the keyed list: the legacy clear-everything behavior would
    /// drop another thread's recoverable work under concurrency.
    public mutating func setLastRecoverablePromptBatch(_ batch: PendingBatch?) {
        foldLegacyRecoverablePromptBatchIfNeeded()
        guard let batch else { return }
        var batches = lastRecoverablePromptBatches ?? []
        batches.removeAll { recoverableBatchDestinationMatches($0, batch) }
        batches.append(batch)
        if batches.count > maxRecoverablePromptBatchEntries {
            batches.removeFirst(batches.count - maxRecoverablePromptBatchEntries)
        }
        lastRecoverablePromptBatches = batches
        lastRecoverablePromptBatch = batch
    }

    /// Removes the keyed recoverable slot matching `batch`'s destination and
    /// re-points the legacy mirror at the newest survivor. Repair uses this
    /// after staging a replay: a bare nil write to the legacy mirror would
    /// clear every destination's slot via the fold rule above.
    public mutating func removeRecoverablePromptBatch(matching batch: PendingBatch) {
        foldLegacyRecoverablePromptBatchIfNeeded()
        var batches = lastRecoverablePromptBatches ?? []
        batches.removeAll { recoverableBatchDestinationMatches($0, batch) }
        lastRecoverablePromptBatches = batches.isEmpty ? nil : batches
        lastRecoverablePromptBatch = batches.last
    }

    mutating func setPendingInteractiveCallback(_ callback: PendingInteractiveCallback) {
        pendingInteractiveCallback = callback
    }

    /// Atomically claims the single pending-interactive-callback slot.
    /// Returns false — leaving the waiting job's callback untouched — when a
    /// DIFFERENT job's callback is still pending; a callback from the same
    /// job replaces its predecessor, matching pre-concurrency behavior.
    public mutating func claimPendingInteractiveCallbackSlot(_ callback: PendingInteractiveCallback) -> Bool {
        if let existing = pendingInteractiveCallback,
           existing.status == "pending",
           existing.jobId != callback.jobId {
            return false
        }
        setPendingInteractiveCallback(callback)
        return true
    }

    mutating func clearPendingInteractiveCallback() {
        pendingInteractiveCallback = nil
    }

    /// Binds the pending callback to the guid of the message that asked its
    /// question, so tapback answers can be required to anchor to that exact
    /// send. No-ops when the slot has moved on to a different callback or
    /// already left "pending".
    mutating func setPendingInteractiveCallbackQuestionGuid(callbackId: String, questionGuid: String) {
        guard var callback = pendingInteractiveCallback,
              callback.callbackId == callbackId,
              callback.status == "pending" else { return }
        callback.questionGuid = questionGuid
        pendingInteractiveCallback = callback
    }

    mutating func markPendingInteractiveCallbackAnswered(message: MessageItem, answeredAt: String) -> PendingInteractiveCallback? {
        guard var callback = pendingInteractiveCallback, callback.status == "pending" else { return nil }
        callback.status = "answered"
        callback.responseText = message.text
        callback.responseRowId = message.rowId
        callback.responseGuid = message.guid
        callback.answeredAt = answeredAt
        pendingInteractiveCallback = callback
        return callback
    }

    mutating func markPendingInteractiveCallbackExpired(now: Date) -> PendingInteractiveCallback? {
        guard var callback = pendingInteractiveCallback,
              callback.status == "pending",
              let expiresAt = callback.expiresAt,
              let deadline = DateCodec.parse(expiresAt),
              deadline <= now else {
            return nil
        }
        callback.status = "timedOut"
        callback.failureText = "Timed out waiting for a Messages reply."
        pendingInteractiveCallback = callback
        return callback
    }

    mutating func markPendingInteractiveCallbackFinished(callbackId: String, status: String, failureText: String?) -> PendingInteractiveCallback? {
        guard var callback = pendingInteractiveCallback, callback.callbackId == callbackId else { return nil }
        callback.status = status
        callback.failureText = failureText
        pendingInteractiveCallback = callback
        return callback
    }

    mutating func cancelPendingInteractiveCallback(failureText: String) -> Bool {
        guard var callback = pendingInteractiveCallback, callback.status == "pending" else { return false }
        callback.status = "canceled"
        callback.failureText = failureText
        pendingInteractiveCallback = callback
        return true
    }
}
