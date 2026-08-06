import Foundation

package protocol ReplySink: Sendable {
    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence
    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence
}

package struct OutboundDeliveryFailure: Error, CustomStringConvertible, Sendable {
    package var message: String
    package var evidence: OutboundDeliveryEvidence?

    package init(message: String, evidence: OutboundDeliveryEvidence? = nil) {
        self.message = message
        self.evidence = evidence
    }

    package var description: String { message }
}

internal func outgoingTextEvidenceSQL(afterRowId: Int64, text: String) -> String {
    let literal = sqlQuotedLiteral(text)
    return outboundEvidenceSQL(
        columns: ["m.ROWID", "COALESCE(m.error, 0)", "COALESCE(m.date_delivered, 0)", "COALESCE(m.guid, '')"],
        conditions: [
            "m.is_from_me = 1",
            "m.ROWID > \(afterRowId)",
            """
            (
                COALESCE(m.text, '') = \(literal)
                OR instr(COALESCE(m.attributedBody, x''), CAST(\(literal) AS BLOB)) > 0
              )
            """
        ]
    )
}

internal func messagesTextDeliveryEvidence(messagesDbPath: String, afterRowId: Int64, text: String, runner: ProcessRunner = ProcessRunner()) async throws -> OutboundDeliveryEvidence {
    try await messagesTextDeliveryEvidence(database: CLIMessagesDatabase(path: messagesDbPath, runner: runner), afterRowId: afterRowId, text: text)
}

internal func messagesTextDeliveryEvidence(database: any MessagesDatabaseQuerying, afterRowId: Int64, text: String) async throws -> OutboundDeliveryEvidence {
    let fields = try await queryOutboundEvidenceFields(database: database, sql: outgoingTextEvidenceSQL(afterRowId: afterRowId, text: text))
    guard fields.count == 4 else {
        throw OutboundDeliveryFailure(message: "Messages did not create an outgoing text row containing the sent text.")
    }
    let rowId = Int64(fields[0])
    let error = Int(fields[1]) ?? 0
    let delivered = Int64(fields[2]) ?? 0
    let guid = fields[3]
    let detail = delivered > 0
        ? "Messages created and delivered an outgoing text row."
        : "Messages created an outgoing text row that is not yet delivered."
    let evidence = OutboundDeliveryEvidence(
        transport: "AppleScript+MessagesDB",
        dbRowId: rowId,
        dbError: error,
        dateDelivered: delivered,
        detail: detail,
        dbGuid: guid.isEmpty ? nil : guid
    )
    if error != 0 {
        throw OutboundDeliveryFailure(
            message: "Messages created an outgoing text row \(fields[0]), but recorded error=\(error), date_delivered=\(delivered).",
            evidence: evidence
        )
    }
    return evidence
}

/// SQL locating the newest outgoing attachment row after `afterRowId`,
/// optionally filtered to the original transfer name.
internal func outgoingAttachmentEvidenceSQL(afterRowId: Int64, originalFileName: String?) -> String {
    var conditions = ["m.is_from_me = 1", "m.ROWID > \(afterRowId)"]
    if let originalFileName {
        conditions.append("a.transfer_name = \(sqlQuotedLiteral(originalFileName))")
    }
    return outboundEvidenceSQL(
        columns: ["m.ROWID", "COALESCE(m.error, 0)", "COALESCE(a.transfer_state, 0)", "COALESCE(m.date_delivered, 0)", "COALESCE(m.guid, '')"],
        joins: [
            "JOIN message_attachment_join maj ON maj.message_id = m.ROWID",
            "JOIN attachment a ON a.ROWID = maj.attachment_id"
        ],
        conditions: conditions
    )
}

package final class AppleMessagesReplySink: ReplySink {
    private let osascriptCommand: String
    private let chunkSize: Int
    private let database: (any MessagesDatabaseQuerying)?
    private let runner: ProcessRunner
    private let attachmentVerificationTimeoutMs: Int
    private let clipboardAttachmentAttempts: Int

    package convenience init(
        osascriptCommand: String = "/usr/bin/osascript",
        chunkSize: Int = BridgeConstants.defaultChunkSize,
        messagesDbPath: String? = nil,
        runner: ProcessRunner = ProcessRunner(),
        databaseMode: MessagesDatabaseMode = .cli,
        attachmentVerificationTimeoutMs: Int = 8_000,
        clipboardAttachmentAttempts: Int = 2
    ) {
        self.init(
            osascriptCommand: osascriptCommand,
            chunkSize: chunkSize,
            messagesDbPath: messagesDbPath,
            runner: runner,
            database: messagesDbPath.map { MessagesDatabaseRouter(path: $0, mode: databaseMode, runner: runner) },
            attachmentVerificationTimeoutMs: attachmentVerificationTimeoutMs,
            clipboardAttachmentAttempts: clipboardAttachmentAttempts
        )
    }

    internal init(
        osascriptCommand: String,
        chunkSize: Int,
        messagesDbPath: String?,
        runner: ProcessRunner,
        database: (any MessagesDatabaseQuerying)?,
        attachmentVerificationTimeoutMs: Int,
        clipboardAttachmentAttempts: Int
    ) {
        self.osascriptCommand = osascriptCommand
        self.chunkSize = chunkSize
        self.runner = runner
        self.database = database
        self.attachmentVerificationTimeoutMs = attachmentVerificationTimeoutMs
        self.clipboardAttachmentAttempts = max(1, clipboardAttachmentAttempts)
    }

    package func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        let chunks = chunkMessageText(text, chunkSize: chunkSize)
        var lastEvidence: OutboundDeliveryEvidence?
        for chunk in chunks {
            let beforeRowId = try await latestOutgoingMessageRowId()
            try await sendChunk(recipient: recipient, service: service, text: chunk)
            lastEvidence = try await verifyTextSend(afterRowId: beforeRowId, text: chunk)
        }
        if var evidence = lastEvidence {
            evidence.detail = [evidence.detail, "Messages accepted \(chunks.count) text chunk(s)."].compactMap { $0 }.joined(separator: " ")
            return evidence
        }
        return OutboundDeliveryEvidence(transport: "AppleScript", detail: "No non-empty text chunks to send.")
    }

    package func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        let serviceType = service.lowercased().contains("sms") ? "SMS" : "iMessage"
        let sendPath = isClipboardSendableImage(filePath)
            ? try await preferredImageSendPath(from: filePath)
            : filePath
        let beforeRowId = try await latestOutgoingMessageRowId()
        do {
            let lines = appleMessagesAttachmentScriptLines()
            let args = lines.flatMap { ["-e", $0] } + ["--", recipient, serviceType, sendPath]
            _ = try await runner.run(osascriptCommand, args, timeoutMs: ProcessTimeoutPolicy.attachmentAppleScriptMilliseconds)
            return try await verifyAttachmentSend(afterRowId: beforeRowId, originalFileName: URL(fileURLWithPath: sendPath).lastPathComponent)
        } catch {
            guard isClipboardSendableImage(filePath) else { throw error }
            var evidence = try await sendClipboardImage(recipient: recipient, serviceType: serviceType, filePath: sendPath)
            evidence.detail = [evidence.detail, "Succeeded via clipboard compatibility fallback."].compactMap { $0 }.joined(separator: " ")
            return evidence
        }
    }

    private func preferredImageSendPath(from filePath: String) async throws -> String {
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        if ext == "jpg" || ext == "jpeg" {
            return filePath
        }
        return try await createClipboardFriendlyJPEG(from: filePath) ?? filePath
    }

    private func sendClipboardImage(recipient: String, serviceType: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        let lines = appleMessagesClipboardImageScriptLines()
        let args = lines.flatMap { ["-e", $0] } + ["--", smsURLRecipient(recipient), serviceType, filePath]
        var lastNoRowFailure: OutboundDeliveryFailure?
        for attempt in 1...clipboardAttachmentAttempts {
            let fallbackBeforeRowId = try await latestOutgoingMessageRowId()
            _ = try await runner.run(osascriptCommand, args, timeoutMs: ProcessTimeoutPolicy.attachmentAppleScriptMilliseconds)
            do {
                var evidence = try await verifyAttachmentSend(afterRowId: fallbackBeforeRowId, originalFileName: nil)
                if attempt > 1 {
                    evidence.detail = [evidence.detail, "Succeeded after clipboard retry \(attempt)."].compactMap { $0 }.joined(separator: " ")
                }
                return evidence
            } catch let failure as OutboundDeliveryFailure {
                if failure.evidence != nil {
                    throw failure
                }
                lastNoRowFailure = failure
            }
        }
        throw lastNoRowFailure ?? OutboundDeliveryFailure(message: "Messages did not create an outgoing attachment row.")
    }

    private func createClipboardFriendlyJPEG(from filePath: String) async throws -> String? {
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        guard ["png", "jpg", "jpeg", "tif", "tiff", "heic", "bmp", "webp"].contains(ext) else { return nil }
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("MessagesCodexBridgeAttachments", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent("\(UUID().uuidString).jpg")
        _ = try await runner.run("/usr/bin/sips", ["-s", "format", "jpeg", "-s", "formatOptions", "82", "-Z", "1600", filePath, "--out", output.path], timeoutMs: ProcessTimeoutPolicy.imageConversionMilliseconds)
        guard FileManager.default.fileExists(atPath: output.path) else { return nil }
        return output.path
    }

    private func latestOutgoingMessageRowId() async throws -> Int64 {
        guard let database else { return 0 }
        return try await BridgeCore.latestOutgoingMessageRowId(database: database)
    }

    private func verifyTextSend(afterRowId: Int64, text: String) async throws -> OutboundDeliveryEvidence {
        guard let database else {
            return OutboundDeliveryEvidence(transport: "AppleScript", detail: "No Messages database configured for text verification.")
        }
        let deadline = Date().addingTimeInterval(3)
        var lastFailure: OutboundDeliveryFailure?
        repeat {
            do {
                return try await messagesTextDeliveryEvidence(database: database, afterRowId: afterRowId, text: text)
            } catch let error as OutboundDeliveryFailure {
                if error.evidence != nil { throw error }
                lastFailure = error
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        } while Date() < deadline
        throw lastFailure ?? OutboundDeliveryFailure(message: "Messages did not create an outgoing text row containing the sent text.")
    }

    private func verifyAttachmentSend(afterRowId: Int64, originalFileName: String?) async throws -> OutboundDeliveryEvidence {
        guard let database else {
            return OutboundDeliveryEvidence(transport: "AppleScript", detail: "No Messages database configured for attachment verification.")
        }
        let sql = outgoingAttachmentEvidenceSQL(afterRowId: afterRowId, originalFileName: originalFileName)
        let deadline = Date().addingTimeInterval(Double(attachmentVerificationTimeoutMs) / 1_000)
        var fields: [String] = []
        repeat {
            fields = try await queryOutboundEvidenceFields(database: database, sql: sql)
            if fields.count == 5 { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        } while Date() < deadline
        guard fields.count == 5 else {
            throw OutboundDeliveryFailure(message: "Messages did not create an outgoing attachment row.")
        }
        let rowId = fields[0]
        let rowIdValue = Int64(rowId)
        let error = Int(fields[1]) ?? 0
        let transferState = Int(fields[2]) ?? 0
        let delivered = Int64(fields[3]) ?? 0
        let guid = fields[4]
        let evidence = OutboundDeliveryEvidence(
            transport: "AppleScript+MessagesDB",
            dbRowId: rowIdValue,
            dbError: error,
            transferState: transferState,
            dateDelivered: delivered,
            detail: "Messages created an outgoing attachment row.",
            dbGuid: guid.isEmpty ? nil : guid
        )
        if error != 0 || transferState == 6 {
            throw OutboundDeliveryFailure(
                message: "Messages created an outgoing attachment row \(rowId), but did not deliver it: error=\(error), transfer_state=\(transferState), date_delivered=\(delivered).",
                evidence: evidence
            )
        }
        var deliveredEvidence = evidence
        deliveredEvidence.detail = delivered > 0
            ? "Messages created and delivered an outgoing attachment row."
            : "Messages created an outgoing attachment row that is not yet delivered."
        return deliveredEvidence
    }

    private func sendChunk(recipient: String, service: String, text: String) async throws {
        let serviceType = service.lowercased().contains("sms") ? "SMS" : "iMessage"
        let lines = [
            "on run argv",
            "set recipientHandle to item 1 of argv",
            "set serviceName to item 2 of argv",
            "set messageBody to item 3 of argv",
            "tell application \"Messages\"",
            "if serviceName is \"SMS\" then",
            "set targetService to 1st service whose service type = SMS",
            "else",
            "set targetService to 1st service whose service type = iMessage",
            "end if",
            "set targetBuddy to buddy recipientHandle of targetService",
            "send messageBody to targetBuddy",
            "end tell",
            "end run"
        ]
        let args = lines.flatMap { ["-e", $0] } + ["--", recipient, serviceType, text]
        _ = try await runner.run(osascriptCommand, args, timeoutMs: ProcessTimeoutPolicy.textAppleScriptMilliseconds)
    }
}

internal func smsURLRecipient(_ recipient: String) -> String {
    let trimmed = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.contains("@") else { return trimmed }
    let digits = trimmed.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.map(String.init).joined()
    guard !digits.isEmpty else { return trimmed }
    return trimmed.hasPrefix("+") ? "+\(digits)" : digits
}

internal func appleMessagesAttachmentScriptLines() -> [String] {
    [
        "on run argv",
        "set recipientHandle to item 1 of argv",
        "set serviceName to item 2 of argv",
        "set attachmentPath to item 3 of argv",
        "set attachmentFile to POSIX file attachmentPath as alias",
        "tell application \"Messages\"",
        "if serviceName is \"SMS\" then",
        "set targetService to 1st service whose service type = SMS",
        "else",
        "set targetService to 1st service whose service type = iMessage",
        "end if",
        "set targetBuddy to buddy recipientHandle of targetService",
        "try",
        "send attachmentFile to targetBuddy",
        "on error buddyError number buddyErrorNumber",
        "set targetChat to missing value",
        "repeat with candidateChat in chats",
        "try",
        "if service type of account of candidateChat is service type of targetService then",
        "repeat with candidateParticipant in participants of candidateChat",
        "if handle of candidateParticipant is recipientHandle or id of candidateParticipant contains recipientHandle then",
        "set targetChat to candidateChat",
        "exit repeat",
        "end if",
        "end repeat",
        "end if",
        "end try",
        "if targetChat is not missing value then exit repeat",
        "end repeat",
        "if targetChat is missing value then error buddyError number buddyErrorNumber",
        "send attachmentFile to targetChat",
        "end try",
        "end tell",
        "end run"
    ]
}

internal func appleMessagesClipboardImageScriptLines() -> [String] {
    [
        "on run argv",
        "set recipientHandle to item 1 of argv",
        "set serviceName to item 2 of argv",
        "set attachmentPath to item 3 of argv",
        "set imageFile to POSIX file attachmentPath",
        "set fileExtension to do shell script \"/usr/bin/python3 -c 'import pathlib,sys; print(pathlib.Path(sys.argv[1]).suffix.lower()[1:])' \" & quoted form of attachmentPath",
        "if fileExtension is \"png\" then",
        "set the clipboard to (read imageFile as «class PNGf»)",
        "else if fileExtension is \"jpg\" or fileExtension is \"jpeg\" then",
        "set the clipboard to (read imageFile as JPEG picture)",
        "else if fileExtension is \"gif\" then",
        "set the clipboard to (read imageFile as GIF picture)",
        "else if fileExtension is \"tif\" or fileExtension is \"tiff\" then",
        "set the clipboard to (read imageFile as TIFF picture)",
        "else",
        "set the clipboard to (read imageFile as «class PNGf»)",
        "end if",
        "if serviceName is \"SMS\" then",
        "open location \"sms:\" & recipientHandle",
        "else",
        "open location \"sms:\" & recipientHandle",
        "end if",
        "tell application \"Messages\" to activate",
        "delay 1.2",
        "tell application \"System Events\"",
        "tell process \"Messages\"",
        "set frontmost to true",
        "delay 0.3",
        "keystroke \"v\" using command down",
        "delay 1.2",
        "key code 36",
        "delay 0.4",
        "end tell",
        "end tell",
        "end run"
    ]
}

package struct OutgoingReply: Equatable, Sendable {
    package var text: String
    package var attachments: [String]
}

package func prepareOutgoingReply(_ text: String, config: BridgeConfig) -> OutgoingReply {
    prepareOutgoingReply(
        text,
        homeAccessRoot: config.homeAccessRoot,
        attachmentMode: config.effectiveOutgoingAttachmentMode,
        attachmentRoots: config.effectiveOutgoingAttachmentRoots,
        attachmentExtensions: config.effectiveOutgoingAttachmentExtensions
    )
}

package func prepareOutgoingReply(_ text: String, homeAccessRoot: String) -> OutgoingReply {
    prepareOutgoingReply(
        text,
        homeAccessRoot: homeAccessRoot,
        attachmentMode: "restricted",
        attachmentRoots: [
            homeAccessRoot,
            NSTemporaryDirectory(),
            "/tmp",
            "/private/tmp"
        ],
        attachmentExtensions: defaultOutgoingAttachmentExtensions()
    )
}

package func prepareOutgoingReply(
    _ text: String,
    homeAccessRoot: String,
    attachmentMode: String,
    attachmentRoots: [String],
    attachmentExtensions: [String]
) -> OutgoingReply {
    let markerPrefix = "BRIDGE_ATTACH:"
    var lines: [String] = []
    var attachments: [String] = []

    for line in text.components(separatedBy: .newlines) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: markerPrefix, options: [.caseInsensitive, .anchored]) != nil {
            let rawPath = String(trimmed.dropFirst(markerPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let path = validOutgoingAttachmentPath(rawPath, mode: attachmentMode, roots: attachmentRoots, extensions: attachmentExtensions) {
                attachments.append(path)
            }
        } else {
            lines.append(line)
        }
    }

    var seen = Set<String>()
    let uniqueAttachments = attachments.filter { seen.insert($0).inserted }
    return OutgoingReply(text: lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), attachments: uniqueAttachments)
}

internal func attachmentPathsMentioned(in text: String, homeAccessRoot: String) -> [String] {
    attachmentPathsMentioned(
        in: text,
        homeAccessRoot: homeAccessRoot,
        attachmentMode: "restricted",
        attachmentRoots: [
            homeAccessRoot,
            NSTemporaryDirectory(),
            "/tmp",
            "/private/tmp"
        ],
        attachmentExtensions: defaultOutgoingAttachmentExtensions()
    )
}

internal func attachmentPathsMentioned(
    in text: String,
    homeAccessRoot: String,
    attachmentMode: String,
    attachmentRoots: [String],
    attachmentExtensions: [String]
) -> [String] {
    var results: [String] = []
    for candidate in directAttachmentPathCandidates(in: text) {
        if let path = validOutgoingAttachmentPath(candidate, mode: attachmentMode, roots: attachmentRoots, extensions: attachmentExtensions) {
            results.append(path)
        }
    }
    var searchStart = text.startIndex
    while let start = text.range(of: "/Users/", range: searchStart..<text.endIndex)?.lowerBound {
        guard let end = earliestAttachmentExtensionEnd(in: text, after: start) else { break }
        let raw = String(text[start..<end]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)"))
        if let path = validOutgoingAttachmentPath(raw, mode: attachmentMode, roots: attachmentRoots, extensions: attachmentExtensions) {
            results.append(path)
        }
        searchStart = end
    }
    return results
}

private func directAttachmentPathCandidates(in text: String) -> [String] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var candidates = [trimmed]
    for separator in [": ", " at ", " here: ", " path: "] {
        if let range = trimmed.range(of: separator, options: [.caseInsensitive, .backwards]) {
            candidates.append(String(trimmed[range.upperBound...]))
        }
    }
    return candidates.map { candidate in
        candidate.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"'`<>.,;:)"))
    }.filter { candidate in
        candidate.hasPrefix("/") || candidate.hasPrefix("~/")
    }
}

private func earliestAttachmentExtensionEnd(in text: String, after start: String.Index) -> String.Index? {
    let extensions = ["png", "jpg", "jpeg", "gif", "heic", "tif", "tiff", "bmp", "webp", "pdf"]
    return extensions
        .compactMap { ext -> String.Index? in
            text.range(of: ".\(ext)", options: [.caseInsensitive], range: start..<text.endIndex)?.upperBound
        }
        .min()
}

private func validOutgoingAttachmentPath(_ rawPath: String, mode: String, roots: [String], extensions: [String]) -> String? {
    guard let path = normalizedAttachmentPath(rawPath, semantics: .outgoingUserInput) else { return nil }
    let url = URL(fileURLWithPath: path)
    guard outgoingAttachmentPathIsAllowed(url.path, mode: mode, roots: roots),
          allowedOutgoingAttachmentExtension(url.pathExtension, extensions: extensions) else { return nil }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
    return url.path
}

private func outgoingAttachmentPathIsAllowed(_ path: String, mode: String, roots: [String]) -> Bool {
    if mode.localizedCaseInsensitiveCompare("fullAccess") == .orderedSame || mode.localizedCaseInsensitiveCompare("permissive") == .orderedSame {
        return path.hasPrefix("/")
    }
    return roots.compactMap { normalizedAttachmentPath($0, semantics: .outgoingUserInput) }.contains { root in
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

private func allowedOutgoingAttachmentExtension(_ ext: String, extensions: [String]) -> Bool {
    let allowed = Set(extensions.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() })
    return allowed.contains("*") || allowed.contains(ext.lowercased())
}

private func isClipboardSendableImage(_ path: String) -> Bool {
    ["png", "jpg", "jpeg", "gif", "tif", "tiff", "heic", "bmp", "webp"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
}
