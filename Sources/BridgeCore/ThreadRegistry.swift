import Foundation

/// Typed view of `BridgeThread.status` — stored raw so on-disk state keeps
/// exact strings, mirroring the ActiveJobStatus pattern.
package enum ThreadStatus: String, CaseIterable, Codable, Equatable, Sendable {
    case idle
    case running
    case waitingForUser
    case failed
}

package struct BridgeThread: Codable, Equatable, Sendable {
    package var key: String
    package var displayName: String
    package var recipient: String
    package var service: String
    package var cwd: String?
    package var codexThreadId: String?
    /// Stable receipt-time routing identity for fixed Day/Night conversation
    /// tasks. Nil keeps pre-v0.10.0 and pinned automation records decodable.
    package var timeSliceId: String?
    package var status: String
    package var summary: String?
    package var createdAt: String
    package var lastActivityAt: String
    package var expiresAt: String?
    package var pinned: Bool?
    package var activeJob: ActiveJob?
    package var closedAt: String?

    package init(
        key: String,
        displayName: String,
        recipient: String,
        service: String,
        cwd: String? = nil,
        codexThreadId: String? = nil,
        timeSliceId: String? = nil,
        status: String = ThreadStatus.idle.rawValue,
        summary: String? = nil,
        createdAt: String,
        lastActivityAt: String,
        expiresAt: String? = nil,
        pinned: Bool? = nil,
        activeJob: ActiveJob? = nil,
        closedAt: String? = nil
    ) {
        self.key = key
        self.displayName = displayName
        self.recipient = recipient
        self.service = service
        self.cwd = cwd
        self.codexThreadId = codexThreadId
        self.timeSliceId = timeSliceId
        self.status = status
        self.summary = summary
        self.createdAt = createdAt
        self.lastActivityAt = lastActivityAt
        self.expiresAt = expiresAt
        self.pinned = pinned
        self.activeJob = activeJob
        self.closedAt = closedAt
    }

    package var threadStatus: ThreadStatus { ThreadStatus(rawValue: status) ?? .idle }

    /// An unparseable `expiresAt` fails open (never expires) by design.
    package func isExpired(now: Date) -> Bool {
        if pinned == true { return false }
        guard let expiresAt, let deadline = DateCodec.parse(expiresAt) else { return false }
        return deadline <= now
    }

    package func isLive(now: Date) -> Bool {
        closedAt == nil && !isExpired(now: now)
    }
}

/// Typed view of `SentMessageRef.kind` — stored raw so on-disk state keeps
/// exact strings, mirroring the ThreadStatus pattern.
package enum SentMessageKind: String, CaseIterable, Codable, Equatable, Sendable {
    case reply
    case progress
    case question
    case automation
}

package struct SentMessageRef: Codable, Equatable, Sendable {
    package var guid: String
    package var threadKey: String
    package var sentAt: String
    package var kind: String

    package init(guid: String, threadKey: String, sentAt: String, kind: String) {
        self.guid = guid
        self.threadKey = threadKey
        self.sentAt = sentAt
        self.kind = kind
    }

    package init(guid: String, threadKey: String, sentAt: String, kind: SentMessageKind) {
        self.init(guid: guid, threadKey: threadKey, sentAt: sentAt, kind: kind.rawValue)
    }

    package var messageKind: SentMessageKind? { SentMessageKind(rawValue: kind) }
}

/// Bounds the `BridgeState.sentMessageIndex` ring buffer of bridge-sent
/// message GUIDs used for inline-reply/tapback anchoring.
internal let maxSentMessageIndexEntries = 200

/// Reserved keys that slug generation must never produce for new threads.
internal let reservedThreadKeys: Set<String> = ["desktop"]

/// Builds a stable thread key from a prompt preview: whole words are
/// kebab-cased and accumulated up to a 32-char base cap (a first word longer
/// than the cap is prefix-truncated rather than dropped). "task" is the
/// fallback only for empty/unslugable previews. Collisions with existing or
/// reserved keys append a counter suffix (-2, -3, …), which may exceed the
/// base cap deliberately.
internal func threadKeySlug(from preview: String, existingKeys: some Collection<String>) -> String {
    let lowered = preview.lowercased()
    let scalars = lowered.unicodeScalars.map { scalar -> Character in
        CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
    }
    let words = String(scalars).split(whereSeparator: \.isWhitespace)
    var slug = ""
    for word in words {
        let candidate = slug.isEmpty ? String(word) : "\(slug)-\(word)"
        if candidate.count > 32 {
            if slug.isEmpty { slug = String(word.prefix(32)) }
            break
        }
        slug = candidate
    }
    if slug.isEmpty { slug = "task" }
    let taken = Set(existingKeys)
    if !taken.contains(slug), !reservedThreadKeys.contains(slug) { return slug }
    var counter = 2
    while taken.contains("\(slug)-\(counter)") { counter += 1 }
    return "\(slug)-\(counter)"
}

/// Apple's six built-in tapback add-codes. Type 2006 carries a custom emoji
/// in `associated_message_emoji`; removal events mirror these as 3000-3006.
package enum TapbackKind: Int, Sendable {
    case loved = 2000
    case liked = 2001
    case disliked = 2002
    case laughed = 2003
    case emphasized = 2004
    case questioned = 2005
}

package enum TapbackAction: String, Sendable {
    case added
    case removed
}

package struct TapbackEvent: Equatable, Sendable {
    package var action: TapbackAction
    package var kind: TapbackKind?
    package var reaction: String

    package init?(associatedMessageType: Int?, emoji: String?) {
        guard let type = associatedMessageType else { return nil }
        let addCode: Int
        switch type {
        case 2000...2006:
            action = .added
            addCode = type
        case 3000...3006:
            action = .removed
            addCode = type - 1000
        default:
            return nil
        }
        kind = TapbackKind(rawValue: addCode)
        switch addCode {
        case 2000: reaction = "❤️"
        case 2001: reaction = "👍"
        case 2002: reaction = "👎"
        case 2003: reaction = "😂"
        case 2004: reaction = "‼️"
        case 2005: reaction = "❓"
        case 2006: reaction = emoji?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "a custom emoji"
        default: return nil
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Messages stores tapback targets as "p:<part>/<guid>"; strip the part prefix.
internal func normalizedAssociatedMessageGuid(_ raw: String?) -> String? {
    guard let raw, !raw.isEmpty else { return nil }
    if let slash = raw.firstIndex(of: "/"), raw.hasPrefix("p:") {
        return String(raw[raw.index(after: slash)...])
    }
    return raw
}
