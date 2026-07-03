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

    public func isExpired(now: Date) -> Bool {
        if pinned == true { return false }
        guard let expiresAt, let deadline = DateCodec.parse(expiresAt) else { return false }
        return deadline <= now
    }

    public func isLive(now: Date) -> Bool {
        closedAt == nil && !isExpired(now: now)
    }
}

public struct SentMessageRef: Codable, Equatable, Sendable {
    public var guid: String
    public var threadKey: String
    public var sentAt: String
    public var kind: String   // "reply" | "progress" | "question" | "automation"

    public init(guid: String, threadKey: String, sentAt: String, kind: String) {
        self.guid = guid
        self.threadKey = threadKey
        self.sentAt = sentAt
        self.kind = kind
    }
}

public let maxSentMessageIndexEntries = 200

/// Reserved keys that slug generation must never produce for new threads.
public let reservedThreadKeys: Set<String> = ["desktop"]

public func threadKeySlug(from preview: String, existingKeys: some Collection<String>) -> String {
    let lowered = preview.lowercased()
    let scalars = lowered.unicodeScalars.map { scalar -> Character in
        CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
    }
    let words = String(scalars).split(whereSeparator: \.isWhitespace)
    var slug = ""
    for word in words {
        let candidate = slug.isEmpty ? String(word) : "\(slug)-\(word)"
        if candidate.count > 32 { break }
        slug = candidate
    }
    if slug.isEmpty { slug = "task" }
    let taken = Set(existingKeys)
    if !taken.contains(slug), !reservedThreadKeys.contains(slug) { return slug }
    var counter = 2
    while taken.contains("\(slug)-\(counter)") { counter += 1 }
    return "\(slug)-\(counter)"
}
