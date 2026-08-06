import CryptoKit
import Foundation

package struct AutomationRolloutFileMetadata: Equatable, Sendable {
    package var identity: String
    package var size: UInt64
    package var modificationStamp: UInt64
    package var changeStamp: UInt64
    package var membershipFingerprint: String?

    package init(
        identity: String,
        size: UInt64,
        modificationStamp: UInt64,
        changeStamp: UInt64 = 0,
        membershipFingerprint: String? = nil
    ) {
        self.identity = identity
        self.size = size
        self.modificationStamp = modificationStamp
        self.changeStamp = changeStamp
        self.membershipFingerprint = membershipFingerprint
    }
}

package protocol AutomationRolloutFileSystem: Sendable {
    func discover(in directory: URL) throws -> [URL]
    func directoryMetadata(for directory: URL) throws -> AutomationRolloutFileMetadata?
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
        guard let metadata = try strictFileMetadata(at: file) else { return nil }
        return AutomationRolloutFileMetadata(
            identity: metadata.identity,
            size: metadata.size,
            modificationStamp: metadata.modificationStamp,
            changeStamp: metadata.changeStamp
        )
    }

    package func directoryMetadata(for directory: URL) throws -> AutomationRolloutFileMetadata? {
        guard var metadata = try metadata(for: directory) else { return nil }
        // Directory timestamps are not a sufficient membership token on every
        // supported file system (their resolution can be coarser than a scan).
        // Include the complete descendant membership so changes in nested
        // directories cannot evade a stable-snapshot check between discovery
        // and parsing. Only the digest survives this call; no path is persisted.
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )
        var entries: [String] = []
        while let entry = enumerator?.nextObject() as? URL {
            let values = try entry.resourceValues(forKeys: keys)
            let kind = values.isSymbolicLink == true ? "l" : values.isDirectory == true ? "d" : values.isRegularFile == true ? "f" : "o"
            let relative = String(entry.path.dropFirst(directory.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            entries.append("\(kind):\(relative)")
        }
        let membership = Data(entries.sorted().joined(separator: "\u{0}").utf8)
        metadata.size = UInt64(entries.count)
        metadata.membershipFingerprint = automationSHA256(membership)
        return metadata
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
        now: Date,
        expectedMetadata: AutomationRolloutFileMetadata? = nil
    ) -> IncrementalAutomationReadResult {
        var auxiliaryBytesRead: UInt64 = 0
        let metadata: AutomationRolloutFileMetadata
        do {
            guard let found = try fileSystem.metadata(for: file) else {
                return invalid(.missing, cursor: cursor, now: now)
            }
            if let expectedMetadata, found != expectedMetadata {
                return invalid(.unavailable, cursor: cursor, now: now)
            }
            metadata = expectedMetadata ?? found
        } catch {
            return invalid(.unavailable, cursor: cursor, now: now)
        }
        if let cursor {
            guard cursor.rolloutIdentity == metadata.identity else { return invalid(.replacement, cursor: cursor, now: now) }
            if let observed = cursor.observedFileSize, metadata.size < observed { return invalid(.truncation, cursor: cursor, now: now) }
            guard cursor.committedByteOffset <= metadata.size else { return invalid(.offsetBeyondEOF, cursor: cursor, now: now) }
            if cursor.observedFileSize == metadata.size,
               cursor.observedModificationStamp == metadata.modificationStamp,
               cursor.observedChangeStamp == metadata.changeStamp {
                return IncrementalAutomationReadResult(runs: [], cursor: cursor, classification: .valid, bytesRead: 0)
            }
            if cursor.observedFileSize == metadata.size,
               (cursor.observedModificationStamp != metadata.modificationStamp ||
                cursor.observedChangeStamp != metadata.changeStamp) {
                return invalid(.replacement, cursor: cursor, now: now)
            }
            if metadata.size > (cursor.observedFileSize ?? cursor.committedByteOffset),
               cursor.committedByteOffset > 0 {
                guard cursor.continuityEvidenceVersion == automationContinuityEvidenceVersion,
                      let expected = cursor.committedBoundaryFingerprint,
                      let boundaryLength = cursor.committedBoundaryLength,
                      boundaryLength <= cursor.committedByteOffset,
                      boundaryLength <= UInt64(Int.max) else {
                    return invalid(.replacement, cursor: cursor, now: now)
                }
                let boundary: Data
                do {
                    boundary = try fileSystem.read(
                        file: file,
                        offset: cursor.committedByteOffset - boundaryLength,
                        length: Int(boundaryLength)
                    )
                } catch {
                    return invalid(.unavailable, cursor: cursor, now: now)
                }
                auxiliaryBytesRead &+= UInt64(boundary.count)
                guard UInt64(boundary.count) == boundaryLength,
                      automationBoundaryFingerprint(
                        boundary,
                        committedOffset: cursor.committedByteOffset,
                        boundaryLength: boundaryLength
                      ) == expected else {
                    return invalid(.replacement, cursor: cursor, now: now, bytesRead: UInt64(boundary.count))
                }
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
        guard UInt64(data.count) == distance else { return invalid(.unavailable, cursor: cursor, now: now, bytesRead: auxiliaryBytesRead + UInt64(data.count)) }

        let completeCount: Int
        if let newline = data.lastIndex(of: 0x0A) {
            completeCount = data.distance(from: data.startIndex, to: data.index(after: newline))
        } else {
            completeCount = 0
        }
        let complete = data.prefix(completeCount)
        guard let text = String(data: complete, encoding: .utf8) else {
            return invalid(.malformedJSON, cursor: cursor, now: now, bytesRead: auxiliaryBytesRead + UInt64(data.count))
        }

        var sessionId = cursor?.rolloutSessionId
        var pendingAutomationId = cursor?.pendingAutomationId
        var runs: [CodexAutomationRunResult] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let object = parseJSONObjectLine(String(rawLine)) else {
                return invalid(.malformedJSON, cursor: cursor, now: now, bytesRead: auxiliaryBytesRead + UInt64(data.count))
            }
            guard object["type"] is String else {
                return invalid(.unsupportedEventShape, cursor: cursor, now: now, bytesRead: auxiliaryBytesRead + UInt64(data.count))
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
                return invalid(.unsupportedEventShape, cursor: cursor, now: now, bytesRead: auxiliaryBytesRead + UInt64(data.count))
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
        next.observedChangeStamp = metadata.changeStamp
        next.pendingFragmentSize = UInt64(data.count - completeCount)
        next.rolloutSessionId = sessionId
        next.pendingAutomationId = pendingAutomationId
        let boundaryLength = min(next.committedByteOffset, automationContinuityBoundaryLength)
        if boundaryLength > 0 {
            do {
                let boundary = try fileSystem.read(
                    file: file,
                    offset: next.committedByteOffset - boundaryLength,
                    length: Int(boundaryLength)
                )
                guard UInt64(boundary.count) == boundaryLength else {
                    return invalid(.unavailable, cursor: cursor, now: now, bytesRead: auxiliaryBytesRead + UInt64(data.count + boundary.count))
                }
                auxiliaryBytesRead &+= UInt64(boundary.count)
                next.committedBoundaryLength = boundaryLength
                next.committedBoundaryFingerprint = automationBoundaryFingerprint(
                    boundary,
                    committedOffset: next.committedByteOffset,
                    boundaryLength: boundaryLength
                )
                next.continuityEvidenceVersion = automationContinuityEvidenceVersion
            } catch {
                return invalid(.unavailable, cursor: cursor, now: now, bytesRead: auxiliaryBytesRead + UInt64(data.count))
            }
        }
        return IncrementalAutomationReadResult(
            runs: runs.sorted { ($0.completedAt ?? "", $0.sessionId) < ($1.completedAt ?? "", $1.sessionId) },
            cursor: next,
            classification: .valid,
            bytesRead: auxiliaryBytesRead + UInt64(data.count)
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

private let automationContinuityEvidenceVersion = 2
private let automationContinuityBoundaryLength: UInt64 = 4_096

private func automationBoundaryFingerprint(
    _ data: Data,
    committedOffset: UInt64,
    boundaryLength: UInt64
) -> String {
    var evidence = Data("codex-automation-continuity-v2\u{0}".utf8)
    for value in [committedOffset, boundaryLength] {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { evidence.append(contentsOf: $0) }
    }
    evidence.append(data)
    return automationSHA256(evidence)
}

private func automationSHA256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
    if matched {
        let beginsWindow = next.matchWindowStartedAt == nil
        let recordsFirstNonempty = nonemptyCompletion && next.matchedNonemptyCompletion != true
        let clearsInvalidation = next.invalidationReason != nil || next.invalidatedAt != nil
        guard beginsWindow || recordsFirstNonempty || clearsInvalidation else { return next }
        next.updatedAt = stamp
        next.invalidationReason = nil
        next.invalidatedAt = nil
        if beginsWindow { next.matchWindowStartedAt = stamp }
        next.lastMatchAt = stamp
        if nonemptyCompletion { next.matchedNonemptyCompletion = true }
    } else {
        let alreadyMismatched = next.matchWindowStartedAt == nil
            && next.lastMatchAt == nil
            && next.matchedNonemptyCompletion != true
            && next.lastMismatchAt != nil
        guard !alreadyMismatched else { return next }
        next.updatedAt = stamp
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
