import BridgeCore
import Foundation

internal final class CapabilitySmokeEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: Int32?
    private var thread: String?
    private var turn: String?

    func setProcessPid(_ value: Int32) {
        lock.lock()
        pid = value
        lock.unlock()
    }

    func processPid() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        return pid
    }

    func setThreadId(_ value: String) {
        lock.lock()
        thread = value
        lock.unlock()
    }

    func threadId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return thread
    }

    func setTurnId(_ value: String) {
        lock.lock()
        turn = value
        lock.unlock()
    }

    func turnId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return turn
    }
}

internal struct AppServerCallbackSmokeRecord: Sendable {
    var method: String
    var requestId: String
    var prompt: String
    var answer: String
}

internal final class AppServerCallbackSmokeRecords: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [AppServerCallbackSmokeRecord] = []

    func append(method: String, requestId: String, prompt: String, answer: String) {
        lock.lock()
        records.append(AppServerCallbackSmokeRecord(method: method, requestId: requestId, prompt: prompt, answer: answer))
        lock.unlock()
    }

    func snapshot() -> [AppServerCallbackSmokeRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }
}

internal func callbackPromptSummary(params: [String: Any]?) -> String {
    let candidates = [
        params?["prompt"] as? String,
        params?["message"] as? String,
        (params?["request"] as? [String: Any])?["message"] as? String
    ].compactMap { $0 }
    if let candidate = candidates.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
        return callbackSmokeTruncate(cleanPlainText(candidate), limit: 160)
    }
    let questions = params?["questions"] as? [[String: Any]] ?? []
    let questionText = questions.compactMap { question -> String? in
        let id = question["id"] as? String
        let header = question["header"] as? String
        let body = question["question"] as? String ?? question["prompt"] as? String
        return [id, header, body]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ": ")
    }.joined(separator: " | ")
    if !questionText.isEmpty {
        return callbackSmokeTruncate(cleanPlainText(questionText), limit: 160)
    }
    return callbackSmokeTruncate(cleanPlainText(searchableText(params ?? [:])), limit: 160)
}

private func callbackSmokeTruncate(_ value: String, limit: Int) -> String {
    guard value.count > limit else { return value }
    let index = value.index(value.startIndex, offsetBy: limit)
    return String(value[..<index])
}
