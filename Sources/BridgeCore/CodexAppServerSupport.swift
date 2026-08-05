import Foundation

package struct CodexCapabilities: Codable, Equatable, Sendable {
    package var version: String?
    package var appServerAvailable: Bool
    package var remoteControlAvailable: Bool
    package var threadReadAvailable: Bool
    package var inventory: CodexToolInventory?
    package var warnings: [String]

    package init(version: String?, appServerAvailable: Bool, remoteControlAvailable: Bool, threadReadAvailable: Bool, inventory: CodexToolInventory? = nil, warnings: [String]) {
        self.version = version
        self.appServerAvailable = appServerAvailable
        self.remoteControlAvailable = remoteControlAvailable
        self.threadReadAvailable = threadReadAvailable
        self.inventory = inventory
        self.warnings = warnings
    }

    package var enhancedBridgeUXAvailable: Bool {
        version != nil &&
        appServerAvailable &&
        remoteControlAvailable &&
        threadReadAvailable &&
        !warnings.contains { $0.contains("0.130.0") }
    }
}

package struct CodexToolInventory: Codable, Equatable, Sendable {
    package var skills: [CodexSkillInventoryItem]
    package var plugins: [CodexPluginInventoryItem]
    package var apps: [CodexAppInventoryItem]
    package var mcpServers: [CodexMcpServerInventoryItem]
    package var warnings: [String]

    package init(
        skills: [CodexSkillInventoryItem] = [],
        plugins: [CodexPluginInventoryItem] = [],
        apps: [CodexAppInventoryItem] = [],
        mcpServers: [CodexMcpServerInventoryItem] = [],
        warnings: [String] = []
    ) {
        self.skills = skills
        self.plugins = plugins
        self.apps = apps
        self.mcpServers = mcpServers
        self.warnings = warnings
    }

    package var enabledSkillCount: Int {
        skills.filter(\.enabled).count
    }

    package var accessibleAppCount: Int {
        apps.filter(\.isAccessible).count
    }

    package var mcpToolCount: Int {
        mcpServers.reduce(0) { $0 + $1.toolCount }
    }
}

package struct CodexSkillInventoryItem: Codable, Equatable, Sendable {
    package var name: String
    package var description: String?
    package var path: String?
    package var enabled: Bool

    package init(name: String, description: String? = nil, path: String? = nil, enabled: Bool = true) {
        self.name = name
        self.description = description
        self.path = path
        self.enabled = enabled
    }
}

package struct CodexPluginInventoryItem: Codable, Equatable, Sendable {
    package var name: String
    package var displayName: String?
    package var skillCount: Int
    package var appCount: Int
    package var mcpServerCount: Int

    package init(name: String, displayName: String? = nil, skillCount: Int = 0, appCount: Int = 0, mcpServerCount: Int = 0) {
        self.name = name
        self.displayName = displayName
        self.skillCount = skillCount
        self.appCount = appCount
        self.mcpServerCount = mcpServerCount
    }
}

package struct CodexAppInventoryItem: Codable, Equatable, Sendable {
    package var id: String
    package var name: String
    package var description: String?
    package var isAccessible: Bool
    package var isEnabled: Bool
    package var pluginDisplayNames: [String]
    package var labels: [String: String]

    package init(id: String, name: String, description: String? = nil, isAccessible: Bool = false, isEnabled: Bool = false, pluginDisplayNames: [String] = [], labels: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.description = description
        self.isAccessible = isAccessible
        self.isEnabled = isEnabled
        self.pluginDisplayNames = pluginDisplayNames
        self.labels = labels
    }
}

package struct CodexMcpServerInventoryItem: Codable, Equatable, Sendable {
    package var name: String
    package var toolCount: Int
    package var resourceCount: Int
    package var resourceTemplateCount: Int
    package var authStatus: String?

    package init(name: String, toolCount: Int = 0, resourceCount: Int = 0, resourceTemplateCount: Int = 0, authStatus: String? = nil) {
        self.name = name
        self.toolCount = toolCount
        self.resourceCount = resourceCount
        self.resourceTemplateCount = resourceTemplateCount
        self.authStatus = authStatus
    }
}

package enum CapabilityInvocationStatus: String, Codable, Equatable, Sendable {
    case discovered
    case callable
    case blocked
    case unsupported
}

package struct CodexCapabilityInvocation: Codable, Equatable, Sendable {
    package var name: String
    package var status: CapabilityInvocationStatus
    package var detail: String

    package init(name: String, status: CapabilityInvocationStatus, detail: String) {
        self.name = name
        self.status = status
        self.detail = detail
    }
}

package struct CodexCapabilitySnapshot: Equatable, Sendable {
    package var capabilities: CodexCapabilities
    package var cachedAt: String
    package var refreshed: Bool
    package var cacheAgeSeconds: Int?

    package init(capabilities: CodexCapabilities, cachedAt: String, refreshed: Bool, cacheAgeSeconds: Int?) {
        self.capabilities = capabilities
        self.cachedAt = cachedAt
        self.refreshed = refreshed
        self.cacheAgeSeconds = cacheAgeSeconds
    }
}

internal let staleCodexCapabilityCacheAgeSeconds = 86_400

private struct CodexCapabilityCacheEntry: Codable {
    var cachedAt: String
    var capabilities: CodexCapabilities
}

package struct CodexThreadTurnSummary: Equatable, Sendable {
    package var status: String
    package var updatedAt: String
    package var userPreview: String
    package var answerPreview: String

    package init(status: String, updatedAt: String, userPreview: String, answerPreview: String) {
        self.status = status
        self.updatedAt = updatedAt
        self.userPreview = userPreview
        self.answerPreview = answerPreview
    }
}

package struct CodexThreadHistory: Equatable, Sendable {
    package var threadId: String
    package var turns: [CodexThreadTurnSummary]

    package init(threadId: String, turns: [CodexThreadTurnSummary]) {
        self.threadId = threadId
        self.turns = turns
    }
}

package enum CodexAppServerError: Error, CustomStringConvertible, Equatable, Sendable {
    case invalidResponse(String)
    case processError(String)
    case rpcError(String)
    case timedOut(String)

    package var description: String {
        switch self {
        case .invalidResponse(let message), .processError(let message), .rpcError(let message), .timedOut(let message):
            return message
        }
    }
}

package typealias CodexInteractiveCallbackResponder = @Sendable (_ method: String, _ requestId: Any, _ params: [String: Any]?) throws -> [String: Any]

package protocol CodexAppServerConnection: AnyObject, Sendable {
    func start() throws
    func send(_ message: [String: Any]) throws
    func readLine(deadline: Date) throws -> String?
    func close()
    var processIdentifier: Int32? { get }
    var diagnostics: String { get }
}

package final class CodexAppServerClient: @unchecked Sendable {
    private let makeConnection: @Sendable () throws -> CodexAppServerConnection
    private let timeoutMs: Int

    package convenience init(command: String, timeoutMs: Int = 15_000) {
        self.init(timeoutMs: timeoutMs) {
            ProcessCodexAppServerConnection(command: command)
        }
    }

    package init(timeoutMs: Int = 15_000, makeConnection: @escaping @Sendable () throws -> CodexAppServerConnection) {
        self.timeoutMs = timeoutMs
        self.makeConnection = makeConnection
    }

    package func threadRead(threadId: String, includeTurns: Bool = true) async throws -> CodexThreadHistory {
        let timeoutMs = timeoutMs
        let makeConnection = makeConnection
        return try await Task.detached {
            let connection = try makeConnection()
            let rpc = CodexAppServerRPC(connection: connection, requestTimeoutMs: timeoutMs)
            defer { rpc.close() }
            try rpc.initialize()
            let result = try rpc.request(method: "thread/read", params: [
                "threadId": threadId,
                "includeTurns": includeTurns
            ])
            return codexThreadHistory(from: result, fallbackThreadId: threadId)
        }.value
    }

    package func capabilityInventory(cwd: String, forceReload: Bool = false) async throws -> CodexToolInventory {
        let timeoutMs = timeoutMs
        let makeConnection = makeConnection
        return try await Task.detached {
            let connection = try makeConnection()
            let rpc = CodexAppServerRPC(connection: connection, requestTimeoutMs: timeoutMs)
            defer { rpc.close() }
            try rpc.initialize()

            var inventory = CodexToolInventory()
            inventory.skills = try rpc.optionalRequest(
                method: "skills/list",
                params: ["cwds": [cwd], "forceReload": forceReload],
                warning: &inventory.warnings
            ).map(codexSkillInventoryItems) ?? []
            inventory.plugins = try rpc.optionalRequest(
                method: "plugin/list",
                params: ["cwds": [cwd]],
                warning: &inventory.warnings
            ).map(codexPluginInventoryItems) ?? []
            inventory.apps = try rpc.optionalRequest(
                method: "app/list",
                params: ["limit": 200, "forceRefetch": forceReload],
                warning: &inventory.warnings
            ).map(codexAppInventoryItems) ?? []
            inventory.mcpServers = try rpc.optionalRequest(
                method: "mcpServerStatus/list",
                params: ["limit": 200, "detail": "toolsAndAuthOnly"],
                warning: &inventory.warnings
            ).map(codexMcpServerInventoryItems) ?? []
            return inventory
        }.value
    }
}

package final class CodexAppServerBackend: CodexBackend, @unchecked Sendable {
    private let config: BridgeConfig
    private let paths: RuntimePaths
    private let makeConnection: @Sendable () throws -> CodexAppServerConnection
    private let interactiveCallbackResponder: CodexInteractiveCallbackResponder?

    package convenience init(config: BridgeConfig, paths: RuntimePaths) {
        self.init(config: config, paths: paths, interactiveCallbackResponder: nil) {
            ProcessCodexAppServerConnection(command: config.codex.command)
        }
    }

    package convenience init(config: BridgeConfig, paths: RuntimePaths, interactiveCallbackResponder: CodexInteractiveCallbackResponder?) {
        self.init(config: config, paths: paths, interactiveCallbackResponder: interactiveCallbackResponder) {
            ProcessCodexAppServerConnection(command: config.codex.command)
        }
    }

    package init(config: BridgeConfig, paths: RuntimePaths, interactiveCallbackResponder: CodexInteractiveCallbackResponder? = nil, makeConnection: @escaping @Sendable () throws -> CodexAppServerConnection) {
        self.config = config
        self.paths = paths
        self.makeConnection = makeConnection
        self.interactiveCallbackResponder = interactiveCallbackResponder
    }

    package func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        let config = config
        let paths = paths
        let makeConnection = makeConnection
        let interactiveCallbackResponder = interactiveCallbackResponder
        return try await Task.detached {
            let collector = CodexAppServerTurnCollector(onEvent: onEvent)
            let connection = try makeConnection()
            var namingWarnings: [String] = []
            let rpc = CodexAppServerRPC(
                connection: connection,
                requestTimeoutMs: appServerRequestTimeoutMs(config: config),
                turnTimeoutMs: config.timeoutMs,
                onNotification: { message in
                    collector.handleNotification(message)
                },
                interactiveCallbackResponder: interactiveCallbackResponder
            )
            defer { rpc.close() }

            do {
                try rpc.initialize()
                if let pid = connection.processIdentifier {
                    onEvent?(.processStarted(pid))
                }

                let threadId: String
                if let sessionId, !sessionId.isEmpty {
                    let resume = try rpc.request(method: "thread/resume", params: appServerThreadResumeParams(config: config, paths: paths, threadId: sessionId))
                    threadId = appServerThreadId(from: resume, fallback: sessionId)
                } else {
                    let start = try rpc.request(method: "thread/start", params: appServerThreadStartParams(config: config, paths: paths))
                    threadId = appServerThreadId(from: start, fallback: nil)
                }
                guard !threadId.isEmpty else {
                    throw CodexBackendFailure(
                        message: "Codex app-server did not return a thread id.",
                        stdout: "",
                        stderr: connection.diagnostics,
                        timedOut: false,
                        blockedText: nil
                    )
                }
                collector.setThreadId(threadId)
                onEvent?(.sessionStarted(threadId))

                let startedNewThread = sessionId?.isEmpty != false
                let threadName = appServerThreadName(from: request)
                let shouldNameBeforeTurn = threadName != nil && (
                    request.threadNamePolicy == .enforce || startedNewThread
                )
                if shouldNameBeforeTurn, let threadName {
                    appServerSetThreadName(
                        threadName,
                        threadId: threadId,
                        stage: "before turn",
                        rpc: rpc,
                        paths: paths,
                        warnings: &namingWarnings
                    )
                }

                let turn = try rpc.request(method: "turn/start", params: appServerTurnStartParams(config: config, request: request, threadId: threadId))
                if let turnId = appServerTurnId(from: turn) {
                    collector.setTurnId(turnId)
                    onEvent?(.turnStarted(turnId))
                }

                let completed = try rpc.readNotifications(until: { message in
                    collector.handleNotification(message)
                    return collector.isFinished
                })
                if !completed {
                    let diagnostics = appServerDiagnostics(connection.diagnostics, warnings: namingWarnings)
                    throw CodexBackendFailure(
                        message: "Timed out waiting for Codex app-server turn to finish.",
                        stdout: "",
                        stderr: diagnostics,
                        timedOut: true,
                        blockedText: permissionBlock(in: diagnostics)
                    )
                }
                if let failure = collector.failure(diagnostics: appServerDiagnostics(connection.diagnostics, warnings: namingWarnings)) {
                    throw failure
                }
                if startedNewThread, request.threadNamePolicy == .enforce, let threadName {
                    appServerSetThreadName(
                        threadName,
                        threadId: threadId,
                        stage: "after first turn",
                        rpc: rpc,
                        paths: paths,
                        warnings: &namingWarnings
                    )
                }
                guard let finalText = collector.finalAnswer else {
                    let diagnostics = appServerDiagnostics(connection.diagnostics, warnings: namingWarnings)
                    throw CodexBackendFailure(
                        message: "Codex app-server completed without a final reply.",
                        stdout: "",
                        stderr: diagnostics,
                        timedOut: false,
                        blockedText: permissionBlock(in: diagnostics)
                    )
                }
                return CodexResponse(
                    text: finalText,
                    sessionId: threadId,
                    stdout: "",
                    stderr: appServerDiagnostics(connection.diagnostics, warnings: namingWarnings),
                    args: ["app-server", "--listen", "stdio://"],
                    outputPath: collector.outputPath ?? ""
                )
            } catch let error as CodexBackendFailure {
                throw error
            } catch let error as CodexAppServerError {
                let diagnostics = appServerDiagnostics(connection.diagnostics, warnings: namingWarnings)
                throw CodexBackendFailure(
                    message: "Codex app-server error: \(error.description)",
                    stdout: "",
                    stderr: diagnostics,
                    timedOut: {
                        if case .timedOut = error { return true }
                        return false
                    }(),
                    blockedText: permissionBlock(in: error.description + "\n" + diagnostics)
                )
            } catch {
                let diagnostics = appServerDiagnostics(connection.diagnostics, warnings: namingWarnings)
                throw CodexBackendFailure(
                    message: "Codex app-server error: \(error)",
                    stdout: "",
                    stderr: diagnostics,
                    timedOut: String(describing: error).localizedCaseInsensitiveContains("timed out"),
                    blockedText: permissionBlock(in: String(describing: error) + "\n" + diagnostics)
                )
            }
        }.value
    }
}

private func appServerSetThreadName(
    _ name: String,
    threadId: String,
    stage: String,
    rpc: CodexAppServerRPC,
    paths: RuntimePaths,
    warnings: inout [String]
) {
    do {
        _ = try rpc.request(
            method: "thread/name/set",
            params: appServerThreadNameParams(threadId: threadId, name: name)
        )
    } catch {
        let detail: String
        if let error = error as? CodexAppServerError {
            detail = error.description
        } else {
            detail = String(describing: error)
        }
        let warning = "thread/name/set failed \(stage): \(detail)"
        warnings.append(warning)
        appendAppServerWarning(warning, paths: paths)
    }
}

private func appServerDiagnostics(_ diagnostics: String, warnings: [String]) -> String {
    ([diagnostics.trimmingCharacters(in: .whitespacesAndNewlines)] + warnings)
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
}

private func appendAppServerWarning(_ message: String, paths: RuntimePaths) {
    try? FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)
    let url = paths.logsDir.appendingPathComponent("swift-helper.log")
    guard let data = "\(DateCodec.iso()) WARNING \(message)\n".data(using: .utf8) else { return }
    if FileManager.default.fileExists(atPath: url.path), let handle = try? FileHandle(forWritingTo: url) {
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
        try? handle.close()
    } else {
        try? data.write(to: url)
    }
}

/// Every JSON-RPC method name the bridge matches on when talking to `codex app-server`.
/// Server requests and notifications arrive as strings; parse them with
/// `AppServerMethod(rawValue:)` and treat `nil` as an unknown method.
package enum AppServerMethod: String, CaseIterable, Sendable {
    case commandExecutionRequestApproval = "item/commandExecution/requestApproval"
    case fileChangeRequestApproval = "item/fileChange/requestApproval"
    case execCommandApproval
    case applyPatchApproval
    case toolCall = "item/tool/call"
    case toolRequestUserInput = "item/tool/requestUserInput"
    case mcpElicitationRequest = "mcpServer/elicitation/request"
    case permissionsRequestApproval = "item/permissions/requestApproval"
    case chatgptAuthTokensRefresh = "account/chatgptAuthTokens/refresh"
    case attestationGenerate = "attestation/generate"
    case threadStarted = "thread/started"
    case turnStarted = "turn/started"
    case agentMessageDelta = "item/agentMessage/delta"
    case itemCompleted = "item/completed"
    case errorNotification = "error"
    case turnCompleted = "turn/completed"
    case threadStatusChanged = "thread/status/changed"
    case bridgeServerRequestResolved = "bridge/serverRequest/resolved"
    case bridgeServerRequestUnsupported = "bridge/serverRequest/unsupported"
}

internal func appServerInitializeParams() -> [String: Any] {
    [
        "clientInfo": [
            "name": "messages_codex_bridge_swift",
            "title": "Messages Codex Bridge",
            "version": BridgeVersion.current
        ],
        "capabilities": [
            "experimentalApi": true
        ]
    ]
}

/// The per-request RPC deadline. Defaults to the overall turn timeout so that
/// long-running mid-turn server requests (for example forwarded `mcpServer/tool/call`
/// work) keep the same deadline they had historically; an explicit
/// `codex.rpcTimeoutMs` opts into a shorter per-request deadline.
internal func appServerRequestTimeoutMs(config: BridgeConfig) -> Int {
    config.codex.rpcTimeoutMs ?? config.timeoutMs
}

/// One-shot timeout guard for a blocking RPC read. `markCompleted()` (called when the read
/// finishes) cancels the pending timer; a timer that still fires after completion becomes a
/// no-op, so a finished request can never close the connection a second time.
package final class AppServerRequestTimeout: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var fired = false
    private var workItem: DispatchWorkItem?
    private let onTimeout: @Sendable () -> Void

    package init(onTimeout: @escaping @Sendable () -> Void) {
        self.onTimeout = onTimeout
    }

    package func schedule(afterMs: Int, on queue: DispatchQueue = .global()) {
        let item = DispatchWorkItem { [weak self] in self?.fire() }
        lock.lock()
        workItem = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + .milliseconds(max(0, afterMs)), execute: item)
    }

    /// Runs `onTimeout` unless the request already completed or the timeout already fired.
    package func fire() {
        lock.lock()
        let shouldFire = !completed && !fired
        fired = true
        lock.unlock()
        if shouldFire {
            onTimeout()
        }
    }

    /// Marks the request as completed and cancels the pending timer. Safe to call repeatedly.
    package func markCompleted() {
        lock.lock()
        completed = true
        let item = workItem
        workItem = nil
        lock.unlock()
        item?.cancel()
    }
}

private final class CodexAppServerRPC {
    private let connection: CodexAppServerConnection
    private let requestTimeoutMs: Int
    private let turnTimeoutMs: Int
    private let onNotification: (([String: Any]) -> Void)?
    private let interactiveCallbackResponder: CodexInteractiveCallbackResponder?
    private var nextId = 1

    init(
        connection: CodexAppServerConnection,
        requestTimeoutMs: Int,
        turnTimeoutMs: Int? = nil,
        onNotification: (([String: Any]) -> Void)? = nil,
        interactiveCallbackResponder: CodexInteractiveCallbackResponder? = nil
    ) {
        self.connection = connection
        self.requestTimeoutMs = requestTimeoutMs
        self.turnTimeoutMs = turnTimeoutMs ?? requestTimeoutMs
        self.onNotification = onNotification
        self.interactiveCallbackResponder = interactiveCallbackResponder
    }

    func initialize() throws {
        try connection.start()
        _ = try request(method: "initialize", params: appServerInitializeParams())
        try connection.send(["method": "initialized", "params": [:]])
    }

    func request(method: String, params: [String: Any]) throws -> [String: Any] {
        let id = nextId
        nextId += 1
        try connection.send(["id": id, "method": method, "params": params])
        return try readResponse(id: id)
    }

    func optionalRequest(method: String, params: [String: Any], warning warnings: inout [String]) throws -> [String: Any]? {
        do {
            return try request(method: method, params: params)
        } catch let error as CodexAppServerError {
            warnings.append("\(method) unavailable: \(error.description)")
            return nil
        }
    }

    func close() {
        connection.close()
    }

    private func readResponse(id: Int) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(Double(requestTimeoutMs) / 1000)
        let timeout = AppServerRequestTimeout { [connection] in connection.close() }
        timeout.schedule(afterMs: requestTimeoutMs)
        defer { timeout.markCompleted() }
        while Date() < deadline {
            guard let message = try readMessage(deadline: deadline) else { break }
            if let responseId = jsonRpcId(message["id"]), responseId == id {
                if let error = message["error"] as? [String: Any] {
                    throw CodexAppServerError.rpcError(searchableText(error["message"] ?? error))
                }
                guard let result = message["result"] as? [String: Any] else {
                    throw CodexAppServerError.invalidResponse("Codex app-server response \(id) did not include an object result.")
                }
                timeout.markCompleted()
                return result
            }
            if try handleServerRequestIfNeeded(message) {
                continue
            }
            onNotification?(message)
        }
        let detail = connection.diagnostics.trimmingCharacters(in: .whitespacesAndNewlines)
        throw CodexAppServerError.timedOut(detail.isEmpty ? "Timed out waiting for Codex app-server response \(id)." : "Timed out waiting for Codex app-server response \(id): \(detail)")
    }

    func readNotifications(until predicate: ([String: Any]) -> Bool) throws -> Bool {
        let deadline = Date().addingTimeInterval(Double(turnTimeoutMs) / 1000)
        let timeout = AppServerRequestTimeout { [connection] in connection.close() }
        timeout.schedule(afterMs: turnTimeoutMs)
        defer { timeout.markCompleted() }
        while Date() < deadline {
            guard let message = try readMessage(deadline: deadline) else { break }
            if try handleServerRequestIfNeeded(message) {
                if predicate(message) {
                    timeout.markCompleted()
                    return true
                }
                continue
            }
            if predicate(message) {
                timeout.markCompleted()
                return true
            }
        }
        return false
    }

    private func readMessage(deadline: Date) throws -> [String: Any]? {
        while Date() < deadline {
            guard let line = try connection.readLine(deadline: deadline) else {
                return nil
            }
            guard let message = parseJSONObjectLine(line) else {
                continue
            }
            return message
        }
        return nil
    }

    private func handleServerRequestIfNeeded(_ message: [String: Any]) throws -> Bool {
        guard let requestId = message["id"],
              let method = message["method"] as? String else {
            return false
        }
        let response = try serverRequestResponse(method: method, requestId: requestId, params: message["params"] as? [String: Any])
        onNotification?(serverRequestNotification(method: method, response: response))
        var reply = response
        reply["id"] = requestId
        try connection.send(reply)
        return true
    }

    private func serverRequestResponse(method: String, requestId: Any, params: [String: Any]?) throws -> [String: Any] {
        switch AppServerMethod(rawValue: method) {
        case .toolCall:
            return try dynamicToolCallResponse(params: params)
        case .toolRequestUserInput, .mcpElicitationRequest:
            if let interactiveCallbackResponder {
                return try interactiveCallbackResponder(method, requestId, params)
            }
            return appServerAutomaticServerRequestResponse(method: method)
        default:
            return appServerAutomaticServerRequestResponse(method: method)
        }
    }

    private func dynamicToolCallResponse(params: [String: Any]?) throws -> [String: Any] {
        guard let params,
              let tool = params["tool"] as? String,
              let threadId = params["threadId"] as? String else {
            return ["result": dynamicToolFailure("Dynamic tool call was missing required thread/tool fields.")]
        }
        guard let server = mcpServerName(forDynamicToolNamespace: params["namespace"] as? String) else {
            let name = dynamicToolDisplayName(namespace: params["namespace"] as? String, tool: tool)
            return ["result": dynamicToolFailure("\(name) is known to Codex, but this bridge can only execute MCP-backed dynamic tools from app-server.")]
        }

        do {
            let arguments = params["arguments"] ?? [String: Any]()
            let meta = params["_meta"] ?? NSNull()
            let result = try request(method: "mcpServer/tool/call", params: [
                "threadId": threadId,
                "server": server,
                "tool": tool,
                "arguments": arguments,
                "_meta": meta
            ])
            return ["result": dynamicToolResponse(fromMcpResult: result)]
        } catch {
            let name = dynamicToolDisplayName(namespace: params["namespace"] as? String, tool: tool)
            return ["result": dynamicToolFailure("\(name) failed through app-server MCP forwarding: \(error)")]
        }
    }
}

/// Human-readable reason attached to automatic approval declines so the Codex side can
/// explain why the bridge refused instead of failing silently.
internal let appServerApprovalDeclineReason = "Messages bridge runs with Codex approvals disabled; approval prompts are declined automatically."

/// Reason attached when a job's interactive callback is declined because a
/// different job's callback already holds the single pending slot.
internal let interactiveCallbackBusyDeclineReason = "Another thread is already waiting for a Messages reply."

/// Automatic decline for an interactive callback that arrives while another
/// job's callback is pending — the same auto-decline shape the bridge uses for
/// interactive callbacks it cannot answer (JSON-RPC error carrying a
/// human-readable reason, following the `appServerApprovalDeclineReason`
/// precedent).
internal func interactiveCallbackBusyResponse() -> [String: Any] {
    unsupportedInteractiveCallbackResponse(interactiveCallbackBusyDeclineReason)
}

/// The bridge's automatic reply for server requests it answers without user interaction.
/// `item/tool/call` and responder-backed interactive callbacks are handled separately by the
/// RPC loop before falling through to this function.
internal func appServerAutomaticServerRequestResponse(method: String) -> [String: Any] {
    guard let known = AppServerMethod(rawValue: method) else {
        return unsupportedServerRequestResponse(method)
    }
    switch known {
    case .commandExecutionRequestApproval, .fileChangeRequestApproval:
        return ["result": ["decision": "decline", "reason": appServerApprovalDeclineReason]]
    case .execCommandApproval, .applyPatchApproval:
        return ["result": ["decision": "denied", "reason": appServerApprovalDeclineReason]]
    case .toolRequestUserInput:
        return unsupportedInteractiveCallbackResponse(
            "Codex app-server request \(known.rawValue) requires interactive user input that the Messages bridge cannot answer. Ask the user to continue in Codex Desktop or send a new Messages reply with the requested choice."
        )
    case .mcpElicitationRequest:
        return unsupportedInteractiveCallbackResponse(
            "Codex app-server request \(known.rawValue) requires MCP elicitation that the Messages bridge cannot answer. Ask the user to continue in Codex Desktop or send a new Messages reply with the requested confirmation."
        )
    case .permissionsRequestApproval:
        return unsupportedInteractiveCallbackResponse(
            "Codex app-server request \(known.rawValue) requested a permission profile change that the Messages bridge cannot safely grant. Ask the user to continue in Codex Desktop or send a new Messages reply with a narrower request."
        )
    case .chatgptAuthTokensRefresh:
        return unsupportedInteractiveCallbackResponse(
            "Codex app-server requested ChatGPT auth token refresh through a client API that the Messages bridge cannot provide."
        )
    case .attestationGenerate:
        return unsupportedInteractiveCallbackResponse(
            "Codex app-server requested client attestation that the Messages bridge cannot provide."
        )
    case .toolCall, .threadStarted, .turnStarted, .agentMessageDelta, .itemCompleted,
         .errorNotification, .turnCompleted, .threadStatusChanged,
         .bridgeServerRequestResolved, .bridgeServerRequestUnsupported:
        return unsupportedServerRequestResponse(method)
    }
}

private func unsupportedServerRequestResponse(_ method: String) -> [String: Any] {
    [
        "error": [
            "code": -32601,
            "message": "Unsupported app-server request: \(method)"
        ]
    ]
}

private func unsupportedInteractiveCallbackResponse(_ message: String) -> [String: Any] {
    [
        "error": [
            "code": -32004,
            "message": message
        ]
    ]
}

private func mcpServerName(forDynamicToolNamespace namespace: String?) -> String? {
    let raw = (namespace ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return nil }
    if raw == "codex_app" || raw == "codex_apps" || raw == "mcp__codex_apps__" {
        return "codex_apps"
    }
    if raw.hasPrefix("mcp__"), raw.hasSuffix("__"), raw.count > 7 {
        let start = raw.index(raw.startIndex, offsetBy: 5)
        let end = raw.index(raw.endIndex, offsetBy: -2)
        return String(raw[start..<end])
    }
    if raw.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil {
        return raw
    }
    return nil
}

private func dynamicToolDisplayName(namespace: String?, tool: String) -> String {
    [namespace, tool]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .joined(separator: ".")
}

private func dynamicToolFailure(_ text: String) -> [String: Any] {
    [
        "success": false,
        "contentItems": [
            ["type": "inputText", "text": text]
        ]
    ]
}

private func dynamicToolResponse(fromMcpResult result: [String: Any]) -> [String: Any] {
    let isError = result["isError"] as? Bool ?? false
    let content = result["content"] as? [Any] ?? []
    let contentItems = dynamicToolContentItems(fromMcpContent: content)
    let fallback: [[String: Any]] = [
        ["type": "inputText", "text": isError ? "Tool failed without content." : "Tool completed without text output."]
    ]
    return [
        "success": !isError,
        "contentItems": contentItems.isEmpty ? fallback : contentItems
    ]
}

private func dynamicToolContentItems(fromMcpContent content: [Any]) -> [[String: Any]] {
    content.compactMap { item in
        if let object = item as? [String: Any] {
            let type = object["type"] as? String
            if type == "text", let text = object["text"] as? String {
                return ["type": "inputText", "text": text]
            }
            if type == "image", let url = object["imageUrl"] as? String ?? object["url"] as? String {
                return ["type": "inputImage", "imageUrl": url]
            }
            if let text = object["text"] as? String {
                return ["type": "inputText", "text": text]
            }
            return ["type": "inputText", "text": dynamicToolSearchableText(object)]
        }
        return ["type": "inputText", "text": searchableText(item)]
    }
}

private func dynamicToolSearchableText(_ value: Any) -> String {
    if let string = value as? String { return string }
    if let array = value as? [Any] { return array.map(dynamicToolSearchableText).joined(separator: "\n") }
    if let dict = value as? [String: Any] {
        return dict
            .keys
            .sorted()
            .map { key in
                let text = dynamicToolSearchableText(dict[key] ?? "")
                return text.isEmpty ? key : "\(key): \(text)"
            }
            .joined(separator: "\n")
    }
    return "\(value)"
}

private func serverRequestNotification(method: String, response: [String: Any]) -> [String: Any] {
    let succeeded = response["result"] != nil
    let detail = succeeded ? "Handled app-server request \(method)." : searchableText(response["error"] ?? response)
    return [
        "method": succeeded ? AppServerMethod.bridgeServerRequestResolved.rawValue : AppServerMethod.bridgeServerRequestUnsupported.rawValue,
        "params": [
            "method": method,
            "status": succeeded ? "handled" : "failed",
            "detail": detail
        ]
    ]
}

/// Bounded, insertion-ordered accumulation of `item/agentMessage/delta` text per item.
/// The map is capped so a turn that streams deltas for many items (or never completes
/// them) cannot grow memory without bound; the oldest in-flight item is evicted first.
package struct AgentMessageDeltaBuffers: Sendable {
    package let limit: Int
    private var texts: [String: String] = [:]
    private var order: [String] = []

    package init(limit: Int = 16) {
        self.limit = max(1, limit)
    }

    package mutating func appendDelta(_ delta: String, forItem itemId: String) {
        if texts[itemId] == nil {
            texts[itemId] = ""
            order.append(itemId)
            while order.count > limit {
                let evicted = order.removeFirst()
                texts.removeValue(forKey: evicted)
            }
        }
        texts[itemId, default: ""] += delta
    }

    package func text(forItem itemId: String) -> String? {
        texts[itemId]
    }

    package mutating func removeBuffer(forItem itemId: String) {
        guard texts.removeValue(forKey: itemId) != nil else { return }
        order.removeAll { $0 == itemId }
    }

    package mutating func removeAll() {
        texts.removeAll()
        order.removeAll()
    }

    /// Item ids currently buffered, oldest first.
    package var itemIds: [String] { order }
    package var isEmpty: Bool { order.isEmpty }
}

package final class CodexAppServerTurnCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: (@Sendable (CodexStreamEvent) -> Void)?
    private var threadId: String?
    private var turnId: String?
    private var finished = false
    private var errorText: String?
    private var finalText: String?
    private var agentMessageBuffers = AgentMessageDeltaBuffers()
    private var sessionPath: String?

    package init(onEvent: (@Sendable (CodexStreamEvent) -> Void)?) {
        self.onEvent = onEvent
    }

    package var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    package var finalAnswer: String? {
        lock.lock()
        defer { lock.unlock() }
        return finalText.map(cleanPlainText).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Item ids with buffered agent-message deltas, oldest first (exposed for tests).
    package var bufferedAgentMessageItemIds: [String] {
        lock.lock()
        defer { lock.unlock() }
        return agentMessageBuffers.itemIds
    }

    var outputPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return sessionPath
    }

    func setThreadId(_ id: String) {
        lock.lock()
        threadId = id
        lock.unlock()
    }

    func setTurnId(_ id: String) {
        lock.lock()
        turnId = id
        lock.unlock()
    }

    func failure(diagnostics: String) -> CodexBackendFailure? {
        lock.lock()
        let text = errorText
        lock.unlock()
        guard let text, !text.isEmpty else { return nil }
        return CodexBackendFailure(
            message: text,
            stdout: "",
            stderr: diagnostics,
            timedOut: false,
            blockedText: permissionBlock(in: text + "\n" + diagnostics)
        )
    }

    package func handleNotification(_ message: [String: Any]) {
        guard let method = message["method"] as? String else { return }
        let params = message["params"] as? [String: Any] ?? [:]
        var events: [CodexStreamEvent] = []

        lock.lock()
        switch AppServerMethod(rawValue: method) {
        case .threadStarted:
            if let thread = params["thread"] as? [String: Any] {
                if let id = thread["id"] as? String {
                    threadId = id
                    events.append(.sessionStarted(id))
                }
                if let path = thread["path"] as? String {
                    sessionPath = path
                }
            }
        case .turnStarted:
            if let id = (params["turn"] as? [String: Any])?["id"] as? String ?? params["turnId"] as? String {
                turnId = id
                events.append(.turnStarted(id))
            }
        case .agentMessageDelta:
            if let itemId = params["itemId"] as? String, let delta = params["delta"] as? String {
                agentMessageBuffers.appendDelta(delta, forItem: itemId)
            }
        case .itemCompleted:
            if let item = params["item"] as? [String: Any] {
                if appServerItemIndicatesFailure(item), let block = permissionBlock(in: searchableText(item)) {
                    events.append(.blocker(block))
                }
                if item["type"] as? String == "agentMessage" {
                    let phase = item["phase"] as? String ?? ""
                    let text = textValue(in: item, keys: ["text", "message", "content"]) ?? ((item["id"] as? String).flatMap { agentMessageBuffers.text(forItem: $0) })
                    if phase == "final_answer" || phase == "final" {
                        finalText = text
                    }
                }
                if let itemId = item["id"] as? String {
                    agentMessageBuffers.removeBuffer(forItem: itemId)
                }
            }
        case .errorNotification:
            errorText = cleanPlainText(searchableText(params["error"] ?? params))
        case .turnCompleted:
            if let turn = params["turn"] as? [String: Any],
               let error = turn["error"], !(error is NSNull) {
                errorText = cleanPlainText(searchableText(error))
            }
            agentMessageBuffers.removeAll()
            finished = true
        case .threadStatusChanged:
            if let status = params["status"] as? [String: Any],
               status["type"] as? String == "systemError",
               errorText == nil {
                errorText = "Codex app-server reported a system error."
            }
        case .bridgeServerRequestUnsupported:
            if let detail = params["detail"] as? String {
                events.append(.blocker(detail))
                errorText = detail
                finished = true
            }
        default:
            break
        }
        if let summary = codexProgressSummary(from: message) {
            events.append(.progress(summary))
        }
        lock.unlock()

        for event in events {
            onEvent?(event)
        }
    }
}

private func appServerItemIndicatesFailure(_ item: [String: Any]) -> Bool {
    let status = (item["status"] as? String ?? "").lowercased()
    if ["failed", "failure", "error"].contains(status) {
        return true
    }
    if let error = item["error"], !(error is NSNull) {
        return true
    }
    return false
}

internal func appServerThreadStartParams(config: BridgeConfig, paths: RuntimePaths) -> [String: Any] {
    var params: [String: Any] = [
        "cwd": config.codex.cwd,
        "approvalPolicy": config.codex.effectiveApprovalPolicy,
        "sandbox": config.codex.effectiveSandboxPolicy,
        "ephemeral": false,
        "sessionStartSource": "clear",
        "threadSource": "user"
    ]
    if let instructions = bridgeDeveloperInstructions(config: config, paths: paths) {
        params["developerInstructions"] = instructions
    }
    return params
}

internal func appServerThreadResumeParams(config: BridgeConfig, paths: RuntimePaths, threadId: String) -> [String: Any] {
    var params: [String: Any] = [
        "threadId": threadId,
        "cwd": config.codex.cwd,
        "approvalPolicy": config.codex.effectiveApprovalPolicy,
        "sandbox": config.codex.effectiveSandboxPolicy
    ]
    if let instructions = bridgeDeveloperInstructions(config: config, paths: paths) {
        params["developerInstructions"] = instructions
    }
    return params
}

private func appServerThreadNameParams(threadId: String, name: String) -> [String: Any] {
    [
        "threadId": threadId,
        "name": name
    ]
}

internal func appServerTurnStartParams(config: BridgeConfig, request: PromptRequest, threadId: String) -> [String: Any] {
    var params: [String: Any] = [
        "threadId": threadId,
        "input": appServerInputItems(from: request),
        "cwd": config.codex.cwd,
        "approvalPolicy": config.codex.effectiveApprovalPolicy,
        "sandboxPolicy": ["type": appServerSandboxPolicyType(config.codex.effectiveSandboxPolicy)]
    ]
    // Without explicit overrides, turns inherit whatever ~/.codex/config.toml
    // currently selects, which drifts with the desktop app's model picker.
    if let model = config.codex.model, !model.isEmpty {
        params["model"] = model
    }
    if let effort = config.codex.reasoningEffort, !effort.isEmpty {
        params["effort"] = effort
    }
    if let tier = config.codex.serviceTier, !tier.isEmpty {
        params["serviceTier"] = tier
    }
    return params
}

/// Maps the kebab-case config sandbox policy to the camelCase `turn/start` payload casing
/// (`danger-full-access` → `dangerFullAccess`, `workspace-write` → `workspaceWrite`,
/// `read-only` → `readOnly`).
internal func appServerSandboxPolicyType(_ policy: String) -> String {
    let parts = policy.split(separator: "-")
    guard let first = parts.first else { return policy }
    let tail = parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }
    return ([String(first)] + tail).joined()
}

private func appServerInputItems(from request: PromptRequest) -> [[String: Any]] {
    var items: [[String: Any]] = [
        [
            "type": "text",
            "text": request.promptText,
            "text_elements": []
        ]
    ]
    for attachment in request.attachments where attachment.kind == "image" && attachment.exists {
        if let path = attachment.absolutePath {
            items.append(["type": "localImage", "path": path])
        }
    }
    return items
}

private func appServerThreadName(from request: PromptRequest) -> String? {
    request.threadName.flatMap(cleanThreadNameCandidate)
}

private func cleanThreadNameCandidate(_ value: String) -> String? {
    let text = value
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    return truncateForMessages(text, limit: 80)
}

private func bridgeDeveloperInstructions(config _: BridgeConfig, paths _: RuntimePaths) -> String? {
    let text = BridgeConstants.baseBridgeInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
}

internal func capabilityInvocations(for inventory: CodexToolInventory) -> [CodexCapabilityInvocation] {
    let mcpServers = Set(inventory.mcpServers.filter { $0.toolCount > 0 }.map { $0.name.lowercased() })
    let enabledSkills = Set(inventory.skills.filter(\.enabled).map { $0.name.lowercased() })
    var result: [CodexCapabilityInvocation] = []

    if enabledSkills.contains("chrome:chrome") {
        let callable = mcpServers.contains("node_repl")
        result.append(CodexCapabilityInvocation(
            name: "Chrome",
            status: callable ? .callable : .discovered,
            detail: callable ? "node_repl MCP is callable" : "Chrome skill is enabled, but node_repl MCP is not in the callable inventory"
        ))
    }
    if enabledSkills.contains("browser:browser") || enabledSkills.contains("browser-use:browser") {
        result.append(CodexCapabilityInvocation(
            name: "Browser",
            status: .discovered,
            detail: "browser skill is enabled; callable browser backend depends on app-server dynamic tool forwarding"
        ))
    }
    if enabledSkills.contains("computer-use:computer-use") || mcpServers.contains("computer-use") {
        let callable = mcpServers.contains("computer-use")
        result.append(CodexCapabilityInvocation(
            name: "Computer Use",
            status: callable ? .callable : .discovered,
            detail: callable ? "computer-use MCP is callable" : "Computer Use skill is enabled, but MCP server is not callable"
        ))
    }
    if inventory.accessibleAppCount > 0 {
        let callable = mcpServers.contains("codex_apps")
        result.append(CodexCapabilityInvocation(
            name: "Apps/connectors",
            status: callable ? .callable : .discovered,
            detail: callable ? "codex_apps MCP is callable" : "apps are accessible, but codex_apps MCP is not callable"
        ))
    }
    return result
}

private func capabilityInvocationStatusLines(for inventory: CodexToolInventory) -> [String] {
    let invocations = capabilityInvocations(for: inventory)
    guard !invocations.isEmpty else {
        return ["no named capability callability hints"]
    }
    return invocations.map { "\($0.name): \($0.status.rawValue) (\($0.detail))" }
}

private func appServerThreadId(from result: [String: Any], fallback: String?) -> String {
    if let id = (result["thread"] as? [String: Any])?["id"] as? String ?? result["id"] as? String ?? fallback {
        return id
    }
    return ""
}

private func appServerTurnId(from result: [String: Any]) -> String? {
    (result["turn"] as? [String: Any])?["id"] as? String ?? result["turnId"] as? String ?? result["id"] as? String
}

private final class ProcessCodexAppServerConnection: CodexAppServerConnection, @unchecked Sendable {
    private let command: String
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let diagnosticsBuffer = LockedDataBuffer()
    private let closedFlag = LockedBool()
    private var lineBuffer = LineChunkBuffer()
    private var pendingLines: [String] = []

    init(command: String) {
        self.command = command
    }

    var diagnostics: String {
        diagnosticsBuffer.string()
    }

    var processIdentifier: Int32? {
        process.isRunning ? process.processIdentifier : nil
    }

    func start() throws {
        if command.contains("/") {
            process.executableURL = URL(fileURLWithPath: command)
            process.arguments = ["app-server", "--listen", "stdio://"]
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [command, "app-server", "--listen", "stdio://"]
        }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        stderr.fileHandleForReading.readabilityHandler = { [diagnosticsBuffer] handle in
            let data = handle.availableData
            if !data.isEmpty {
                diagnosticsBuffer.append(data)
            }
        }
        do {
            try process.run()
        } catch {
            stderr.fileHandleForReading.readabilityHandler = nil
            throw CodexAppServerError.processError("Failed to start Codex app-server: \(error.localizedDescription)")
        }
    }

    func send(_ message: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: message)
        stdin.fileHandleForWriting.write(data)
        stdin.fileHandleForWriting.write(Data("\n".utf8))
    }

    func readLine(deadline: Date) throws -> String? {
        if !pendingLines.isEmpty {
            return pendingLines.removeFirst()
        }
        while Date() < deadline {
            let chunk = stdout.fileHandleForReading.availableData
            if chunk.isEmpty {
                return lineBuffer.flush()
            }
            pendingLines.append(contentsOf: lineBuffer.append(chunk))
            if !pendingLines.isEmpty {
                return pendingLines.removeFirst()
            }
        }
        return nil
    }

    func close() {
        guard closedFlag.setFirstTime() else { return }
        stderr.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            terminateProcessTree(rootPid: process.processIdentifier)
        }
        try? stdin.fileHandleForWriting.close()
    }
}

/// Incremental splitter for newline-delimited pipe output. Chunks accumulate in an internal
/// buffer; `append` emits every completed line (without its trailing `\n`) and keeps the
/// partial remainder for the next chunk. `flush` drains the trailing partial line at EOF.
package struct LineChunkBuffer: Sendable {
    private var buffer = Data()

    package init() {}

    package mutating func append(_ chunk: Data) -> [String] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var lines: [String] = []
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: buffer[buffer.startIndex..<newlineIndex], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
        }
        return lines
    }

    package mutating func flush() -> String? {
        guard !buffer.isEmpty else { return nil }
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll()
        return line
    }
}

private final class LockedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ newData: Data) {
        lock.lock()
        data.append(newData)
        lock.unlock()
    }

    func string() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    /// Sets the flag and reports whether this call was the one that flipped it.
    func setFirstTime() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !value else { return false }
        value = true
        return true
    }
}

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

private func textValue(in item: [String: Any], keys: [String]) -> String? {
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

private func jsonRpcId(_ value: Any?) -> Int? {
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
