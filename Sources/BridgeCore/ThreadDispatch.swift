import Foundation

/// Phase 3 dispatcher: pure prompt/parse pieces for routing an unanchored
/// prompt batch by a one-shot model call. The service seam
/// (`dispatchRouteIfEnabled`) lives in BridgeService; everything here is
/// side-effect free and fully unit-testable.

/// Upper bound (ms) for the one-shot dispatch call: the dispatcher must
/// answer fast or lose (fallback: new thread) — it can never hold the batch
/// pipeline for a full job timeout.
public let threadDispatchTimeoutCapMs = 30_000

/// The routing decision for one unanchored batch: continue an existing live
/// thread, or open a new one (optionally proposing its name).
public struct ThreadDispatchDecision: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case continueThread(key: String)
        case newThread(name: String?)
    }

    public var action: Action

    public init(action: Action) {
        self.action = action
    }
}

/// Builds the one-shot routing prompt: a strict-JSON instruction, the live
/// thread digest (`key | status | summary | last activity`), the tie-break
/// rule (prefer "new" unless the message plainly continues existing work),
/// and the batch text.
public func dispatchPrompt(registryDigest: [BridgeThread], batchText: String) -> String {
    let digestLines = registryDigest.map { thread -> String in
        let summary = thread.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "\(thread.key) | \(thread.threadStatus.rawValue) | \(summary.isEmpty ? "(no summary)" : summary) | \(thread.lastActivityAt)"
    }
    return """
    Route this Apple Messages text to one of the live Codex threads below, or open a new one.

    Return exactly one JSON object and no markdown. Do not create files. Do not modify source code. Do not call tools.

    Required JSON shape (one of):
    {"action":"continue","threadKey":"<key copied exactly from the thread list>"}
    {"action":"new","name":"<short new-thread title>"}

    Rules:
    - Prefer "new" unless the message plainly continues an existing thread's work.
    - "continue" requires a threadKey copied exactly from the list below.
    - For "new", propose a short descriptive name; omit it if nothing fits.

    Live threads (key | status | summary | last activity):
    \(digestLines.joined(separator: "\n"))

    Message:
    \(batchText)
    """
}

/// Parses the dispatch reply into a decision. Tolerates code fences and
/// surrounding prose by extracting the first balanced JSON object. Returns
/// nil — the caller falls back to a new thread — for malformed JSON, unknown
/// actions, and `continue` keys that are not live; `new` passes an optional
/// (blank-normalized) name through.
public func parseThreadDispatchDecision(_ raw: String, liveKeys: Set<String>) -> ThreadDispatchDecision? {
    guard let object = firstJSONObject(in: raw),
          let action = (object["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
        return nil
    }
    switch action {
    case "continue":
        guard let key = (object["threadKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty,
              liveKeys.contains(key) else {
            return nil
        }
        return ThreadDispatchDecision(action: .continueThread(key: key))
    case "new":
        let name = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ThreadDispatchDecision(action: .newThread(name: name?.isEmpty == false ? name : nil))
    default:
        return nil
    }
}

/// Extracts the first balanced `{...}` region that parses as a JSON object,
/// scanning past prose and fence markers; string literals and escapes are
/// respected so braces inside values cannot unbalance the scan.
private func firstJSONObject(in text: String) -> [String: Any]? {
    let characters = Array(text)
    var start = 0
    while start < characters.count {
        guard characters[start] == "{" else {
            start += 1
            continue
        }
        var depth = 0
        var inString = false
        var escaped = false
        var end: Int?
        var cursor = start
        scan: while cursor < characters.count {
            let char = characters[cursor]
            if inString {
                if escaped {
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
            } else {
                switch char {
                case "\"": inString = true
                case "{": depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        end = cursor
                        break scan
                    }
                default: break
                }
            }
            cursor += 1
        }
        if let end,
           let data = String(characters[start...end]).data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return object
        }
        start += 1
    }
    return nil
}
