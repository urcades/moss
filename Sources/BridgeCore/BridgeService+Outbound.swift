import Foundation

extension BridgeService {
    package func sendOutgoingReply(_ text: String, replySink: ReplySink, recipient: String, service: String, config: BridgeConfig, request: PromptRequest, threadKey: String? = nil) async throws {
        let safeText = safeUserVisibleText(text)
        let outgoing = prepareOutgoingReply(safeText, config: config)
        // Tag after directive parsing so 【thread】 prefixes never corrupt
        // BRIDGE_ATTACH extraction; taggedText no-ops while a single thread
        // is live.
        let tag = { (body: String) -> String in
            guard let threadKey else { return body }
            return self.taggedText(body, threadKey: threadKey)
        }
        if !outgoing.attachments.isEmpty {
            for attachment in outgoing.attachments {
                do {
                    try await sendAttachmentRecording(replySink, recipient: recipient, service: service, filePath: attachment, threadKey: threadKey)
                } catch let error as OutboundPostTransportPersistenceError {
                    throw error
                } catch {
                    throw StoreError.validation("Could not send attachment \(attachment): \(error)")
                }
            }
            if !outgoing.text.isEmpty {
                try await sendReplyRecording(replySink, recipient: recipient, service: service, text: tag(outgoing.text), threadKey: threadKey)
            }
        } else {
            if !outgoing.text.isEmpty {
                try await sendReplyRecording(replySink, recipient: recipient, service: service, text: tag(outgoing.text), threadKey: threadKey)
            }
            if outgoing.text.isEmpty {
                try await sendReplyRecording(replySink, recipient: recipient, service: service, text: tag(safeText), threadKey: threadKey)
            }
        }
    }

    /// Returns the delivery guid recorded for the send (nil when the sink's
    /// evidence carries none), so callers can bind follow-up behavior — like
    /// tapback answers — to the exact message that was sent.
    @discardableResult
    package func sendReplyRecording(_ replySink: ReplySink, recipient: String, service: String, text: String, threadKey: String? = nil, kind: SentMessageKind = .reply) async throws -> String? {
        let attemptId = try recordOutboundSendStarted(kind: "text", recipient: recipient, service: service, artifact: nil, body: text)
        let evidence: OutboundDeliveryEvidence
        do {
            evidence = try await replySink.sendReply(recipient: recipient, service: service, text: text)
        } catch {
            try recordOutboundSendFailed(attemptId: attemptId, error: error, retryable: true)
            throw error
        }
        do {
            try recordOutboundSendCompleted(attemptId: attemptId, evidence: evidence)
            try indexSentMessageGuid(evidence: evidence, threadKey: threadKey, kind: kind)
        } catch {
            throw OutboundPostTransportPersistenceError(error)
        }
        return evidence.dbGuid
    }

    package func sendAttachmentRecording(_ replySink: ReplySink, recipient: String, service: String, filePath: String, threadKey: String? = nil) async throws {
        let attemptId = try recordOutboundSendStarted(kind: "attachment", recipient: recipient, service: service, artifact: filePath)
        let evidence: OutboundDeliveryEvidence
        do {
            evidence = try await replySink.sendAttachment(recipient: recipient, service: service, filePath: filePath)
        } catch {
            try recordOutboundSendFailed(attemptId: attemptId, error: error, retryable: true)
            throw error
        }
        do {
            try recordOutboundSendCompleted(attemptId: attemptId, evidence: evidence)
            try recordOutboundMediaRef(recipient: recipient, service: service, filePath: filePath, evidence: evidence)
            try indexSentMessageGuid(evidence: evidence, threadKey: threadKey, kind: .reply)
        } catch {
            throw OutboundPostTransportPersistenceError(error)
        }
    }

    private func indexSentMessageGuid(evidence: OutboundDeliveryEvidence, threadKey: String?, kind: SentMessageKind) throws {
        if let threadKey, let guid = evidence.dbGuid {
            try mutateStateAndSave { state in
                state.appendSentMessageRef(SentMessageRef(guid: guid, threadKey: threadKey, sentAt: DateCodec.iso(now()), kind: kind))
            }
        }
    }

    private func recordOutboundSendStarted(kind: String, recipient: String, service: String, artifact: String?, body: String? = nil) throws -> String {
        let attemptId = UUID().uuidString
        try mutateStateAndSave { state in
            state.lastOutboundSend = OutboundSendRecord(
                attemptId: attemptId,
                kind: kind,
                recipient: recipient,
                service: service,
                artifact: artifact,
                body: body,
                status: "queued",
                startedAt: DateCodec.iso(now()),
                retryable: false
            )
        }
        return attemptId
    }

    private func recordOutboundSendCompleted(attemptId: String, evidence: OutboundDeliveryEvidence) throws {
        try mutateStateAndSave { state in
            guard state.lastOutboundSend?.attemptId == attemptId else { return }
            state.lastOutboundSend?.status = outboundSendCompletedStatus(evidence)
            state.lastOutboundSend?.completedAt = DateCodec.iso(now())
            state.lastOutboundSend?.retryable = false
            state.lastOutboundSend?.evidence = evidence
            state.lastOutboundSend?.error = nil
        }
    }

    private func recordOutboundSendFailed(attemptId: String, error: Error, retryable: Bool) throws {
        try mutateStateAndSave { state in
            guard state.lastOutboundSend?.attemptId == attemptId else { return }
            state.lastOutboundSend?.status = "failed"
            state.lastOutboundSend?.completedAt = DateCodec.iso(now())
            state.lastOutboundSend?.retryable = retryable
            if let failure = error as? OutboundDeliveryFailure {
                state.lastOutboundSend?.evidence = failure.evidence
                state.lastOutboundSend?.error = failure.description
            } else {
                state.lastOutboundSend?.error = String(describing: error)
            }
        }
    }

    private func outboundSendCompletedStatus(_ evidence: OutboundDeliveryEvidence) -> String {
        if let error = evidence.dbError, error != 0 { return "failed" }
        if let rowId = evidence.dbRowId, rowId > 0 {
            if let delivered = evidence.dateDelivered, delivered > 0 { return "delivered" }
            return "dbObserved"
        }
        return "sentToMessages"
    }

    func lastOutboundSendStatusText() -> String {
        outboundSendStatusText(state.lastOutboundSend)
    }

    func recordInboundMediaRefs(_ message: MessageItem) throws {
        for attachment in message.attachments where attachment.kind == "image" {
            guard let path = attachment.absolutePath else { continue }
            try appendRecentMediaRef(RecentMediaRef(
                direction: "inbound",
                rowId: message.rowId,
                handleId: message.handleId,
                service: message.service,
                path: path,
                transferName: attachment.transferName,
                kind: attachment.kind,
                createdAt: message.receivedAt ?? DateCodec.iso(now()),
                exists: FileManager.default.fileExists(atPath: path)
            ))
        }
    }

    private func recordOutboundMediaRef(recipient: String, service: String, filePath: String, evidence: OutboundDeliveryEvidence) throws {
        guard imageKindForPath(filePath) == "image" else { return }
        try appendRecentMediaRef(RecentMediaRef(
            direction: "outbound",
            rowId: evidence.dbRowId,
            handleId: recipient,
            service: service,
            path: filePath,
            transferName: URL(fileURLWithPath: filePath).lastPathComponent,
            kind: "image",
            createdAt: DateCodec.iso(now()),
            exists: FileManager.default.fileExists(atPath: filePath)
        ))
    }

    private func appendRecentMediaRef(_ ref: RecentMediaRef) throws {
        try mutateStateAndSave { state in
            var refs = state.recentMediaRefs ?? []
            refs.removeAll { $0.direction == ref.direction && $0.rowId == ref.rowId && $0.path == ref.path && $0.handleId == ref.handleId }
            refs.append(ref)
            state.recentMediaRefs = Array(refs.suffix(30))
        }
    }

    func shouldAskForMissingSourceImage(_ batch: PendingBatch) -> Bool {
        guard batch.items.allSatisfy({ $0.attachments.isEmpty }) else { return false }
        let text = batch.items.map(\.text).joined(separator: "\n")
        guard promptReferencesPreviousImage(text) else { return false }
        return latestEligibleRecentImage(for: batch.handleId, service: batch.service, in: state.recentMediaRefs ?? []) == nil
    }

    func recoverPreviousImageReferenceIfNeeded(for batch: PendingBatch) async throws {
        guard batch.items.allSatisfy({ $0.attachments.isEmpty }) else { return }
        let text = batch.items.map(\.text).joined(separator: "\n")
        guard promptReferencesPreviousImage(text) else { return }
        guard let latest = latestExistingImageRef(for: batch.handleId, service: batch.service) else { return }
        if appServerSupportedLocalImagePath(latest.path) {
            return
        }
        guard let convertedPath = try await appServerCompatibleImagePath(
            latest.path,
            conversion: appServerImageConversion
        ) else { return }
        try appendRecentMediaRef(RecentMediaRef(
            direction: latest.direction,
            rowId: latest.rowId,
            handleId: latest.handleId,
            service: latest.service,
            path: convertedPath,
            transferName: URL(fileURLWithPath: convertedPath).lastPathComponent,
            kind: latest.kind,
            createdAt: DateCodec.iso(now()),
            exists: FileManager.default.fileExists(atPath: convertedPath)
        ))
        state = try stores.state.load()
    }

    private func latestExistingImageRef(for handleId: String, service: String) -> RecentMediaRef? {
        latestEligibleRecentImage(
            for: handleId,
            service: service,
            in: state.recentMediaRefs ?? [],
            requiresAppServerCompatibility: false
        )
    }

    private func imageKindForPath(_ path: String) -> String? {
        let imageExtensions = ["png", "jpg", "jpeg", "gif", "heic", "tif", "tiff", "bmp", "webp"]
        return imageExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased()) ? "image" : nil
    }

    func hasUsableRecentMedia(direction: String, recipient: String, service: String) -> Bool {
        latestEligibleRecentImage(
            for: recipient,
            service: service,
            direction: direction,
            in: state.recentMediaRefs ?? []
        ) != nil
    }

}
