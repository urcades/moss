import Foundation

/// Shared parsing for line-delimited JSON objects (app-server RPC lines,
/// Codex session rollout JSONL, permission block streams).
internal func parseJSONObjectLine(_ line: String) -> [String: Any]? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
    return parseJSONObjectLine(data)
}

internal func parseJSONObjectLine(_ data: Data) -> [String: Any]? {
    guard !data.isEmpty else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}
