import Foundation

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
    try? appendRotatingFile(data, to: url)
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
private func appServerThreadNameParams(threadId: String, name: String) -> [String: Any] {
    [
        "threadId": threadId,
        "name": name
    ]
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
