import Foundation

/// Typed view of `BridgeThread.status` — stored raw so on-disk state keeps
/// exact strings, mirroring the ActiveJobStatus pattern.
public enum ThreadStatus: String, CaseIterable, Codable, Equatable, Sendable {
    case idle
    case running
    case waitingForUser
    case failed
}

public struct BridgeThread: Codable, Equatable, Sendable {
    public var key: String
    public var displayName: String
    public var recipient: String
    public var service: String
    public var cwd: String?
    public var codexThreadId: String?
    /// Stable receipt-time routing identity for fixed Day/Night conversation
    /// tasks. Nil keeps pre-v0.10.0 and pinned automation records decodable.
    public var timeSliceId: String?
    public var status: String
    public var summary: String?
    public var createdAt: String
    public var lastActivityAt: String
    public var expiresAt: String?
    public var pinned: Bool?
    public var activeJob: ActiveJob?
    public var closedAt: String?

    public init(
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

    public var threadStatus: ThreadStatus { ThreadStatus(rawValue: status) ?? .idle }

    /// An unparseable `expiresAt` fails open (never expires) by design.
    public func isExpired(now: Date) -> Bool {
        if pinned == true { return false }
        guard let expiresAt, let deadline = DateCodec.parse(expiresAt) else { return false }
        return deadline <= now
    }

    public func isLive(now: Date) -> Bool {
        closedAt == nil && !isExpired(now: now)
    }
}

/// Typed view of `SentMessageRef.kind` — stored raw so on-disk state keeps
/// exact strings, mirroring the ThreadStatus pattern.
public enum SentMessageKind: String, CaseIterable, Codable, Equatable, Sendable {
    case reply
    case progress
    case question
    case automation
}

public struct SentMessageRef: Codable, Equatable, Sendable {
    public var guid: String
    public var threadKey: String
    public var sentAt: String
    public var kind: String

    public init(guid: String, threadKey: String, sentAt: String, kind: String) {
        self.guid = guid
        self.threadKey = threadKey
        self.sentAt = sentAt
        self.kind = kind
    }

    public init(guid: String, threadKey: String, sentAt: String, kind: SentMessageKind) {
        self.init(guid: guid, threadKey: threadKey, sentAt: sentAt, kind: kind.rawValue)
    }

    public var messageKind: SentMessageKind? { SentMessageKind(rawValue: kind) }
}

/// Bounds the `BridgeState.sentMessageIndex` ring buffer of bridge-sent
/// message GUIDs used for inline-reply/tapback anchoring.
public let maxSentMessageIndexEntries = 200

/// Reserved keys that slug generation must never produce for new threads.
public let reservedThreadKeys: Set<String> = ["desktop"]

/// Builds a stable thread key from a prompt preview: whole words are
/// kebab-cased and accumulated up to a 32-char base cap (a first word longer
/// than the cap is prefix-truncated rather than dropped). "task" is the
/// fallback only for empty/unslugable previews. Collisions with existing or
/// reserved keys append a counter suffix (-2, -3, …), which may exceed the
/// base cap deliberately.
public func threadKeySlug(from preview: String, existingKeys: some Collection<String>) -> String {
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
public enum TapbackKind: Int, Sendable {
    case loved = 2000
    case liked = 2001
    case disliked = 2002
    case laughed = 2003
    case emphasized = 2004
    case questioned = 2005
}

public enum TapbackAction: String, Sendable {
    case added
    case removed
}

public struct TapbackEvent: Equatable, Sendable {
    public var action: TapbackAction
    public var kind: TapbackKind?
    public var reaction: String

    public init?(associatedMessageType: Int?, emoji: String?) {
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
public func normalizedAssociatedMessageGuid(_ raw: String?) -> String? {
    guard let raw, !raw.isEmpty else { return nil }
    if let slash = raw.firstIndex(of: "/"), raw.hasPrefix("p:") {
        return String(raw[raw.index(after: slash)...])
    }
    return raw
}
