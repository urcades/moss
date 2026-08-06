import Foundation

extension BridgeService {
    package func handleTapback(_ message: MessageItem) async {
        guard let event = TapbackEvent(associatedMessageType: message.associatedMessageType, emoji: message.associatedMessageEmoji) else {
            logBridgeServiceInfo("Ignoring associated message \(message.guid) with type \(message.associatedMessageType?.description ?? "none"): not a tapback event.")
            return
        }
        guard let targetGuid = normalizedAssociatedMessageGuid(message.associatedMessageGuid) else {
            logBridgeServiceInfo("Ignoring \(event.reaction) tapback \(message.guid): it carries no associated message guid.")
            return
        }
        guard let ref = state.sentMessageIndex?.last(where: { $0.guid == targetGuid }) else {
            logBridgeServiceInfo("Ignoring \(event.reaction) tapback \(message.guid): target \(targetGuid) is not an indexed bridge-sent message (aged out or not bridge-sent).")
            return
        }
        guard let thread = state.thread(forKey: ref.threadKey), thread.closedAt == nil else {
            logBridgeServiceInfo("Ignoring \(event.reaction) tapback \(message.guid): thread \(ref.threadKey) is closed.")
            return
        }
        if event.action == .removed {
            await queueConversationalTapback(event, message: message, targetGuid: targetGuid, threadKey: thread.key)
            return
        }
        switch (event.kind, ref.messageKind) {
        case (.liked, .some(.question)):
            await answerPendingCallback(fromTapback: message, thread: thread, anchorGuid: targetGuid, answer: "yes")
        case (.disliked, .some(.question)):
            await answerPendingCallback(fromTapback: message, thread: thread, anchorGuid: targetGuid, answer: "no")
        case (.disliked, .some(.reply)), (.disliked, .some(.progress)):
            await steerThreadForDislike(fromTapback: message, threadKey: thread.key)
        case (.questioned, _):
            await sendThreadStatus(forTapback: message, threadKey: thread.key)
        default:
            await queueConversationalTapback(event, message: message, targetGuid: targetGuid, threadKey: thread.key)
        }
    }

    private func queueConversationalTapback(_ event: TapbackEvent, message: MessageItem, targetGuid: String, threadKey: String) async {
        let config: BridgeConfig
        do {
            config = try configProvider.load()
        } catch {
            logBridgeServiceWarning("Dropping tapback \(message.guid): could not load config (\(error)).")
            return
        }
        var synthetic = message
        synthetic.text = "The user \(event.action.rawValue) the \(event.reaction) reaction to one of your messages (target message GUID: \(targetGuid)). Treat this reaction as a first-class conversational message. Infer its meaning from the conversation and respond only if a reply is useful."
        synthetic.attachments = []
        appendToPendingBatch(config: config, message: synthetic, threadKey: threadKey)
    }

    private func answerPendingCallback(fromTapback message: MessageItem, thread: BridgeThread, anchorGuid: String, answer: String) async {
        guard let callback = state.pendingInteractiveCallback,
              callback.status == "pending",
              let jobId = thread.activeJob?.jobId,
              callback.jobId == jobId else {
            logBridgeServiceInfo("Ignoring tapback answer \"\(answer)\" for thread \(thread.key): no pending interactive callback belongs to that thread's job.")
            return
        }
        guard callback.questionGuid == nil || callback.questionGuid == anchorGuid else {
            logBridgeServiceInfo("Ignoring tapback answer \"\(answer)\" for thread \(thread.key): the tapback anchors to \(anchorGuid), not the pending callback's question \(callback.questionGuid ?? "?").")
            return
        }
        var synthetic = message
        synthetic.text = answer
        synthetic.attachments = []
        do {
            try await handleInteractiveCallbackReply(synthetic)
        } catch {
            logBridgeServiceWarning("Tapback answer \"\(answer)\" for thread \(thread.key) failed: \(error)")
        }
    }

    private func steerThreadForDislike(fromTapback message: MessageItem, threadKey: String) async {
        let config: BridgeConfig
        do {
            config = try configProvider.load()
        } catch {
            logBridgeServiceWarning("Dropping dislike tapback \(message.guid): could not load config (\(error)).")
            return
        }
        if state.runningThreadKeys().contains(threadKey) {
            let text = cancelJob(threadKey: threadKey)
            do {
                _ = try await sendReplyRecording(makeReplySink(config), recipient: message.handleId, service: message.service, text: text, threadKey: threadKey, kind: .reply)
            } catch {
                reportNonpropagatingOperationError(error)
            }
            return
        }
        guard let thread = state.thread(forKey: threadKey), thread.isLive(now: now()), thread.threadStatus == .idle else {
            logBridgeServiceInfo("No dislike action for thread \(threadKey): it is neither running nor idle and live (vocabulary v1); ignoring.")
            return
        }
        let rethinkAlreadyQueued = state.pendingBatches?.contains { batch in
            batch.threadKey == threadKey && batch.items.contains { $0.text == tapbackRethinkPromptText }
        } ?? false
        if rethinkAlreadyQueued {
            logBridgeServiceInfo("Skipping rethink for thread \(threadKey): a pending batch already carries the rethink prompt.")
            return
        }
        var synthetic = message
        synthetic.text = tapbackRethinkPromptText
        synthetic.attachments = []
        appendToPendingBatch(config: config, message: synthetic, threadKey: threadKey)
    }

    private func sendThreadStatus(forTapback message: MessageItem, threadKey: String) async {
        guard let thread = state.thread(forKey: threadKey) else { return }
        let config: BridgeConfig
        do {
            config = try configProvider.load()
        } catch {
            logBridgeServiceWarning("Dropping question tapback \(message.guid): could not load config (\(error)).")
            return
        }
        do {
            _ = try await sendReplyRecording(
                makeReplySink(config), recipient: message.handleId, service: message.service,
                text: tapbackThreadStatusText(thread), threadKey: threadKey, kind: .progress
            )
        } catch {
            reportNonpropagatingOperationError(error)
        }
    }

    private func tapbackThreadStatusText(_ thread: BridgeThread) -> String {
        var lines = ["【\(thread.displayName)】 is \(plainWordsThreadStatus(thread.threadStatus))."]
        if let job = thread.activeJob {
            lines.append("Working on: \(job.promptPreview)")
            if let summary = job.lastObservedSummary, !summary.isEmpty { lines.append("Latest: \(summary)") }
        } else {
            if let summary = thread.summary, !summary.isEmpty { lines.append("Summary: \(summary)") }
            lines.append("Last activity: \(plainWordsRelativeAge(of: thread.lastActivityAt))")
        }
        return lines.joined(separator: "\n")
    }

    func plainWordsRelativeAge(of stamp: String) -> String {
        BridgeCore.plainWordsRelativeAge(of: stamp, now: now())
    }

    private func plainWordsThreadStatus(_ status: ThreadStatus) -> String {
        switch status {
        case .idle: return "idle"
        case .running: return "running"
        case .waitingForUser: return "waiting for your reply"
        case .failed: return "failed"
        }
    }
}
