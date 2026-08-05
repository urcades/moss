import Foundation

internal func markerEvents(in text: String) -> [CodexStreamEvent] {
    text.components(separatedBy: .newlines).compactMap { line in
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let markers: [(String, (String) -> CodexStreamEvent)] = [
            ("BRIDGE_PROGRESS:", { .progress($0) }),
            ("BRIDGE_ASK_USER:", { .question($0) }),
            ("BRIDGE_BLOCKED:", { .blocker($0) })
        ]
        for (prefix, makeEvent) in markers where trimmed.range(of: prefix, options: [.caseInsensitive, .anchored]) != nil {
            let text = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : makeEvent(text)
        }
        return nil
    }
}
