import Foundation

package func codexThreadDeepLink(_ threadId: String) -> String {
    "codex://threads/\(threadId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? threadId)"
}

internal func openCodexThread(_ threadId: String, runner: ProcessRunner = ProcessRunner()) async throws {
    _ = try await runner.run("/usr/bin/open", ["-g", codexThreadDeepLink(threadId)])
}

internal func cachedCodexCapabilities(
    command: String,
    runner: ProcessRunner = ProcessRunner(),
    paths: RuntimePaths = .current(),
    metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current,
    ttlMs: Int = 300_000,
    now: Date = Date()
) async -> CodexCapabilitySnapshot {
    if let cached = loadCachedCodexCapabilities(paths: paths, now: now, ttlMs: ttlMs) {
        return cached
    }
    let capabilities = await probeCodexCapabilities(
        command: command,
        runner: runner,
        paths: paths,
        metrics: metrics
    )
    let cachedAt = DateCodec.iso(now)
    saveCachedCodexCapabilities(CodexCapabilityCacheEntry(cachedAt: cachedAt, capabilities: capabilities), paths: paths)
    return CodexCapabilitySnapshot(capabilities: capabilities, cachedAt: cachedAt, refreshed: true, cacheAgeSeconds: 0)
}

package func cachedCodexCapabilitiesBestEffort(
    command: String,
    runner: ProcessRunner = ProcessRunner(),
    paths: RuntimePaths = .current(),
    metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current,
    ttlMs: Int = Int.max,
    refreshTimeoutMs: Int = 10_000,
    now: Date = Date()
) async -> CodexCapabilitySnapshot? {
    if let cached = loadCachedCodexCapabilities(paths: paths, now: now, ttlMs: ttlMs) {
        return cached
    }
    return await codexAsyncTimeout(nanoseconds: UInt64(max(1, refreshTimeoutMs)) * 1_000_000) {
        await cachedCodexCapabilities(
            command: command,
            runner: runner,
            paths: paths,
            metrics: metrics,
            ttlMs: 0,
            now: now
        )
    }
}

internal func probeCodexCapabilities(
    command: String,
    runner: ProcessRunner = ProcessRunner(),
    paths: RuntimePaths = .current(),
    metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current
) async -> CodexCapabilities {
    var version: String?
    var warnings: [String] = []

    do {
        let result = try await runner.run(command, ["--version"], timeoutMs: 10_000)
        version = parseCodexVersion(result.stdout)
        if version == nil || compareCodexVersion(version ?? "0.0.0", minimum: "0.130.0") < 0 {
            warnings.append("Codex 0.130.0 or newer is recommended for enhanced bridge UX.")
        }
    } catch {
        warnings.append("Unable to read Codex version: \(error)")
    }

    let appServerAvailable = (try? await runner.run(command, ["app-server", "--help"], timeoutMs: 10_000)) != nil
    let remoteControlAvailable = (try? await runner.run(command, ["remote-control", "--help"], timeoutMs: 10_000)) != nil
    let threadReadAvailable = await codexThreadReadAvailable(
        command: command,
        runner: runner,
        paths: paths,
        metrics: metrics
    )
    var inventory: CodexToolInventory?

    if !appServerAvailable {
        warnings.append("Codex app-server command is unavailable.")
    } else {
        do {
            let loaded = try await CodexAppServerClient(command: command, timeoutMs: 20_000)
                .capabilityInventory(cwd: paths.defaultCodexCwd.path)
            inventory = loaded
            warnings += loaded.warnings.map { "Codex capability inventory warning: \($0)" }
        } catch {
            warnings.append("Unable to read Codex app-server capability inventory: \(error)")
        }
    }
    if !remoteControlAvailable {
        warnings.append("Codex remote-control command is unavailable.")
    }
    if !threadReadAvailable {
        warnings.append("Codex app-server thread/read support is unavailable.")
    }

    return CodexCapabilities(
        version: version,
        appServerAvailable: appServerAvailable,
        remoteControlAvailable: remoteControlAvailable,
        threadReadAvailable: threadReadAvailable,
        inventory: inventory,
        warnings: warnings
    )
}

package func formatCodexCapabilityLines(_ capabilities: CodexCapabilities) -> [String] {
    var lines = [
        "Codex version: \(capabilities.version ?? "unknown")",
        "Codex app-server: \(capabilities.appServerAvailable ? "yes" : "no")",
        "Codex remote-control: \(capabilities.remoteControlAvailable ? "yes" : "no")",
        "Codex thread/read: \(capabilities.threadReadAvailable ? "yes" : "no")",
        "Enhanced bridge UX: \(capabilities.enhancedBridgeUXAvailable ? "yes" : "degraded")"
    ]
    if let inventory = capabilities.inventory {
        lines += formatCodexToolInventoryLines(inventory)
    } else {
        lines.append("Codex tool inventory: unavailable")
    }
    lines += capabilities.warnings.map { "WARNING  \($0)" }
    return lines
}

internal func formatCodexToolInventoryLines(_ inventory: CodexToolInventory) -> [String] {
    var lines = [
        "Codex skills: \(inventory.enabledSkillCount) enabled / \(inventory.skills.count) total\(sampleSuffix(inventory.skills.map(\.name)))",
        "Codex plugins: \(inventory.plugins.count)\(sampleSuffix(inventory.plugins.map { $0.displayName ?? $0.name }))",
        "Codex apps/connectors: \(inventory.accessibleAppCount) accessible / \(inventory.apps.count) total\(sampleSuffix(inventory.apps.filter(\.isAccessible).map(\.name)))",
        "Codex MCP servers: \(inventory.mcpServers.count), tools: \(inventory.mcpToolCount)\(sampleSuffix(inventory.mcpServers.map(\.name)))",
        "Codex invocation status: \(capabilityInvocationStatusLines(for: inventory).joined(separator: "; "))"
    ]
    lines += inventory.warnings.map { "WARNING  \($0)" }
    return lines
}

private func sampleSuffix(_ values: [String], limit: Int = 5) -> String {
    let names = values
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    guard !names.isEmpty else { return "" }
    let shown = names.prefix(limit).joined(separator: ", ")
    return names.count > limit ? " (\(shown), ...)" : " (\(shown))"
}

package func formatCodexCapabilityCacheLine(_ snapshot: CodexCapabilitySnapshot) -> String {
    "Codex capability cache: \(formatCodexCapabilityCacheDetail(snapshot))"
}

internal func formatCodexCapabilityCacheDetail(_ snapshot: CodexCapabilitySnapshot) -> String {
    if snapshot.refreshed {
        return "refreshed at \(snapshot.cachedAt)"
    }
    let age = snapshot.cacheAgeSeconds ?? 0
    var detail = "cached at \(snapshot.cachedAt), age \(age)s"
    if age >= staleCodexCapabilityCacheAgeSeconds {
        detail += "; stale >24h"
    }
    return detail
}

internal func readCodexThreadHistory(command: String, threadId: String, timeoutMs: Int = 15_000) async throws -> String {
    let history = try await CodexAppServerClient(command: command, timeoutMs: timeoutMs).threadRead(threadId: threadId, includeTurns: true)
    return formatCodexThreadHistory(history)
}

internal func codexSkillInventoryItems(from result: [String: Any]) -> [CodexSkillInventoryItem] {
    let entries = result["data"] as? [[String: Any]] ?? []
    let skills = entries.flatMap { entry -> [[String: Any]] in
        if let skills = entry["skills"] as? [[String: Any]] {
            return skills
        }
        return [entry]
    }
    return skills.compactMap { item in
        guard let name = item["name"] as? String, !name.isEmpty else { return nil }
        return CodexSkillInventoryItem(
            name: name,
            description: item["description"] as? String ?? item["shortDescription"] as? String,
            path: item["path"] as? String,
            enabled: item["enabled"] as? Bool ?? true
        )
    }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

internal func codexPluginInventoryItems(from result: [String: Any]) -> [CodexPluginInventoryItem] {
    let marketplaces = result["marketplaces"] as? [[String: Any]] ?? []
    var plugins: [CodexPluginInventoryItem] = []
    for marketplace in marketplaces {
        if let entries = marketplace["plugins"] as? [[String: Any]] ?? marketplace["items"] as? [[String: Any]] {
            plugins += entries.compactMap(codexPluginInventoryItem)
        } else if let item = codexPluginInventoryItem(from: marketplace) {
            plugins.append(item)
        }
    }
    return plugins.sorted { ($0.displayName ?? $0.name).localizedCaseInsensitiveCompare($1.displayName ?? $1.name) == .orderedAscending }
}

private func codexPluginInventoryItem(from item: [String: Any]) -> CodexPluginInventoryItem? {
    let summary = item["summary"] as? [String: Any]
    let name = item["marketplaceName"] as? String ??
        item["name"] as? String ??
        item["id"] as? String ??
        summary?["name"] as? String
    guard let name, !name.isEmpty else { return nil }
    let displayName = item["displayName"] as? String ??
        summary?["displayName"] as? String ??
        summary?["name"] as? String
    return CodexPluginInventoryItem(
        name: name,
        displayName: displayName,
        skillCount: (item["skills"] as? [Any])?.count ?? 0,
        appCount: (item["apps"] as? [Any])?.count ?? 0,
        mcpServerCount: (item["mcpServers"] as? [Any])?.count ?? 0
    )
}

internal func codexAppInventoryItems(from result: [String: Any]) -> [CodexAppInventoryItem] {
    let apps = result["data"] as? [[String: Any]] ?? result["apps"] as? [[String: Any]] ?? []
    return apps.compactMap { item in
        guard let id = item["id"] as? String,
              let name = item["name"] as? String,
              !id.isEmpty,
              !name.isEmpty else {
            return nil
        }
        return CodexAppInventoryItem(
            id: id,
            name: name,
            description: item["description"] as? String,
            isAccessible: item["isAccessible"] as? Bool ?? false,
            isEnabled: item["isEnabled"] as? Bool ?? false,
            pluginDisplayNames: item["pluginDisplayNames"] as? [String] ?? [],
            labels: stringDictionary(item["labels"])
        )
    }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

internal func codexMcpServerInventoryItems(from result: [String: Any]) -> [CodexMcpServerInventoryItem] {
    let servers = result["data"] as? [[String: Any]] ?? result["servers"] as? [[String: Any]] ?? []
    return servers.compactMap { item in
        guard let name = item["name"] as? String, !name.isEmpty else { return nil }
        return CodexMcpServerInventoryItem(
            name: name,
            toolCount: (item["tools"] as? [String: Any])?.count ?? (item["tools"] as? [Any])?.count ?? 0,
            resourceCount: (item["resources"] as? [Any])?.count ?? 0,
            resourceTemplateCount: (item["resourceTemplates"] as? [Any])?.count ?? 0,
            authStatus: searchableText(item["authStatus"] ?? "")
        )
    }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

private func stringDictionary(_ value: Any?) -> [String: String] {
    guard let object = value as? [String: Any] else { return [:] }
    var result: [String: String] = [:]
    for (key, value) in object {
        if let string = value as? String {
            result[key] = string
        } else if let bool = value as? Bool {
            result[key] = bool ? "true" : "false"
        } else if let number = value as? NSNumber {
            result[key] = number.stringValue
        }
    }
    return result
}

internal func codexThreadHistory(from result: [String: Any], fallbackThreadId: String) -> CodexThreadHistory {
    let thread = result["thread"] as? [String: Any] ?? result
    let threadId = thread["id"] as? String ?? thread["threadId"] as? String ?? fallbackThreadId
    let allTurns = thread["turns"] as? [[String: Any]] ?? result["turns"] as? [[String: Any]] ?? []
    let turns = allTurns.suffix(3).map(codexThreadTurnSummary)
    return CodexThreadHistory(threadId: threadId, turns: turns)
}

internal func formatCodexThreadHistory(_ history: CodexThreadHistory) -> String {
    guard !history.turns.isEmpty else {
        return "Codex thread \(history.threadId) has no loaded turns yet.\nCodex thread link: \(codexThreadDeepLink(history.threadId))"
    }
    var lines = [
        "Codex thread \(history.threadId)",
        "Codex thread link: \(codexThreadDeepLink(history.threadId))",
        "Last \(history.turns.count) turn\(history.turns.count == 1 ? "" : "s"):"
    ]
    for (index, turn) in history.turns.enumerated() {
        lines.append("\(index + 1). \(turn.status) at \(turn.updatedAt)")
        lines.append("User: \(turn.userPreview)")
        lines.append("Codex: \(turn.answerPreview)")
    }
    return lines.joined(separator: "\n")
}

internal func codexProgressSummary(from event: [String: Any]) -> String? {
    guard let type = event["method"] as? String else { return nil }
    let params = event["params"] as? [String: Any] ?? event["payload"] as? [String: Any] ?? event
    switch type {
    case "turn/started", "turn.started":
        return "Codex turn started."
    case "turn/completed", "turn.completed":
        return "Codex turn completed."
    case "turn/failed", "turn.failed":
        return "Codex turn failed."
    case "item/started", "item.started":
        return codexItemSummary(prefix: "Started", params: params)
    case "item/completed", "item.completed":
        return codexItemSummary(prefix: "Completed", params: params)
    default:
        if type.contains("tool") && type.contains("start") {
            return codexItemSummary(prefix: "Started", params: params)
        }
        if type.contains("tool") && (type.contains("complete") || type.contains("finish")) {
            return codexItemSummary(prefix: "Completed", params: params)
        }
        return nil
    }
}

private func codexItemSummary(prefix: String, params: [String: Any]) -> String? {
    let item = params["item"] as? [String: Any] ?? params
    if (item["status"] as? String)?.lowercased() == "failed" {
        return nil
    }
    if item["type"] as? String == "agentMessage" {
        let phase = (item["phase"] as? String ?? "").lowercased()
        if phase == "final" || phase == "final_answer" {
            return nil
        }
        if let text = textValue(in: item, keys: ["text", "message", "content"]) {
            let clean = cleanPlainText(text)
            if !clean.isEmpty {
                return bridgeProgressText(from: clean) ?? truncateForMessages(clean, limit: 240)
            }
        }
    }
    let name = item["tool"] as? String ??
        item["name"] as? String ??
        item["command"] as? String ??
        item["type"] as? String ??
        "Codex item"
    let status = item["status"] as? String
    return [prefix, name, status.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
}

private func bridgeProgressText(from text: String) -> String? {
    markerEvents(in: text).compactMap { event in
        if case .progress(let value) = event {
            return value
        }
        return nil
    }.first
}

private func codexThreadTurnSummary(_ turn: [String: Any]) -> CodexThreadTurnSummary {
    let items = turn["items"] as? [[String: Any]] ?? []
    let userText = firstText(in: items, matchingTypes: ["userMessage", "user_message", "user"]) ?? firstText(in: [turn], keys: ["prompt", "userPrompt", "user"])
    let answerText = finalAnswerText(in: items) ?? firstText(in: [turn], keys: ["finalAnswer", "answer", "response"])
    return CodexThreadTurnSummary(
        status: turn["status"] as? String ?? "unknown",
        updatedAt: turnUpdatedAt(turn),
        userPreview: truncateForMessages(cleanPlainText(userText ?? "(no user text loaded)"), limit: 220),
        answerPreview: truncateForMessages(cleanPlainText(answerText ?? "(no final response loaded)"), limit: 220)
    )
}

private func finalAnswerText(in items: [[String: Any]]) -> String? {
    let agentMessages = items.filter { item in
        ["agentMessage", "agent_message", "assistant", "assistantMessage"].contains(item["type"] as? String ?? "")
    }
    let final = agentMessages.last(where: { item in
        let phase = item["phase"] as? String ?? item["role"] as? String ?? ""
        return phase == "final_answer" || phase == "final"
    }) ?? agentMessages.last
    return final.flatMap { textValue(in: $0, keys: ["text", "message", "content"]) }
}

private func firstText(in items: [[String: Any]], matchingTypes types: Set<String>) -> String? {
    items.first { types.contains($0["type"] as? String ?? "") }.flatMap {
        textValue(in: $0, keys: ["content", "text", "message"])
    }
}

private func firstText(in items: [[String: Any]], keys: [String]) -> String? {
    for item in items {
        if let text = textValue(in: item, keys: keys) {
            return text
        }
    }
    return nil
}

internal func textValue(in item: [String: Any], keys: [String]) -> String? {
    for key in keys {
        if let value = item[key] {
            let text = searchableText(value).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
    }
    return nil
}

private func turnUpdatedAt(_ turn: [String: Any]) -> String {
    for key in ["updatedAt", "completedAt", "createdAt", "startedAt"] {
        if let string = turn[key] as? String, !string.isEmpty {
            return string
        }
        if let seconds = turn[key] as? Double {
            return DateCodec.iso(Date(timeIntervalSince1970: seconds))
        }
        if let seconds = turn[key] as? Int {
            return DateCodec.iso(Date(timeIntervalSince1970: TimeInterval(seconds)))
        }
    }
    return "unknown time"
}

internal func jsonRpcId(_ value: Any?) -> Int? {
    if let int = value as? Int { return int }
    if let double = value as? Double { return Int(double) }
    if let string = value as? String { return Int(string) }
    return nil
}

private func capabilityCachePath(paths: RuntimePaths) -> URL {
    paths.stateDir.appendingPathComponent("codex-capabilities.json")
}

private func loadCachedCodexCapabilities(paths: RuntimePaths, now: Date, ttlMs: Int) -> CodexCapabilitySnapshot? {
    let path = capabilityCachePath(paths: paths)
    guard let data = try? Data(contentsOf: path),
          let entry = try? JSONDecoder().decode(CodexCapabilityCacheEntry.self, from: data),
          let cachedAt = DateCodec.parse(entry.cachedAt) else {
        return nil
    }
    let age = now.timeIntervalSince(cachedAt)
    guard age >= 0, age * 1000 <= Double(ttlMs) else {
        return nil
    }
    return CodexCapabilitySnapshot(capabilities: entry.capabilities, cachedAt: entry.cachedAt, refreshed: false, cacheAgeSeconds: Int(age))
}

private func saveCachedCodexCapabilities(_ entry: CodexCapabilityCacheEntry, paths: RuntimePaths) {
    do {
        try FileManager.default.createDirectory(at: paths.stateDir, withIntermediateDirectories: true)
        let data = try JSONEncoder.pretty.encode(entry)
        try data.write(to: capabilityCachePath(paths: paths), options: .atomic)
    } catch {
        // Capability probing is advisory. The bridge should keep working even when the cache cannot be written.
    }
}

private func codexAsyncTimeout<T: Sendable>(nanoseconds: UInt64, operation: @escaping @Sendable () async -> T) async -> T? {
    await withCheckedContinuation { continuation in
        let resumeOnce = CodexTimeoutResumeOnce()
        let task = Task {
            let value = await operation()
            resumeOnce.run {
                continuation.resume(returning: value)
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: nanoseconds)
            resumeOnce.run {
                task.cancel()
                continuation.resume(returning: nil)
            }
        }
    }
}

private final class CodexTimeoutResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false

    func run(_ body: () -> Void) {
        lock.lock()
        guard !didResume else {
            lock.unlock()
            return
        }
        didResume = true
        lock.unlock()
        body()
    }
}

private func codexThreadReadAvailable(
    command: String,
    runner: ProcessRunner,
    paths: RuntimePaths,
    metrics: any RuntimeMetricsRecording
) async -> Bool {
    let tmp = paths.tmpDir.appendingPathComponent("codex-app-server-schema-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    var ownedTemporaryFiles: [(url: URL, bytes: UInt64)] = []
    defer {
        if ownedTemporaryFiles.isEmpty {
            ownedTemporaryFiles = bridgeOwnedTemporaryFiles(in: tmp)
            recordBridgeOwnedTemporaryFilesCreated(ownedTemporaryFiles, metrics: metrics)
        }
        try? FileManager.default.removeItem(at: tmp)
        recordBridgeOwnedTemporaryFilesRemovedIfConfirmed(ownedTemporaryFiles, metrics: metrics)
    }
    guard (try? await runner.run(command, ["app-server", "generate-ts", "--out", tmp.path], timeoutMs: 20_000)) != nil else {
        return false
    }
    ownedTemporaryFiles = bridgeOwnedTemporaryFiles(in: tmp)
    recordBridgeOwnedTemporaryFilesCreated(ownedTemporaryFiles, metrics: metrics)
    let clientRequest = tmp.appendingPathComponent("ClientRequest.ts")
    guard let text = try? String(contentsOf: clientRequest, encoding: .utf8) else {
        return false
    }
    return text.contains("\"thread/read\"")
}

private func parseCodexVersion(_ text: String) -> String? {
    text.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression).map { String(text[$0]) }
}

private func compareCodexVersion(_ version: String, minimum: String) -> Int {
    let left = version.split(separator: ".").map { Int($0) ?? 0 }
    let right = minimum.split(separator: ".").map { Int($0) ?? 0 }
    for index in 0..<max(left.count, right.count) {
        let l = index < left.count ? left[index] : 0
        let r = index < right.count ? right[index] : 0
        if l != r { return l > r ? 1 : -1 }
    }
    return 0
}

func truncateForMessages(_ value: String, limit: Int) -> String {
    let text = value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.count > limit else { return text.isEmpty ? "(empty)" : text }
    return String(text.prefix(max(0, limit - 3))) + "..."
}
