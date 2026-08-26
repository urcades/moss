import CryptoKit
import Foundation

package typealias StreamPublisherRunner = @Sendable (_ invocation: StreamPublishInvocation) async -> StreamPublishProcessResult
package typealias StreamPublishNPMResolver = @Sendable () async -> StreamPublishNPMResolution

package enum StreamPublishNPMResolution: Equatable, Sendable {
    case success(String)
    case failure(String)
}

package struct StreamPublishInvocation: Equatable, Sendable {
    package var cwd: String
    package var executable: String
    package var arguments: [String]
    package var eventJsonPath: String
    package var resultJsonPath: String

    package init(cwd: String, executable: String, arguments: [String], eventJsonPath: String, resultJsonPath: String) {
        self.cwd = cwd
        self.executable = executable
        self.arguments = arguments
        self.eventJsonPath = eventJsonPath
        self.resultJsonPath = resultJsonPath
    }
}

package struct StreamPublishProcessResult: Equatable, Sendable {
    package var stdout: String
    package var stderr: String
    package var exitCode: Int32

    package init(stdout: String, stderr: String, exitCode: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
    }
}

package struct StreamPublishEventMedia: Codable, Equatable, Sendable {
    package var path: String
    package var mimeType: String
    package var alt: String

    package init(path: String, mimeType: String, alt: String = "") {
        self.path = path
        self.mimeType = mimeType
        self.alt = alt
    }
}

package struct StreamPublishResultSummary: Equatable, Sendable {
    package var success: Bool
    package var phase: String
    package var publicUrl: String?
    package var commitHash: String?
    package var crosspostSummary: String?
    package var errorSummary: String?
}

package enum StreamPublishMediaReadiness: Equatable, Sendable {
    case success([StreamPublishEventMedia])
    case failure(String)
}

internal let streamPublishWebsiteRepoPath = "/Users/moss/Developer/urcad.es"
internal let streamPublishDefaultPathValue = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
internal let streamPublishPendingMediaTimeoutSeconds: TimeInterval = 600

internal func isStreamPublishMessageText(_ text: String) -> Bool {
    text.hasPrefix("🎡")
}

internal func isStreamPublishWaitingForMediaText(_ text: String) -> Bool {
    text.hasPrefix("🎡🎡")
}

internal func streamPublishDisplayText(_ text: String) -> String {
    var body = text
    if body.hasPrefix("🎡🎡") {
        body.removeFirst(2)
    } else if body.hasPrefix("🎡") {
        body.removeFirst()
    }
    return body.trimmingCharacters(in: .whitespacesAndNewlines)
}

internal func streamPublishCombinedEventId(textGuid: String, mediaMessage: MessageItem) -> String {
    let attachmentComponent = mediaMessage.attachments
        .map { String($0.attachmentId) }
        .joined(separator: "-")
    return [textGuid, mediaMessage.guid, attachmentComponent]
        .filter { !$0.isEmpty }
        .joined(separator: "+")
}

internal func streamPublishInvocation(eventJsonPath: String, resultJsonPath: String, npmPath: String) -> StreamPublishInvocation {
    StreamPublishInvocation(
        cwd: streamPublishWebsiteRepoPath,
        executable: "/usr/bin/env",
        arguments: [
            "PATH=\(streamPublishPathValue(npmPath: npmPath))",
            npmPath, "run", "publish:stream:run", "--",
            "--event", eventJsonPath,
            "--result-json", resultJsonPath
        ],
        eventJsonPath: eventJsonPath,
        resultJsonPath: resultJsonPath
    )
}

internal func streamPublishPathValue(npmPath: String) -> String {
    let npmBinDir = URL(fileURLWithPath: npmPath).deletingLastPathComponent().path
    let defaults = streamPublishDefaultPathValue.split(separator: ":").map(String.init)
    let parts = [npmBinDir] + defaults.filter { $0 != npmBinDir }
    return parts.joined(separator: ":")
}

internal func resolveStreamPublisherNPMPath() async -> StreamPublishNPMResolution {
    let shellResult = await runStreamPublisherResolverCommand(
        executable: "/bin/zsh",
        arguments: ["-lc", "command -v npm"]
    )
    if shellResult.exitCode == 0,
       let npmPath = shellResult.stdout
        .split(whereSeparator: \.isNewline)
        .map(String.init)
        .first(where: { !$0.isEmpty }),
       FileManager.default.isExecutableFile(atPath: npmPath) {
        return .success(npmPath)
    }

    for candidate in nvmNPMCandidates(homeDir: NSHomeDirectory()) where FileManager.default.isExecutableFile(atPath: candidate) {
        return .success(candidate)
    }

    let resolverOutput = [shellResult.stderr, shellResult.stdout]
        .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        .joined(separator: "\n")
    let detail = resolverOutput.isEmpty ? "no output" : sanitizedTail(resolverOutput, maxLength: 1_000)
    return .failure("npm not found from /bin/zsh -lc 'command -v npm'; checked NVM installs under \(NSHomeDirectory())/.nvm/versions/node; resolver output: \(detail)")
}

internal func streamPublishEventPaths(paths: RuntimePaths, guid: String) -> (eventJson: URL, resultJson: URL) {
    let directory = paths.tmpDir.appendingPathComponent("stream-events", isDirectory: true)
    let name = sanitizedStreamPublishFilenameComponent(guid)
    return (
        directory.appendingPathComponent("\(name).json"),
        directory.appendingPathComponent("\(name).result.json")
    )
}

internal func streamPublishRawTextHash(_ text: String) -> String {
    let digest = SHA256.hash(data: Data(text.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

internal func writeStreamPublishEvent(
    message: MessageItem,
    media: [StreamPublishEventMedia],
    eventJson: URL,
    eventId: String? = nil,
    metrics: any RuntimeMetricsRecording = NoopRuntimeMetricsRecorder.shared
) throws {
    struct Event: Codable {
        var id: String
        var source: String
        var sender: String
        var receivedAt: String
        var text: String
        var media: [StreamPublishEventMedia]
    }
    try FileManager.default.createDirectory(at: eventJson.deletingLastPathComponent(), withIntermediateDirectories: true)
    let previousBytes = bridgeOwnedTemporaryFileSize(at: eventJson)
    let event = Event(
        id: eventId ?? message.guid,
        source: "imessage",
        sender: message.handleId,
        receivedAt: message.receivedAt ?? DateCodec.iso(),
        text: message.text,
        media: media
    )
    let data = try JSONEncoder.pretty.encode(event)
    try data.write(to: eventJson, options: .atomic)
    recordBridgeOwnedTemporaryFileWrite(at: eventJson, previousBytes: previousBytes, metrics: metrics)
}

internal func waitForStableStreamPublishMedia(
    attachments: [AttachmentRef],
    timeoutSeconds: TimeInterval = 600,
    stableDelayNanoseconds: UInt64 = 1_000_000_000
) async -> StreamPublishMediaReadiness {
    var media: [StreamPublishEventMedia] = []
    for attachment in attachments {
        guard isSupportedStreamPublishMedia(attachment) else {
            return .failure("Unsupported attachment \(attachment.transferName ?? String(attachment.attachmentId)) with type \(attachment.mimeType ?? attachment.uti ?? attachment.kind). Only image and video media are supported.")
        }
        guard let absolutePath = attachment.absolutePath, !absolutePath.isEmpty else {
            return .failure("Attachment \(attachment.transferName ?? String(attachment.attachmentId)) has no local file path.")
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var stable = false
        while Date() < deadline {
            guard let firstSize = fileSize(at: absolutePath) else {
                try? await Task.sleep(nanoseconds: stableDelayNanoseconds)
                continue
            }
            try? await Task.sleep(nanoseconds: stableDelayNanoseconds)
            guard let secondSize = fileSize(at: absolutePath) else {
                continue
            }
            if firstSize == secondSize {
                stable = true
                break
            }
        }
        guard stable else {
            return .failure("Timed out waiting for attachment \(attachment.transferName ?? absolutePath) to exist and remain stable.")
        }
        media.append(StreamPublishEventMedia(path: absolutePath, mimeType: streamPublishMimeType(attachment)))
    }
    return .success(media)
}

internal func runStreamPublisherProcess(_ invocation: StreamPublishInvocation) async -> StreamPublishProcessResult {
    await Task.detached {
        runStreamPublisherProcessBlocking(
            executable: invocation.executable,
            arguments: invocation.arguments,
            cwd: invocation.cwd
        )
    }.value
}

private func runStreamPublisherResolverCommand(executable: String, arguments: [String]) async -> StreamPublishProcessResult {
    await Task.detached {
        runStreamPublisherProcessBlocking(
            executable: executable,
            arguments: arguments,
            cwd: nil
        )
    }.value
}

private func runStreamPublisherProcessBlocking(executable: String, arguments: [String], cwd: String?) -> StreamPublishProcessResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let cwd {
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    }
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    let output = StreamPublisherOutputBuffer()
    stdout.fileHandleForReading.readabilityHandler = { handle in
        output.appendStdout(handle.availableData)
    }
    stderr.fileHandleForReading.readabilityHandler = { handle in
        output.appendStderr(handle.availableData)
    }
    do {
        try process.run()
    } catch {
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        return StreamPublishProcessResult(stdout: "", stderr: "Failed to start \(executable): \(error.localizedDescription)", exitCode: 127)
    }
    process.waitUntilExit()
    stdout.fileHandleForReading.readabilityHandler = nil
    stderr.fileHandleForReading.readabilityHandler = nil
    output.appendStdout(stdout.fileHandleForReading.readDataToEndOfFile())
    output.appendStderr(stderr.fileHandleForReading.readDataToEndOfFile())
    return StreamPublishProcessResult(stdout: output.stdout(), stderr: output.stderr(), exitCode: process.terminationStatus)
}

private final class StreamPublisherOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutData = Data()
    private var stderrData = Data()

    func appendStdout(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        stdoutData.append(data)
        lock.unlock()
    }

    func appendStderr(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        stderrData.append(data)
        lock.unlock()
    }

    func stdout() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: stdoutData, encoding: .utf8) ?? ""
    }

    func stderr() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: stderrData, encoding: .utf8) ?? ""
    }
}

internal func parseStreamPublishResult(resultJsonPath: String, processResult: StreamPublishProcessResult) -> StreamPublishResultSummary {
    let stdout = sanitizedTail(processResult.stdout)
    let stderr = sanitizedTail(processResult.stderr)
    guard FileManager.default.fileExists(atPath: resultJsonPath),
          let data = try? Data(contentsOf: URL(fileURLWithPath: resultJsonPath)),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        let phase = processResult.exitCode == 0 ? "result_json" : "wrapper"
        let error = [stderr, stdout].filter { !$0.isEmpty }.joined(separator: "\n")
        return StreamPublishResultSummary(success: false, phase: phase, publicUrl: nil, commitHash: nil, crosspostSummary: nil, errorSummary: error.isEmpty ? "Publisher did not write result JSON." : error)
    }
    let publicUrl = firstString(object, keys: ["publicUrl", "url", "finalUrl"])
    let commitHash = firstString(object, keys: ["commitHash", "commit", "hash", "shortHash"])
    let crosspostSummary = streamPublishCrosspostSummary(object["crossposts"])
    let phase = firstString(object, keys: ["phase", "failedPhase"]) ?? (processResult.exitCode == 0 ? "verify" : "wrapper")
    let explicitSuccess = object["success"] as? Bool
    let status = (object["status"] as? String)?.lowercased()
    let inferredSuccess = ["success", "succeeded", "ok"].contains(status ?? "") || (processResult.exitCode == 0 && publicUrl != nil)
    let success = explicitSuccess ?? inferredSuccess
    if success, let publicUrl {
        return StreamPublishResultSummary(success: true, phase: phase, publicUrl: publicUrl, commitHash: commitHash, crosspostSummary: crosspostSummary, errorSummary: nil)
    }
    let resultError = firstString(object, keys: ["error", "message", "failureReason", "summary"])
    let actionableErrors = [resultError, stderr].compactMap { $0 }.filter { !$0.isEmpty }
    let error = actionableErrors.isEmpty ? stdout : actionableErrors.joined(separator: "\n")
    return StreamPublishResultSummary(success: false, phase: phase, publicUrl: publicUrl, commitHash: commitHash, crosspostSummary: crosspostSummary, errorSummary: sanitizedTail(error.isEmpty ? "Publisher failed without an error message." : error))
}

private func streamPublishCrosspostSummary(_ value: Any?) -> String? {
    guard let crossposts = value as? [String: Any] else { return nil }
    let targets = [
        (key: "bluesky", label: "Bluesky"),
        (key: "arena", label: "Are.na"),
        (key: "gotosocial", label: "GoToSocial")
    ]
    let parts = targets.compactMap { target -> String? in
        guard let result = crossposts[target.key] as? [String: Any] else { return nil }
        return "\(target.label) \(streamPublishCrosspostStatus(result))"
    }
    guard !parts.isEmpty else { return nil }
    return "Cross-posts: \(parts.joined(separator: ", "))"
}

private func streamPublishCrosspostStatus(_ result: [String: Any]) -> String {
    if boolValue(result["skipped"]) == true {
        return "skipped"
    }
    if boolValue(result["ok"]) == true {
        return "ok"
    }
    if let error = firstString(result, keys: ["error", "message"]),
       let code = firstHTTPStatusCode(in: error) {
        return "failed (\(code))"
    }
    return "failed"
}

private func boolValue(_ value: Any?) -> Bool? {
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber { return number.boolValue }
    return nil
}

private func firstHTTPStatusCode(in value: String) -> String? {
    guard let regex = try? NSRegularExpression(pattern: #"\b[45][0-9]{2}\b"#) else { return nil }
    let range = NSRange(value.startIndex..<value.endIndex, in: value)
    guard let match = regex.firstMatch(in: value, range: range),
          let matchRange = Range(match.range, in: value) else {
        return nil
    }
    return String(value[matchRange])
}

internal func sanitizedTail(_ value: String, maxLength: Int = 4_000) -> String {
    var redacted = value
    let patterns = [
        #"(?i)(authorization:\s*bearer\s+)[^\s]+"#,
        #"(?i)\b((?:cf_)?(?:api_)?(?:token|secret|password|key))=([^\s]+)"#
    ]
    for pattern in patterns {
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(redacted.startIndex..<redacted.endIndex, in: redacted)
            if pattern.contains("authorization") {
                redacted = regex.stringByReplacingMatches(in: redacted, range: range, withTemplate: "$1[redacted]")
            } else {
                redacted = regex.stringByReplacingMatches(in: redacted, range: range, withTemplate: "$1=[redacted]")
            }
        }
    }
    if redacted.count <= maxLength { return redacted }
    return String(redacted.suffix(maxLength))
}

private func sanitizedStreamPublishFilenameComponent(_ guid: String) -> String {
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
    let safeScalars = guid.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
    let safe = String(safeScalars).trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
    let prefix = safe.isEmpty ? "message" : String(safe.prefix(80))
    return "\(prefix)-\(streamPublishRawTextHash(guid).prefix(12))"
}

private func nvmNPMCandidates(homeDir: String) -> [String] {
    let versionsDir = URL(fileURLWithPath: homeDir)
        .appendingPathComponent(".nvm/versions/node", isDirectory: true)
    guard let versions = try? FileManager.default.contentsOfDirectory(at: versionsDir, includingPropertiesForKeys: nil) else {
        return []
    }
    return versions
        .filter { $0.hasDirectoryPath }
        .sorted { $0.lastPathComponent > $1.lastPathComponent }
        .map { $0.appendingPathComponent("bin/npm").path }
}

private func isSupportedStreamPublishMedia(_ attachment: AttachmentRef) -> Bool {
    let mime = (attachment.mimeType ?? "").lowercased()
    return attachment.kind == "image" || attachment.kind == "video" || mime.hasPrefix("image/") || mime.hasPrefix("video/")
}

private func streamPublishMimeType(_ attachment: AttachmentRef) -> String {
    if let mimeType = attachment.mimeType, !mimeType.isEmpty {
        return mimeType
    }
    let ext = attachment.absolutePath.map { URL(fileURLWithPath: $0).pathExtension.lowercased() } ?? ""
    switch ext {
    case "jpg", "jpeg": return "image/jpeg"
    case "png": return "image/png"
    case "gif": return "image/gif"
    case "webp": return "image/webp"
    case "heic": return "image/heic"
    case "mov": return "video/quicktime"
    case "mp4": return "video/mp4"
    case "m4v": return "video/x-m4v"
    default: return attachment.kind == "video" ? "video/quicktime" : "image/jpeg"
    }
}

private func fileSize(at path: String) -> UInt64? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let size = attrs[.size] as? NSNumber else {
        return nil
    }
    return size.uint64Value
}

private func firstString(_ object: [String: Any], keys: [String]) -> String? {
    for key in keys {
        if let value = object[key] as? String, !value.isEmpty {
            return value
        }
    }
    return nil
}
