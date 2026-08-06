import Foundation

package struct AgentMessageDeltaBuffers: Sendable {
    package let limit: Int
    private var texts: [String: String] = [:]
    private var order: [String] = []

    package init(limit: Int = 16) {
        self.limit = max(1, limit)
    }

    package mutating func appendDelta(_ delta: String, forItem itemId: String) {
        if texts[itemId] == nil {
            texts[itemId] = ""
            order.append(itemId)
            while order.count > limit {
                let evicted = order.removeFirst()
                texts.removeValue(forKey: evicted)
            }
        }
        texts[itemId, default: ""] += delta
    }

    package func text(forItem itemId: String) -> String? {
        texts[itemId]
    }

    package mutating func removeBuffer(forItem itemId: String) {
        guard texts.removeValue(forKey: itemId) != nil else { return }
        order.removeAll { $0 == itemId }
    }

    package mutating func removeAll() {
        texts.removeAll()
        order.removeAll()
    }

    /// Item ids currently buffered, oldest first.
    package var itemIds: [String] { order }
    package var isEmpty: Bool { order.isEmpty }
}
package final class CodexAppServerTurnCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: (@Sendable (CodexStreamEvent) -> Void)?
    private var threadId: String?
    private var turnId: String?
    private var finished = false
    private var errorText: String?
    private var finalText: String?
    private var agentMessageBuffers = AgentMessageDeltaBuffers()
    private var sessionPath: String?

    package init(onEvent: (@Sendable (CodexStreamEvent) -> Void)?) {
        self.onEvent = onEvent
    }

    package var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    package var finalAnswer: String? {
        lock.lock()
        defer { lock.unlock() }
        return finalText.map(cleanPlainText).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Item ids with buffered agent-message deltas, oldest first (exposed for tests).
    package var bufferedAgentMessageItemIds: [String] {
        lock.lock()
        defer { lock.unlock() }
        return agentMessageBuffers.itemIds
    }

    var outputPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return sessionPath
    }

    func setThreadId(_ id: String) {
        lock.lock()
        threadId = id
        lock.unlock()
    }

    func setTurnId(_ id: String) {
        lock.lock()
        turnId = id
        lock.unlock()
    }

    func failure(diagnostics: String) -> CodexBackendFailure? {
        lock.lock()
        let text = errorText
        lock.unlock()
        guard let text, !text.isEmpty else { return nil }
        return CodexBackendFailure(
            message: text,
            stdout: "",
            stderr: diagnostics,
            timedOut: false,
            blockedText: permissionBlock(in: text + "\n" + diagnostics)
        )
    }

    package func handleNotification(_ message: [String: Any]) {
        guard let method = message["method"] as? String else { return }
        let params = message["params"] as? [String: Any] ?? [:]
        var events: [CodexStreamEvent] = []

        lock.lock()
        switch AppServerMethod(rawValue: method) {
        case .threadStarted:
            if let thread = params["thread"] as? [String: Any] {
                if let id = thread["id"] as? String {
                    threadId = id
                    events.append(.sessionStarted(id))
                }
                if let path = thread["path"] as? String {
                    sessionPath = path
                }
            }
        case .turnStarted:
            if let id = (params["turn"] as? [String: Any])?["id"] as? String ?? params["turnId"] as? String {
                turnId = id
                events.append(.turnStarted(id))
            }
        case .agentMessageDelta:
            if let itemId = params["itemId"] as? String, let delta = params["delta"] as? String {
                agentMessageBuffers.appendDelta(delta, forItem: itemId)
            }
        case .itemCompleted:
            if let item = params["item"] as? [String: Any] {
                if appServerItemIndicatesFailure(item), let block = permissionBlock(in: searchableText(item)) {
                    events.append(.blocker(block))
                }
                if item["type"] as? String == "agentMessage" {
                    let phase = item["phase"] as? String ?? ""
                    let text = textValue(in: item, keys: ["text", "message", "content"]) ?? ((item["id"] as? String).flatMap { agentMessageBuffers.text(forItem: $0) })
                    if phase == "final_answer" || phase == "final" {
                        finalText = text
                    }
                }
                if let itemId = item["id"] as? String {
                    agentMessageBuffers.removeBuffer(forItem: itemId)
                }
            }
        case .errorNotification:
            errorText = cleanPlainText(searchableText(params["error"] ?? params))
        case .turnCompleted:
            if let turn = params["turn"] as? [String: Any],
               let error = turn["error"], !(error is NSNull) {
                errorText = cleanPlainText(searchableText(error))
            }
            agentMessageBuffers.removeAll()
            finished = true
        case .threadStatusChanged:
            if let status = params["status"] as? [String: Any],
               status["type"] as? String == "systemError",
               errorText == nil {
                errorText = "Codex app-server reported a system error."
            }
        case .bridgeServerRequestUnsupported:
            if let detail = params["detail"] as? String {
                events.append(.blocker(detail))
                errorText = detail
                finished = true
            }
        default:
            break
        }
        if let summary = codexProgressSummary(from: message) {
            events.append(.progress(summary))
        }
        lock.unlock()

        for event in events {
            onEvent?(event)
        }
    }
}

private func appServerItemIndicatesFailure(_ item: [String: Any]) -> Bool {
    let status = (item["status"] as? String ?? "").lowercased()
    if ["failed", "failure", "error"].contains(status) {
        return true
    }
    if let error = item["error"], !(error is NSNull) {
        return true
    }
    return false
}
