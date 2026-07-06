import Foundation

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

    /// Drops the retired keyed recoverable-batch list (Phase 6 subtraction).
    /// States written by 0.8.x maintained the singular field as a mirror of
    /// the newest keyed entry — and a nil mirror meant an external writer
    /// cleared the slot — so the singular field is already authoritative and
    /// the keyed list can simply be discarded.
    mutating func foldKeyedRecoverablePromptBatchesIfNeeded() {
        lastRecoverablePromptBatches = nil
    }

    /// Consumes the recoverable batch for a "try again" when it matches the
    /// sender (and, for an anchored retry, the anchored thread).
    mutating func takeLastRecoverablePromptBatch(for message: MessageItem, anchorKey: String? = nil) -> PendingBatch? {
        foldKeyedRecoverablePromptBatchesIfNeeded()
        guard let batch = lastRecoverablePromptBatch,
              batch.handleId == message.handleId,
              batch.service == message.service else {
            return nil
        }
        if let anchorKey, batch.threadKey != anchorKey { return nil }
        lastRecoverablePromptBatch = nil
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

    /// Records (or clears) the single recoverable slot for "try again".
    public mutating func setLastRecoverablePromptBatch(_ batch: PendingBatch?) {
        foldKeyedRecoverablePromptBatchesIfNeeded()
        lastRecoverablePromptBatch = batch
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
