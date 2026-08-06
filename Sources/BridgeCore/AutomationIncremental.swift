import Foundation

package struct AutomationRolloutFileMetadata: Equatable, Sendable {
    package var identity: String
    package var size: UInt64
    package var modificationStamp: UInt64

    package init(identity: String, size: UInt64, modificationStamp: UInt64) {
        self.identity = identity
        self.size = size
        self.modificationStamp = modificationStamp
    }
}

package protocol AutomationRolloutFileSystem: Sendable {
    func discover(in directory: URL) throws -> [URL]
    func metadata(for file: URL) throws -> AutomationRolloutFileMetadata?
    func read(file: URL, offset: UInt64, length: Int) throws -> Data
}

package final class LocalAutomationRolloutFileSystem: AutomationRolloutFileSystem, @unchecked Sendable {
    package init() {}

    package func discover(in directory: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return enumerator.compactMap { value -> URL? in
            guard let file = value as? URL,
                  file.pathExtension == "jsonl",
                  file.lastPathComponent.hasPrefix("rollout-") else { return nil }
            return file
        }.sorted { $0.path < $1.path }
    }

    package func metadata(for file: URL) throws -> AutomationRolloutFileMetadata? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let size = (attributes[.size] as? NSNumber)?.uint64Value else { return nil }
        let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date) ?? .distantPast
        return AutomationRolloutFileMetadata(
            identity: "\(device):\(inode)",
            size: size,
            modificationStamp: modified.timeIntervalSinceReferenceDate.bitPattern
        )
    }

    package func read(file: URL, offset: UInt64, length: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: length) ?? Data()
    }
}

package enum IncrementalAutomationReadClassification: String, Equatable, Sendable {
    case valid
    case truncation
    case replacement
    case missing
    case malformedJSON
    case unsupportedEventShape
    case offsetBeyondEOF
    case unavailable
}

package struct IncrementalAutomationReadResult: Equatable, Sendable {
    package var runs: [CodexAutomationRunResult]
    package var cursor: AutomationScanCursor?
    package var classification: IncrementalAutomationReadClassification
    package var bytesRead: UInt64
}

package final class IncrementalAutomationRolloutReader: @unchecked Sendable {
    private let fileSystem: any AutomationRolloutFileSystem

    package init(fileSystem: any AutomationRolloutFileSystem = LocalAutomationRolloutFileSystem()) {
        self.fileSystem = fileSystem
    }

    package func read(
        file: URL,
        routeIds: Set<String>,
        cursor: AutomationScanCursor?,
        now: Date
    ) -> IncrementalAutomationReadResult {
        let metadata: AutomationRolloutFileMetadata
        do {
            guard let found = try fileSystem.metadata(for: file) else {
                return invalid(.missing, cursor: cursor, now: now)
            }
            metadata = found
        } catch {
            return invalid(.unavailable, cursor: cursor, now: now)
        }
        if let cursor {
            guard cursor.rolloutIdentity == metadata.identity else { return invalid(.replacement, cursor: cursor, now: now) }
            if let observed = cursor.observedFileSize, metadata.size < observed { return invalid(.truncation, cursor: cursor, now: now) }
            guard cursor.committedByteOffset <= metadata.size else { return invalid(.offsetBeyondEOF, cursor: cursor, now: now) }
            if cursor.observedFileSize == metadata.size,
               cursor.observedModificationStamp == metadata.modificationStamp {
                return IncrementalAutomationReadResult(runs: [], cursor: cursor, classification: .valid, bytesRead: 0)
            }
            if cursor.observedFileSize == metadata.size,
               let priorStamp = cursor.observedModificationStamp,
               priorStamp != metadata.modificationStamp {
                return invalid(.replacement, cursor: cursor, now: now)
            }
        }

        let offset = cursor?.committedByteOffset ?? 0
        let distance = metadata.size - offset
        guard distance <= UInt64(Int.max) else { return invalid(.offsetBeyondEOF, cursor: cursor, now: now) }
        let data: Data
        do {
            data = try fileSystem.read(file: file, offset: offset, length: Int(distance))
        } catch {
            return invalid(.unavailable, cursor: cursor, now: now)
        }
        guard UInt64(data.count) == distance else { return invalid(.unavailable, cursor: cursor, now: now, bytesRead: UInt64(data.count)) }

        let completeCount: Int
        if let newline = data.lastIndex(of: 0x0A) {
            completeCount = data.distance(from: data.startIndex, to: data.index(after: newline))
        } else {
            completeCount = 0
        }
        let complete = data.prefix(completeCount)
        guard let text = String(data: complete, encoding: .utf8) else {
            return invalid(.malformedJSON, cursor: cursor, now: now, bytesRead: UInt64(data.count))
        }

        var sessionId = cursor?.rolloutSessionId
        var pendingAutomationId = cursor?.pendingAutomationId
        var runs: [CodexAutomationRunResult] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let object = parseJSONObjectLine(String(rawLine)) else {
                return invalid(.malformedJSON, cursor: cursor, now: now, bytesRead: UInt64(data.count))
            }
            guard object["type"] is String else {
                return invalid(.unsupportedEventShape, cursor: cursor, now: now, bytesRead: UInt64(data.count))
            }
            let payload = object["payload"] as? [String: Any]
            if object["type"] as? String == "session_meta" {
                sessionId = payload?["id"] as? String ?? sessionId
                continue
            }
            if isCodexUserMessageObject(object) {
                pendingAutomationId = automationIdInUserMessageObject(object, routeIds: routeIds)
                continue
            }
            guard let taskPayload = taskCompletePayload(in: object),
                  let automationId = pendingAutomationId,
                  let sessionId else { continue }
            pendingAutomationId = nil
            guard let message = taskPayload["last_agent_message"] as? String else {
                return invalid(.unsupportedEventShape, cursor: cursor, now: now, bytesRead: UInt64(data.count))
            }
            let cleaned = sanitizedAutomationMessage(message)
            guard !cleaned.isEmpty else { continue }
            let deliveryId: String
            if let turnId = taskPayload["turn_id"] as? String, !turnId.isEmpty {
                deliveryId = "\(sessionId)#\(turnId)"
            } else {
                deliveryId = sessionId
            }
            runs.append(CodexAutomationRunResult(
                automationId: automationId,
                sessionId: deliveryId,
                completedAt: object["timestamp"] as? String,
                message: cleaned,
                path: file.path
            ))
        }

        let stamp = DateCodec.iso(now)
        var next = cursor ?? AutomationScanCursor(
            rolloutIdentity: metadata.identity,
            committedByteOffset: 0,
            lastCompleteTurnId: nil,
            discoveredAt: stamp,
            updatedAt: stamp
        )
        next.committedByteOffset = offset + UInt64(completeCount)
        next.lastCompleteTurnId = runs.last?.sessionId ?? next.lastCompleteTurnId
        next.updatedAt = stamp
        next.observedFileSize = metadata.size
        next.observedModificationStamp = metadata.modificationStamp
        next.pendingFragmentSize = UInt64(data.count - completeCount)
        next.rolloutSessionId = sessionId
        next.pendingAutomationId = pendingAutomationId
        return IncrementalAutomationReadResult(
            runs: runs.sorted { ($0.completedAt ?? "", $0.sessionId) < ($1.completedAt ?? "", $1.sessionId) },
            cursor: next,
            classification: .valid,
            bytesRead: UInt64(data.count)
        )
    }

    private func invalid(
        _ classification: IncrementalAutomationReadClassification,
        cursor: AutomationScanCursor? = nil,
        now: Date? = nil,
        bytesRead: UInt64 = 0
    ) -> IncrementalAutomationReadResult {
        var invalidated = cursor
        if invalidated != nil, let now {
            invalidated?.invalidationReason = classification.rawValue
            invalidated?.invalidatedAt = DateCodec.iso(now)
            invalidated?.updatedAt = DateCodec.iso(now)
            invalidated?.matchWindowStartedAt = nil
            invalidated?.lastMatchAt = nil
            invalidated?.matchedNonemptyCompletion = false
        }
        return IncrementalAutomationReadResult(runs: [], cursor: invalidated, classification: classification, bytesRead: bytesRead)
    }
}

internal let automationCursorAuthorityDelay: TimeInterval = 48 * 60 * 60

internal func automationCursorRecordingComparison(
    _ cursor: AutomationScanCursor,
    matched: Bool,
    nonemptyCompletion: Bool,
    now: Date
) -> AutomationScanCursor {
    var next = cursor
    let stamp = DateCodec.iso(now)
    next.updatedAt = stamp
    if matched {
        next.invalidationReason = nil
        next.invalidatedAt = nil
        if next.matchWindowStartedAt == nil { next.matchWindowStartedAt = stamp }
        next.lastMatchAt = stamp
        if nonemptyCompletion { next.matchedNonemptyCompletion = true }
    } else {
        next.matchWindowStartedAt = nil
        next.lastMatchAt = nil
        next.matchedNonemptyCompletion = false
        next.lastMismatchAt = stamp
    }
    return next
}

internal func automationCursorIsAuthorityEligible(_ cursor: AutomationScanCursor, now: Date) -> Bool {
    guard cursor.invalidatedAt == nil,
          cursor.matchedNonemptyCompletion == true,
          let startedAt = cursor.matchWindowStartedAt.flatMap(DateCodec.parse) else { return false }
    return now.timeIntervalSince(startedAt) >= automationCursorAuthorityDelay
}
