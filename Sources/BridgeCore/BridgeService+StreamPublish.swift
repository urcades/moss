import Foundation

extension BridgeService {
    func claimAndEnqueueStreamPublish(_ message: MessageItem) throws {
        let eventPaths = streamPublishEventPaths(paths: paths, guid: message.guid)
        let claimedAt = DateCodec.iso(now())
        let shouldEnqueue = stateBox.mutate { state -> Bool in
            state.lastProcessedGuid = message.guid
            state.lastProcessedRowId = max(state.lastProcessedRowId, message.rowId)
            var ledger = state.streamPublishLedger ?? [:]
            if ledger[message.guid] != nil {
                state.streamPublishLedger = ledger
                return false
            }
            ledger[message.guid] = StreamPublishRecord(
                rowId: message.rowId,
                guid: message.guid,
                receivedAt: message.receivedAt ?? claimedAt,
                rawTextHash: streamPublishRawTextHash(message.text),
                attachmentIds: message.attachments.map(\.attachmentId),
                eventJsonPath: eventPaths.eventJson.path,
                resultJsonPath: eventPaths.resultJson.path,
                status: StreamPublishStatus.claimed,
                startedAt: nil,
                finishedAt: nil,
                exitCode: nil,
                stdoutTail: nil,
                stderrTail: nil,
                publicUrl: nil,
                commitHash: nil,
                failureReason: nil,
                rawText: message.text,
                sender: message.handleId,
                service: message.service,
                mediaWaitExpiresAt: nil,
                eventId: message.guid
            )
            state.streamPublishLedger = ledger
            return true
        }
        try saveStateSnapshot()
        if shouldEnqueue {
            jobQueue.enqueueStreamPublish(message)
        }
    }

    func claimStreamPublishWaitingForMedia(_ message: MessageItem, config: BridgeConfig) async throws {
        let claimedAt = DateCodec.iso(now())
        let expiresAt = DateCodec.iso(now().addingTimeInterval(streamPublishPendingMediaTimeoutSeconds))
        let shouldReply = try mutateStateAndSave { state -> Bool in
            state.lastProcessedGuid = message.guid
            state.lastProcessedRowId = max(state.lastProcessedRowId, message.rowId)
            var ledger = state.streamPublishLedger ?? [:]
            if ledger[message.guid] != nil {
                state.streamPublishLedger = ledger
                return false
            }
            let eventPaths = streamPublishEventPaths(paths: paths, guid: message.guid)
            ledger[message.guid] = StreamPublishRecord(
                rowId: message.rowId,
                guid: message.guid,
                receivedAt: message.receivedAt ?? claimedAt,
                rawTextHash: streamPublishRawTextHash(message.text),
                attachmentIds: [],
                eventJsonPath: eventPaths.eventJson.path,
                resultJsonPath: eventPaths.resultJson.path,
                status: StreamPublishStatus.waitingMedia,
                startedAt: nil,
                finishedAt: nil,
                exitCode: nil,
                stdoutTail: nil,
                stderrTail: nil,
                publicUrl: nil,
                commitHash: nil,
                failureReason: nil,
                rawText: message.text,
                sender: message.handleId,
                service: message.service,
                mediaWaitExpiresAt: expiresAt,
                eventId: message.guid
            )
            state.streamPublishLedger = ledger
            return true
        }
        if shouldReply {
            let displayText = streamPublishDisplayText(message.text)
            try await sendReplyRecording(makeReplySink(config), recipient: message.handleId, service: message.service, text: "Waiting for media for: \(displayText)")
        }
    }

    func claimAndEnqueuePendingStreamPublishMedia(_ mediaMessage: MessageItem) throws -> Bool {
        let pending = state.streamPublishLedger?
            .filter { _, record in
                record.status == StreamPublishStatus.waitingMedia
                    && record.sender == mediaMessage.handleId
                    && record.service == mediaMessage.service
                    && record.finishedAt == nil
            }
            .min { lhs, rhs in
                lhs.value.rowId < rhs.value.rowId
            }
        guard let pending else { return false }
        let ledgerGuid = pending.key
        let record = pending.value
        let eventId = streamPublishCombinedEventId(textGuid: record.guid, mediaMessage: mediaMessage)
        let eventPaths = streamPublishEventPaths(paths: paths, guid: eventId)
        let syntheticMessage = MessageItem(
            rowId: record.rowId,
            guid: ledgerGuid,
            text: record.rawText ?? mediaMessage.text,
            handleId: record.sender ?? mediaMessage.handleId,
            service: record.service ?? mediaMessage.service,
            receivedAt: record.receivedAt,
            attachments: mediaMessage.attachments
        )
        try mutateStateAndSave { state in
            state.lastProcessedGuid = mediaMessage.guid
            state.lastProcessedRowId = max(state.lastProcessedRowId, mediaMessage.rowId)
            var ledger = state.streamPublishLedger ?? [:]
            guard var existing = ledger[ledgerGuid] else { return }
            existing.attachmentIds = mediaMessage.attachments.map(\.attachmentId)
            existing.eventJsonPath = eventPaths.eventJson.path
            existing.resultJsonPath = eventPaths.resultJson.path
            existing.eventId = eventId
            existing.mediaWaitExpiresAt = nil
            existing.status = StreamPublishStatus.claimed
            if existing.rawText == nil {
                existing.rawText = syntheticMessage.text
            }
            if existing.sender == nil {
                existing.sender = syntheticMessage.handleId
            }
            if existing.service == nil {
                existing.service = syntheticMessage.service
            }
            ledger[ledgerGuid] = existing
            state.streamPublishLedger = ledger
        }
        try recordInboundMediaRefs(mediaMessage)
        jobQueue.enqueueStreamPublish(syntheticMessage)
        return true
    }

    func handleStreamPublish(_ message: MessageItem) async throws {
        let config = try configProvider.load()
        let replySink = makeReplySink(config)
        if !message.attachments.isEmpty {
            try updateStreamPublishRecord(guid: message.guid) { record in
                record.status = StreamPublishStatus.waitingMedia
            }
        }
        let mediaResult = await waitForStableStreamPublishMedia(attachments: message.attachments)
        let media: [StreamPublishEventMedia]
        switch mediaResult {
        case .success(let readyMedia):
            media = readyMedia
        case .failure(let reason):
            try await failStreamPublish(message: message, phase: "media", reason: reason, processResult: nil, replySink: replySink)
            return
        }

        guard let record = state.streamPublishLedger?[message.guid],
              let eventJsonPath = record.eventJsonPath,
              let resultJsonPath = record.resultJsonPath else {
            try await sendReplyRecording(replySink, recipient: message.handleId, service: message.service, text: "Publish failed during state: missing stream publish ledger record.")
            return
        }

        do {
            try writeStreamPublishEvent(
                message: message,
                media: media,
                eventJson: URL(fileURLWithPath: eventJsonPath),
                eventId: record.eventId ?? message.guid,
                metrics: metrics
            )
        } catch {
            try await failStreamPublish(message: message, phase: "event_json", reason: String(describing: error), processResult: nil, replySink: replySink)
            return
        }

        let npmPath: String
        switch await resolveStreamPublisherNPM() {
        case .success(let resolvedPath):
            npmPath = resolvedPath
        case .failure(let reason):
            try await failStreamPublish(message: message, phase: "wrapper", reason: "Could not resolve npm: \(reason)", processResult: nil, replySink: replySink)
            return
        }

        let invocation = streamPublishInvocation(eventJsonPath: eventJsonPath, resultJsonPath: resultJsonPath, npmPath: npmPath)
        let startedAt = DateCodec.iso(now())
        try updateStreamPublishRecord(guid: message.guid) { record in
            record.status = StreamPublishStatus.running
            record.startedAt = startedAt
            record.eventJsonPath = eventJsonPath
            record.resultJsonPath = resultJsonPath
        }
        let resultURL = URL(fileURLWithPath: resultJsonPath)
        let previousResultBytes = bridgeOwnedTemporaryFileSize(at: resultURL)
        let processResult = await streamPublisher(invocation)
        if FileManager.default.fileExists(atPath: resultJsonPath) {
            recordBridgeOwnedTemporaryFileWrite(
                at: resultURL,
                previousBytes: previousResultBytes,
                metrics: metrics
            )
        } else if let previousResultBytes {
            recordBridgeOwnedTemporaryFileRemovalIfConfirmed(
                at: resultURL,
                previousBytes: previousResultBytes,
                metrics: metrics
            )
        }
        let summary = parseStreamPublishResult(resultJsonPath: resultJsonPath, processResult: processResult)
        if summary.success, let publicUrl = summary.publicUrl {
            let finishedAt = DateCodec.iso(now())
            try updateStreamPublishRecord(guid: message.guid) { record in
                record.status = StreamPublishStatus.succeeded
                record.finishedAt = finishedAt
                record.exitCode = processResult.exitCode
                record.stdoutTail = sanitizedTail(processResult.stdout)
                record.stderrTail = sanitizedTail(processResult.stderr)
                record.publicUrl = publicUrl
                record.commitHash = summary.commitHash
                record.failureReason = nil
            }
            let commit = summary.commitHash.map(shortCommitHash) ?? "unknown"
            let crosspostLine = summary.crosspostSummary.map { "\n\($0)" } ?? ""
            try await sendReplyRecording(replySink, recipient: message.handleId, service: message.service, text: "Published: \(publicUrl)\nCommit: \(commit)\(crosspostLine)")
            return
        }
        let reason = summary.errorSummary ?? "Publisher failed without an error message."
        try await failStreamPublish(message: message, phase: summary.phase, reason: reason, processResult: processResult, replySink: replySink)
    }

    private func failStreamPublish(message: MessageItem, phase: String, reason: String, processResult: StreamPublishProcessResult?, replySink: ReplySink) async throws {
        let sanitizedReason = sanitizedTail(reason)
        let finishedAt = DateCodec.iso(now())
        try updateStreamPublishRecord(guid: message.guid) { record in
            record.status = StreamPublishStatus.failed
            record.finishedAt = finishedAt
            record.exitCode = processResult?.exitCode
            record.stdoutTail = processResult.map { sanitizedTail($0.stdout) }
            record.stderrTail = processResult.map { sanitizedTail($0.stderr) }
            record.failureReason = "\(phase): \(sanitizedReason)"
        }
        try await sendReplyRecording(replySink, recipient: message.handleId, service: message.service, text: "Publish failed during \(phase): \(sanitizedReason)")
    }

    func expirePendingStreamPublishMediaIfNeeded(config: BridgeConfig) async throws {
        let nowDate = now()
        let nowString = DateCodec.iso(nowDate)
        var expired: [StreamPublishRecord] = []
        try mutateStateAndSave { state in
            var ledger = state.streamPublishLedger ?? [:]
            for (guid, record) in ledger where record.status == StreamPublishStatus.waitingMedia {
                guard let expiresAt = record.mediaWaitExpiresAt,
                      let deadline = DateCodec.parse(expiresAt),
                      deadline <= nowDate else {
                    continue
                }
                var failed = record
                let displayText = streamPublishDisplayText(record.rawText ?? "")
                failed.status = StreamPublishStatus.failed
                failed.finishedAt = nowString
                failed.failureReason = "media: Timed out waiting for media for: \(displayText)"
                failed.mediaWaitExpiresAt = nil
                ledger[guid] = failed
                expired.append(failed)
            }
            state.streamPublishLedger = ledger
        }
        let replySink = makeReplySink(config)
        for record in expired {
            guard let sender = record.sender, let service = record.service else { continue }
            let displayText = streamPublishDisplayText(record.rawText ?? "")
            try await sendReplyRecording(replySink, recipient: sender, service: service, text: "Publish failed during media: Timed out waiting for media for: \(displayText)")
        }
    }

    private func updateStreamPublishRecord(guid: String, update: (inout StreamPublishRecord) -> Void) throws {
        try mutateStateAndSave { state in
            var ledger = state.streamPublishLedger ?? [:]
            guard var record = ledger[guid] else { return }
            update(&record)
            ledger[guid] = record
            state.streamPublishLedger = ledger
        }
    }
}

private func shortCommitHash(_ hash: String) -> String {
    String(hash.prefix(7))
}
