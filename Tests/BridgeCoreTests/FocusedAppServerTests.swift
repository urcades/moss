@testable import BridgeCore
import Foundation
import Testing

extension BridgeCoreFocusedTests {
@Suite("App-server behavior")
struct FocusedAppServerTests {
    @Test
    static func focusedChecks() async throws {
        try await testAppServerClientCapabilityInventory()
        try testThreadHistoryFormattingSummarizesLastThreeTurns()
        try testEmptyHistoryHasClearDegradedMessage()
        try testAutomationDirectiveStripping()
        try testSmsUrlRecipientNormalizesPhoneNumbers()
        try await testAppServerClientThreadReadSuccessAndCleanup()
        try await testAppServerClientRpcErrorAndCleanup()
        try await testAppServerClientInvalidResultAndTimeout()
        try await testAppServerTimeoutTerminatesChildProcesses()
        try await testAppServerBackendStartsThreadAndReturnsFinalAnswer()
        try await testAppServerBackendUsesDefaultSandboxForAutomationRequests()
        try await testAppServerBackendKeepsDeveloperInstructionsTransportOnly()
        try await testAppServerBackendDeveloperInstructionsPreventSelfRestart()
        try await testAppServerBackendDoesNotAddStructuredMentionsToTurnInput()
        try await testAppServerBackendRejectsNonFinalAgentMessageAsReply()
        try await testAppServerBackendForwardsDynamicToolRequests()
        try await testAppServerBackendReturnsDynamicToolFailureWhenMcpCallStalls()
        try await testAppServerBackendRejectsUnsupportedDynamicToolNamespace()
        try await testAppServerBackendHandlesMalformedDynamicToolRequest()
        try await testAppServerBackendNormalizesOddDynamicToolResponses()
        try await testAppServerBackendResolvesInteractiveCallbacksWithResponder()
        try await testAppServerBackendBlocksUserInputAndElicitationRequests()
        try await testAppServerBackendDeniesApprovalRequestsWithoutHanging()
        try await testAppServerBackendFailsUnsupportedServerRequestsVisibly()
        try await testBridgeDefaultBackendInteractiveCallbackEndToEnd()
        try await testAppServerBackendNamesNewThreadFromPrompt()
        try await testAppServerBackendResumesThreadAndIgnoresMalformedNotifications()
        try await testAppServerBackendErrorNotificationThrowsBridgeFailure()
        try testCodexProgressSummaryHandlesAppServerNotifications()
        try testCodexProgressSummaryUsesCommentaryText()
    }

    private static func turn(status: String, user: String, answer: String) -> [String: Any] {
        [
            "status": status,
            "updatedAt": "2026-05-09T00:00:00.000Z",
            "items": [
                ["type": "userMessage", "content": user],
                ["type": "agentMessage", "phase": "final_answer", "text": answer]
            ]
        ]
    }

    private static func expectInt32(_ value: String) throws -> Int32 {
        guard let parsed = Int32(value) else {
            throw TestFailure(description: "Expected Int32 value, got \(value)")
        }
        return parsed
    }

    private static func expectEventuallyProcessExits(pid: Int32, timeoutSeconds: Double, _ message: String) throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !processIsRunningForTest(pid) { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw TestFailure(description: message)
    }

    private static func processIsRunningForTest(_ pid: Int32) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/kill")
        process.arguments = ["-0", "\(pid)"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func testAppServerClientCapabilityInventory() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"userAgent":"codex-test","codexHome":"/tmp/.codex","platformFamily":"unix","platformOs":"macos"}}"#,
            #"{"id":2,"result":{"data":[{"cwd":"/tmp/project","skills":[{"name":"browser-use:browser","description":"Browser automation","path":"/skills/browser/SKILL.md","enabled":true},{"name":"disabled-skill","enabled":false}],"errors":[]}]}}"#,
            #"{"id":3,"result":{"marketplaces":[{"marketplaceName":"openai-bundled","summary":{"displayName":"OpenAI Bundled"},"skills":[{}],"apps":[{}],"mcpServers":["node_repl"]}],"marketplaceLoadErrors":[],"featuredPluginIds":[]}}"#,
            #"{"id":4,"result":{"data":[{"id":"connector_1","name":"Notion","description":"Create docs","isAccessible":true,"isEnabled":true,"pluginDisplayNames":["Notion"],"labels":{"consequential":"true"}}],"nextCursor":null}}"#,
            #"{"id":5,"result":{"data":[{"name":"node_repl","tools":{"js":{"name":"js","inputSchema":{}}},"resources":[],"resourceTemplates":[],"authStatus":"ready"}],"nextCursor":null}}"#
        ])
        let client = CodexAppServerClient(timeoutMs: 1_000) { fake }
        let inventory = try await client.capabilityInventory(cwd: "/tmp/project", forceReload: true)

        try expect(fake.sentMethods == ["initialize", "initialized", "skills/list", "plugin/list", "app/list", "mcpServerStatus/list"], "capability inventory calls app-server list methods")
        try expect(inventory.skills.map(\.name) == ["browser-use:browser", "disabled-skill"], "inventory parses skills")
        try expect(inventory.enabledSkillCount == 1, "inventory counts enabled skills")
        try expect(inventory.plugins.first?.displayName == "OpenAI Bundled", "inventory parses plugins")
        try expect(inventory.apps.first?.name == "Notion", "inventory parses apps")
        try expect(inventory.apps.first?.labels["consequential"] == "true", "inventory preserves app labels")
        try expect(inventory.mcpServers.first?.toolCount == 1, "inventory parses MCP tools")
    }

    private static func testThreadHistoryFormattingSummarizesLastThreeTurns() throws {
        let result: [String: Any] = [
            "thread": [
                "id": "thread-1",
                "turns": [
                    turn(status: "completed", user: "one", answer: "first"),
                    turn(status: "completed", user: "two", answer: "second"),
                    turn(status: "failed", user: "three", answer: "third"),
                    turn(status: "running", user: "four", answer: "fourth")
                ]
            ]
        ]
        let history = codexThreadHistory(from: result, fallbackThreadId: "fallback")
        try expect(history.threadId == "thread-1", "history thread id")
        try expect(history.turns.map(\.userPreview) == ["two", "three", "four"], "history keeps last three turns")
        let text = formatCodexThreadHistory(history)
        try expect(text.contains("codex://threads/thread-1"), "history includes deep link")
        try expect(text.contains("1. completed"), "history includes first displayed status")
        try expect(text.contains("3. running"), "history includes last displayed status")
    }

    private static func testEmptyHistoryHasClearDegradedMessage() throws {
        let history = codexThreadHistory(from: ["thread": ["id": "thread-empty", "turns": []]], fallbackThreadId: "fallback")
        try expect(formatCodexThreadHistory(history) == "Codex thread thread-empty has no loaded turns yet.\nCodex thread link: codex://threads/thread-empty", "empty history message")
    }

    private static func testAutomationDirectiveStripping() throws {
        let text = """
        Morning Digest
        Bring an umbrella.
        ::inbox-item{title="Morning digest" summary="Review highlights"}
        """
        try expect(sanitizedAutomationMessage(text) == "Morning Digest\nBring an umbrella.", "automation forwarding strips Codex-only directives")

        let heartbeatText = """
        Morning Digest
        Bring an umbrella.

        <heartbeat>
          <automation_id>morning-news-and-weather-digest</automation_id>
          <decision>NOTIFY</decision>
          <message>Morning digest delivered.</message>
        </heartbeat>
        """
        try expect(
            sanitizedAutomationMessage(heartbeatText) == "Morning Digest\nBring an umbrella.",
            "automation forwarding strips a terminal heartbeat control envelope"
        )
    }

    private static func testSmsUrlRecipientNormalizesPhoneNumbers() throws {
        try expect(smsURLRecipient("+1-520-609-9095") == "+15206099095", "sms URL phone recipient strips separators")
        try expect(smsURLRecipient("520 609 9095") == "5206099095", "sms URL phone recipient preserves bare number")
        try expect(smsURLRecipient("person@example.com") == "person@example.com", "sms URL recipient preserves emails")
    }

    private static func testAppServerClientThreadReadSuccessAndCleanup() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"method":"turn/started","params":{"turnId":"turn-1"}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-1","turns":[{"status":"completed","updatedAt":"2026-05-09T00:00:00.000Z","items":[{"type":"userMessage","content":"hello"},{"type":"agentMessage","phase":"final_answer","text":"hi"}]}]}}}"#
        ])
        let history = try await CodexAppServerClient(timeoutMs: 500) { fake }.threadRead(threadId: "thread-1")
        try expect(history.turns.first?.userPreview == "hello", "app-server user preview")
        try expect(history.turns.first?.answerPreview == "hi", "app-server answer preview")
        try expect(fake.sentMethods == ["initialize", "initialized", "thread/read"], "app-server request sequence")
        try expect(fake.closed, "app-server connection closes after success")
    }

    private static func testAppServerClientRpcErrorAndCleanup() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"error":{"message":"missing thread"}}"#
        ])
        do {
            _ = try await CodexAppServerClient(timeoutMs: 500) { fake }.threadRead(threadId: "missing")
            throw TestFailure(description: "Expected threadRead to throw")
        } catch let error as CodexAppServerError {
            try expect(error == .rpcError("missing thread"), "app-server rpc error")
            try expect(fake.closed, "app-server connection closes after rpc error")
        }
    }

    private static func testAppServerClientInvalidResultAndTimeout() async throws {
        let invalid = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":"not an object"}"#
        ])
        do {
            _ = try await CodexAppServerClient(timeoutMs: 500) { invalid }.threadRead(threadId: "thread")
            throw TestFailure(description: "Expected invalid result")
        } catch let error as CodexAppServerError {
            try expect(error == .invalidResponse("Codex app-server response 2 did not include an object result."), "invalid app-server result")
        }

        let timedOut = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#
        ], diagnostics: "stderr detail")
        do {
            _ = try await CodexAppServerClient(timeoutMs: 100) { timedOut }.threadRead(threadId: "thread")
            throw TestFailure(description: "Expected timeout")
        } catch let error as CodexAppServerError {
            try expect(error == .timedOut("Timed out waiting for Codex app-server response 2: stderr detail"), "app-server timeout")
        }
    }

    private static func testAppServerTimeoutTerminatesChildProcesses() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let script = paths.tmpDir.appendingPathComponent("fake-app-server-with-child.sh")
        let childPidFile = paths.tmpDir.appendingPathComponent("child.pid")
        let scriptText = """
        #!/bin/sh
        /bin/sleep 60 &
        echo "$!" > "\(childPidFile.path)"
        while IFS= read -r line; do
          case "$line" in
            *'"id":1'*)
              printf '%s\\n' '{"id":1,"result":{"ok":true}}'
              ;;
            *'"thread/start"'*)
              /bin/sleep 60
              ;;
          esac
        done
        """
        try scriptText.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        var config = defaultBridgeConfig(paths: paths, codexCommand: script.path)
        config.timeoutMs = 500
        do {
            _ = try await CodexAppServerBackend(config: config, paths: paths).invoke(
                PromptRequest(promptText: "timeout", attachments: []),
                sessionId: nil,
                onEvent: nil
            )
            throw TestFailure(description: "Expected app-server timeout")
        } catch let error as CodexBackendFailure {
            try expect(error.timedOut, "app-server timeout is reported")
        }
        let childPidText = try String(contentsOf: childPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let childPid = try expectInt32(childPidText)
        try expectEventuallyProcessExits(pid: childPid, timeoutSeconds: 3, "app-server timeout closes process tree")
    }

    private static func testAppServerBackendStartsThreadAndReturnsFinalAnswer() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-new","path":"/tmp/thread.jsonl"}}}"#,
            #"{"method":"thread/started","params":{"thread":{"id":"thread-new","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-new"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread-new","turn":{"id":"turn-new"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-new","turnId":"turn-new","item":{"type":"agentMessage","id":"item-note","status":"completed","text":"old note mentioning Apple event error -1743"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-new","turnId":"turn-new","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"hello from app server"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-new","turn":{"id":"turn-new","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }
        let eventCollector = SynchronizedCollector<CodexStreamEvent>()
        let response = try await backend.invoke(PromptRequest(promptText: "hello", attachments: []), sessionId: nil) { event in
            eventCollector.append(event)
        }
        let events = eventCollector.snapshot()
        try expect(response.text == "hello from app server", "app-server backend final answer")
        try expect(response.sessionId == "thread-new", "app-server backend returns thread id")
        try expect(fake.sentMethods == ["initialize", "initialized", "thread/start", "turn/start"], "app-server start request sequence")
        try expect(events.contains(.processStarted(4242)), "app-server process started event")
        try expect(events.contains(.sessionStarted("thread-new")), "app-server session event")
        try expect(events.contains(.turnStarted("turn-new")), "app-server turn event")
        try expect(!events.contains { event in
            if case .blocker = event { return true }
            return false
        }, "completed app-server items do not become permission blockers")
        try expect(fake.closed, "app-server backend closes connection")
    }

    private static func testAppServerBackendUsesDefaultSandboxForAutomationRequests() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-automation","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-automation"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-automation","turnId":"turn-automation","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"I would use the Codex automation tool if available."}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-automation","turn":{"id":"turn-automation","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }

        _ = try await backend.invoke(PromptRequest(promptText: "Create an automation to send me a daily digest every morning.", attachments: []), sessionId: nil, onEvent: nil)

        let turnStart = fake.sentMessages.first { $0["method"] as? String == "turn/start" }
        let params = turnStart?["params"] as? [String: Any]
        let sandboxPolicy = params?["sandboxPolicy"] as? [String: Any]
        try expect(sandboxPolicy?["type"] as? String == "dangerFullAccess", "automation requests use the normal app-server sandbox")
    }

    private static func testAppServerBackendKeepsDeveloperInstructionsTransportOnly() async throws {
        let paths = testPaths()
        try writeCapabilityCacheWithInventory(paths: paths)
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-inventory","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-inventory"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-inventory","turnId":"turn-inventory","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"Done."}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-inventory","turn":{"id":"turn-inventory","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: paths) { fake }

        _ = try await backend.invoke(PromptRequest(promptText: "Use @Chrome to inspect the current tab.", attachments: []), sessionId: nil, onEvent: nil)

        let threadStart = fake.sentMessages.first { $0["method"] as? String == "thread/start" }
        let params = threadStart?["params"] as? [String: Any]
        let instructions = params?["developerInstructions"] as? String ?? ""
        try expect(instructions.contains("Return plain text only"), "developer instructions include transport plain-text contract")
        try expect(instructions.contains("BRIDGE_ATTACH:"), "developer instructions include attachment transport contract")
        try expect(!instructions.contains("Current Codex capability inventory from app-server cache"), "developer instructions do not include cached capability inventory")
        try expect(!instructions.contains("Browser"), "developer instructions do not include accessible app inventory")
        try expect(!instructions.contains("chrome:Chrome"), "developer instructions do not include enabled skill inventory")
        try expect(!instructions.contains("Invocation status:"), "developer instructions do not include invocation status")
    }

    private static func testAppServerBackendDeveloperInstructionsPreventSelfRestart() async throws {
        let paths = testPaths()
        try writeCapabilityCacheWithInventory(paths: paths)
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-restart","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-restart"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-restart","turnId":"turn-restart","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"Done."}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-restart","turn":{"id":"turn-restart","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: paths) { fake }

        _ = try await backend.invoke(PromptRequest(promptText: "Rebuild and restart the bridge helper.", attachments: []), sessionId: nil, onEvent: nil)

        let threadStart = fake.sentMessages.first { $0["method"] as? String == "thread/start" }
        let params = threadStart?["params"] as? [String: Any]
        let instructions = params?["developerInstructions"] as? String ?? ""
        try expect(instructions.contains("Do not stop, restart, kickstart, bootout, unload, reinstall, or replace the Messages bridge helper"), "developer instructions forbid self-restarting helper")
        try expect(instructions.contains("codexmsgctl-swift start"), "developer instructions call out codexmsgctl-swift start as unsafe from Messages bridge turns")
        try expect(instructions.contains("BRIDGE_PROGRESS:"), "developer instructions tell Codex how to surface visible progress")
    }

    private static func testAppServerBackendDoesNotAddStructuredMentionsToTurnInput() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-mentions","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-mentions"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-mentions","turnId":"turn-mentions","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"mentions received"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-mentions","turn":{"id":"turn-mentions","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }

        _ = try await backend.invoke(
            PromptRequest(promptText: "Use [@Computer Use](plugin://computer-use@openai-bundled), then @Chrome.", attachments: []),
            sessionId: nil,
            onEvent: nil
        )

        let turnStart = fake.sentMessages.first { $0["method"] as? String == "turn/start" }
        let params = turnStart?["params"] as? [String: Any]
        let input = params?["input"] as? [[String: Any]] ?? []
        try expect(input.first?["type"] as? String == "text", "turn input preserves original text first")
        try expect(input.first?["text"] as? String == "Use [@Computer Use](plugin://computer-use@openai-bundled), then @Chrome.", "turn input does not rewrite visible prompt text")
        let mentions = input.filter { $0["type"] as? String == "mention" }
        try expect(mentions.isEmpty, "turn input does not include structured mention metadata")
    }

    private static func testAppServerBackendRejectsNonFinalAgentMessageAsReply() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-no-final","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-no-final"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-no-final","turnId":"turn-no-final","item":{"type":"agentMessage","id":"item-summary","status":"completed","text":"Summary from source + live runtime check: internal sub-agent summary"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-no-final","turn":{"id":"turn-no-final","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }

        do {
            _ = try await backend.invoke(PromptRequest(promptText: "create an automation", attachments: []), sessionId: nil, onEvent: nil)
            throw TestFailure(description: "Expected app-server backend to reject missing final answer")
        } catch let error as CodexBackendFailure {
            try expect(error.message == "Codex app-server completed without a final reply.", "missing final answer produces bridge failure")
            try expect(!error.message.contains("Summary from source"), "non-final agent summary is not returned as failure message")
            try expect(fake.closed, "app-server backend closes connection after missing final answer")
        }
    }

    private static func testAppServerBackendForwardsDynamicToolRequests() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-tool","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-tool"}}}"#,
            #"{"id":99,"method":"item/tool/call","params":{"threadId":"thread-tool","turnId":"turn-tool","callId":"call-1","namespace":"mcp__node_repl__","tool":"js","arguments":{"code":"nodeRepl.write('ok')"}}}"#,
            #"{"id":4,"result":{"content":[{"type":"text","text":"ok from node"}],"isError":false}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-tool","turnId":"turn-tool","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"tool done"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-tool","turn":{"id":"turn-tool","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }

        let response = try await backend.invoke(PromptRequest(promptText: "Use @Chrome to run the same node_repl path native Codex uses.", attachments: []), sessionId: nil, onEvent: nil)

        try expect(response.text == "tool done", "dynamic tool forwarding still allows final answer")
        try expect(fake.sentMethods.contains("mcpServer/tool/call"), "dynamic tool request is forwarded to MCP app-server method")
        let mcpRequest = fake.sentMessages.first { $0["method"] as? String == "mcpServer/tool/call" }
        let mcpParams = mcpRequest?["params"] as? [String: Any]
        try expect(mcpParams?["threadId"] as? String == "thread-tool", "forwarded MCP request keeps thread id")
        try expect(mcpParams?["server"] as? String == "node_repl", "Chrome/node_repl namespace maps to node_repl MCP server")
        try expect(mcpParams?["tool"] as? String == "js", "forwarded MCP request keeps tool name")
        let arguments = mcpParams?["arguments"] as? [String: Any]
        try expect(arguments?["code"] as? String == "nodeRepl.write('ok')", "forwarded MCP request keeps tool arguments")
        let toolReply = fake.sentMessages.first { ($0["id"] as? Int) == 99 }
        let result = toolReply?["result"] as? [String: Any]
        try expect(result?["success"] as? Bool == true, "dynamic tool response reports success")
        let contentItems = result?["contentItems"] as? [[String: Any]] ?? []
        try expect(contentItems.contains { $0["type"] as? String == "inputText" && $0["text"] as? String == "ok from node" }, "dynamic tool response converts MCP text content")
    }

    private static func testAppServerBackendReturnsDynamicToolFailureWhenMcpCallStalls() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-tool","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-tool"}}}"#,
            #"{"id":93,"method":"item/tool/call","params":{"threadId":"thread-tool","turnId":"turn-tool","callId":"call-stalled","namespace":"mcp__node_repl__","tool":"js","arguments":{"code":"while(true){}"}}}"#
        ], diagnostics: "mcp call stalled", stallWhenEmpty: true)
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 120
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }

        do {
            _ = try await backend.invoke(PromptRequest(promptText: "Use a dynamic MCP tool that stalls.", attachments: []), sessionId: nil, onEvent: nil)
            throw TestFailure(description: "Expected stalled dynamic tool turn to time out")
        } catch let error as CodexBackendFailure {
            try expect(error.timedOut, "stalled dynamic tool turn reports timeout")
        }

        try expect(fake.sentMethods.contains("mcpServer/tool/call"), "stalled dynamic tool is still forwarded to MCP")
        let toolReply = fake.sentMessages.first { ($0["id"] as? Int) == 93 }
        let result = toolReply?["result"] as? [String: Any]
        let contentItems = result?["contentItems"] as? [[String: Any]] ?? []
        let replyText = contentItems.compactMap { $0["text"] as? String }.joined(separator: "\n")
        try expect(result?["success"] as? Bool == false, "stalled dynamic tool response reports failure")
        try expect(replyText.contains("failed through app-server MCP forwarding"), "stalled dynamic tool response names forwarding failure")
        try expect(replyText.contains("Timed out waiting for Codex app-server response 4"), "stalled dynamic tool response includes timed-out MCP response id")
        try expect(fake.closed, "stalled dynamic tool closes app-server connection")
    }

    private static func testAppServerBackendRejectsUnsupportedDynamicToolNamespace() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-tool","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-tool"}}}"#,
            #"{"id":90,"method":"item/tool/call","params":{"threadId":"thread-tool","turnId":"turn-tool","callId":"call-unsupported","namespace":"plugin://chrome","tool":"current_tab","arguments":{}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-tool","turnId":"turn-tool","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"unsupported namespace handled"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-tool","turn":{"id":"turn-tool","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }

        let response = try await backend.invoke(PromptRequest(promptText: "Use a non-MCP dynamic tool.", attachments: []), sessionId: nil, onEvent: nil)

        try expect(response.text == "unsupported namespace handled", "unsupported dynamic namespace still allows final answer")
        try expect(!fake.sentMethods.contains("mcpServer/tool/call"), "unsupported dynamic namespace is not forwarded to MCP")
        let toolReply = fake.sentMessages.first { ($0["id"] as? Int) == 90 }
        let result = toolReply?["result"] as? [String: Any]
        let contentItems = result?["contentItems"] as? [[String: Any]] ?? []
        try expect(result?["success"] as? Bool == false, "unsupported dynamic namespace reports failure")
        try expect(contentItems.contains { ($0["text"] as? String)?.contains("only execute MCP-backed dynamic tools") == true }, "unsupported dynamic namespace explains bridge boundary")
    }

    private static func testAppServerBackendHandlesMalformedDynamicToolRequest() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-tool","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-tool"}}}"#,
            #"{"id":91,"method":"item/tool/call","params":{"threadId":"thread-tool","namespace":"mcp__node_repl__","arguments":{}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-tool","turnId":"turn-tool","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"malformed tool handled"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-tool","turn":{"id":"turn-tool","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }

        let response = try await backend.invoke(PromptRequest(promptText: "Use a malformed dynamic tool.", attachments: []), sessionId: nil, onEvent: nil)

        try expect(response.text == "malformed tool handled", "malformed dynamic tool still allows final answer")
        try expect(!fake.sentMethods.contains("mcpServer/tool/call"), "malformed dynamic tool is not forwarded to MCP")
        let toolReply = fake.sentMessages.first { ($0["id"] as? Int) == 91 }
        let result = toolReply?["result"] as? [String: Any]
        let contentItems = result?["contentItems"] as? [[String: Any]] ?? []
        try expect(result?["success"] as? Bool == false, "malformed dynamic tool reports failure")
        try expect(contentItems.contains { ($0["text"] as? String)?.contains("missing required thread/tool fields") == true }, "malformed dynamic tool explains missing fields")
    }

    private static func testAppServerBackendNormalizesOddDynamicToolResponses() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-tool","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-tool"}}}"#,
            #"{"id":92,"method":"item/tool/call","params":{"threadId":"thread-tool","turnId":"turn-tool","callId":"call-odd","namespace":"mcp__node_repl__","tool":"js","arguments":{"code":"odd()"}}}"#,
            #"{"id":4,"result":{"content":[{"type":"image","url":"file:///tmp/tool.png"},{"type":"json","payload":{"ok":true}},17],"isError":true}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-tool","turnId":"turn-tool","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"odd tool handled"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-tool","turn":{"id":"turn-tool","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }

        let response = try await backend.invoke(PromptRequest(promptText: "Use an odd dynamic tool.", attachments: []), sessionId: nil, onEvent: nil)

        try expect(response.text == "odd tool handled", "odd dynamic tool response still allows final answer")
        let toolReply = fake.sentMessages.first { ($0["id"] as? Int) == 92 }
        let result = toolReply?["result"] as? [String: Any]
        let contentItems = result?["contentItems"] as? [[String: Any]] ?? []
        try expect(result?["success"] as? Bool == false, "MCP isError maps to unsuccessful dynamic response")
        try expect(contentItems.contains { $0["type"] as? String == "inputImage" && $0["imageUrl"] as? String == "file:///tmp/tool.png" }, "dynamic tool response preserves image content")
        try expect(contentItems.contains { ($0["text"] as? String)?.contains("payload") == true }, "dynamic tool response stringifies unknown object content")
        try expect(contentItems.contains { $0["type"] as? String == "inputText" && $0["text"] as? String == "17" }, "dynamic tool response stringifies primitive content")
    }

    private static func testAppServerBackendResolvesInteractiveCallbacksWithResponder() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-prompts","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-prompts"}}}"#,
            #"{"id":70,"method":"item/tool/requestUserInput","params":{"threadId":"thread-prompts","turnId":"turn-prompts","itemId":"item-input","questions":[{"id":"choice","header":"Pick","question":"Choose one","isOther":false,"isSecret":false,"options":[{"label":"A","description":"first"},{"label":"B","description":"second"}]}]}}"#,
            #"{"id":71,"method":"mcpServer/elicitation/request","params":{"threadId":"thread-prompts","turnId":null,"serverName":"codex_apps","mode":"form","message":"Need confirmation","requestedSchema":{"type":"object","properties":{"confirmed":{"type":"boolean"}}}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-prompts","turnId":"turn-prompts","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"prompt callbacks resolved"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-prompts","turn":{"id":"turn-prompts","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let callbackMethods = SynchronizedCollector<String>()
        let backend = CodexAppServerBackend(
            config: config,
            paths: testPaths(),
            interactiveCallbackResponder: { method, _, _ in
                callbackMethods.append(method)
                if method == "item/tool/requestUserInput" {
                    return ["result": ["answers": ["choice": ["answers": ["B"]]]]]
                }
                return ["result": ["action": "accept", "content": ["confirmed": true], "_meta": NSNull()]]
            },
            makeConnection: { fake }
        )

        let response = try await backend.invoke(PromptRequest(promptText: "Exercise structured prompt callbacks.", attachments: []), sessionId: nil, onEvent: nil)

        try expect(response.text == "prompt callbacks resolved", "interactive callbacks still allow final answer")
        try expect(callbackMethods.snapshot() == ["item/tool/requestUserInput", "mcpServer/elicitation/request"], "interactive callback responder sees both methods")
        let inputReply = fake.sentMessages.first { ($0["id"] as? Int) == 70 }
        let inputResult = inputReply?["result"] as? [String: Any]
        let answers = inputResult?["answers"] as? [String: Any]
        try expect(answers?["choice"] != nil, "requestUserInput sends responder answers")
        let elicitationReply = fake.sentMessages.first { ($0["id"] as? Int) == 71 }
        let elicitationResult = elicitationReply?["result"] as? [String: Any]
        try expect(elicitationResult?["action"] as? String == "accept", "elicitation sends responder result")
    }

    private static func testAppServerBackendBlocksUserInputAndElicitationRequests() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-prompts","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-prompts"}}}"#,
            #"{"id":70,"method":"item/tool/requestUserInput","params":{"threadId":"thread-prompts","turnId":"turn-prompts","itemId":"item-input","prompt":"Choose one"}}"#,
            #"{"id":71,"method":"mcpServer/elicitation/request","params":{"threadId":"thread-prompts","server":"codex_apps","request":{"message":"Need confirmation"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-prompts","turnId":"turn-prompts","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"prompt callbacks resolved"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-prompts","turn":{"id":"turn-prompts","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }
        let eventCollector = SynchronizedCollector<CodexStreamEvent>()

        do {
            _ = try await backend.invoke(PromptRequest(promptText: "Exercise structured prompt callbacks.", attachments: []), sessionId: nil) { event in
                eventCollector.append(event)
            }
            throw TestFailure(description: "Expected app-server prompt callbacks to block the bridge")
        } catch let error as CodexBackendFailure {
            try expect(error.message.contains("requires interactive user input that the Messages bridge cannot answer"), "requestUserInput produces explicit bridge failure")
        }
        let inputReply = fake.sentMessages.first { ($0["id"] as? Int) == 70 }
        let inputError = inputReply?["error"] as? [String: Any]
        try expect((inputError?["message"] as? String)?.contains("requires interactive user input") == true, "requestUserInput replies with explicit JSON-RPC error")
        try expect(!fake.sentMessages.contains { ($0["id"] as? Int) == 71 }, "bridge stops before silently cancelling elicitation")
        let blockers = eventCollector.snapshot().filter { event in
            if case .blocker = event { return true }
            return false
        }
        try expect(blockers.count == 1, "requestUserInput emits a visible blocker event")
    }

    private static func testAppServerBackendDeniesApprovalRequestsWithoutHanging() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-approval","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-approval"}}}"#,
            #"{"id":80,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-approval","turnId":"turn-approval","command":"curl example.com"}}"#,
            #"{"id":81,"method":"execCommandApproval","params":{"command":["curl","example.com"]}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-approval","turnId":"turn-approval","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"approval requests handled"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-approval","turn":{"id":"turn-approval","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }

        let response = try await backend.invoke(PromptRequest(promptText: "Exercise approval requests.", attachments: []), sessionId: nil, onEvent: nil)

        try expect(response.text == "approval requests handled", "approval requests do not hang the app-server turn")
        let commandReply = fake.sentMessages.first { ($0["id"] as? Int) == 80 }
        let commandResult = commandReply?["result"] as? [String: Any]
        try expect(commandResult?["decision"] as? String == "decline", "new command approval requests are declined explicitly")
        let legacyReply = fake.sentMessages.first { ($0["id"] as? Int) == 81 }
        let legacyResult = legacyReply?["result"] as? [String: Any]
        try expect(legacyResult?["decision"] as? String == "denied", "legacy command approval requests are denied explicitly")
    }

    private static func testAppServerBackendFailsUnsupportedServerRequestsVisibly() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-unsupported","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-unsupported"}}}"#,
            #"{"id":82,"method":"attestation/generate","params":{"threadId":"thread-unsupported","turnId":"turn-unsupported"}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-unsupported","turnId":"turn-unsupported","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"should not be accepted silently"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-unsupported","turn":{"id":"turn-unsupported","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }
        let eventCollector = SynchronizedCollector<CodexStreamEvent>()

        do {
            _ = try await backend.invoke(PromptRequest(promptText: "Exercise unsupported server request.", attachments: []), sessionId: nil) { event in
                eventCollector.append(event)
            }
            throw TestFailure(description: "Expected unsupported server request to fail visibly")
        } catch let error as CodexBackendFailure {
            try expect(error.message.contains("client attestation"), "unsupported server request explains the missing client capability")
        }
        let unsupportedReply = fake.sentMessages.first { ($0["id"] as? Int) == 82 }
        let unsupportedError = unsupportedReply?["error"] as? [String: Any]
        try expect((unsupportedError?["message"] as? String)?.contains("client attestation") == true, "unsupported server request receives JSON-RPC error")
        let blockers = eventCollector.snapshot().filter { event in
            if case .blocker = event { return true }
            return false
        }
        try expect(blockers.count == 1, "unsupported server request emits a visible blocker")
    }

    private static func testBridgeDefaultBackendInteractiveCallbackEndToEnd() async throws {
        let paths = testPaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.batchWindowMs = 1
        config.timeoutMs = 5_000
        try stores.config.save(config)
        let source = QueueMessageSource(messages: [
            MessageItem(rowId: 1, guid: "guid-start-callback", text: "Trigger the callback test.", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:00.000Z", attachments: [])
        ])
        let sink = CapturingReplySink()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in FakeProgressCodexBackend(events: [], response: "should not run") },
            makeDefaultCodex: { _, responder in ResponderCodexBackend(responder: responder) },
            useDefaultCodexBackend: true,
            now: Date.init
        )

        try await service.initialize()
        try await service.tick()
        let callbackPromptReplies = try await waitForReplies(sink, count: 1)
        try expect(callbackPromptReplies.first?.text.contains("Codex needs your input to continue:") == true, "default backend sends callback prompt")
        try expect(callbackPromptReplies.first?.text.contains("Choose a test answer") == true, "callback prompt includes app-server question")

        source.append(MessageItem(rowId: 2, guid: "guid-answer-callback", text: "blue", handleId: "+1", service: "iMessage", receivedAt: "2026-01-01T00:00:01.000Z", attachments: []))
        try await service.tick()
        let replies = try await waitForReplies(sink, count: 3)
        try expect(replies.contains { $0.text == "Got it. I captured that reply for the pending Codex prompt." }, "callback answer is acknowledged")
        try expect(replies.contains { $0.text == "Callback completed with blue." }, "original Codex turn resumes and sends final answer")
        let state = try await waitForState(stores, timeout: 3) { state in
            state.pendingInteractiveCallback == nil && noThreadHasActiveJob(state)
        }
        try expect(state.pendingInteractiveCallback == nil, "completed callback clears pending callback state")
        try expect(noThreadHasActiveJob(state), "completed callback turn clears active job")
        try expect(state.threads?.contains { $0.codexThreadId == "thread-callback" } == true, "callback turn preserves Codex thread id even when its historical receipt-time slice recloses")
    }

    private static func testAppServerBackendNamesNewThreadFromPrompt() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-new","path":"/tmp/thread.jsonl"}}}"#,
            #"{"id":3,"result":{"ok":true}}"#,
            #"{"id":4,"result":{"turn":{"id":"turn-new"}}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-new","turnId":"turn-new","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"named"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-new","turn":{"id":"turn-new","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }
        let request = PromptRequest(
            promptText: "These Apple Messages arrived within one short window.\n\nMessage 1:\nCan you make the bridge title threads more clearly?",
            attachments: [],
            threadName: "Can you make the bridge title threads more clearly?"
        )

        _ = try await backend.invoke(request, sessionId: nil, onEvent: nil)

        try expect(fake.sentMethods == ["initialize", "initialized", "thread/start", "thread/name/set", "turn/start"], "new app-server thread is named before turn start")
        let nameRequest = fake.sentMessages.first { $0["method"] as? String == "thread/name/set" }
        let params = nameRequest?["params"] as? [String: Any]
        try expect(params?["threadId"] as? String == "thread-new", "thread name request targets new thread")
        try expect(params?["name"] as? String == "Can you make the bridge title threads more clearly?", "thread name comes from message text")
    }

    private static func testAppServerBackendResumesThreadAndIgnoresMalformedNotifications() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            "not json",
            #"{"id":2,"result":{"thread":{"id":"thread-existing"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-resumed"}}}"#,
            #"{"method":"unknown/event","params":{"ignored":true}}"#,
            #"{"method":"item/agentMessage/delta","params":{"threadId":"thread-existing","turnId":"turn-resumed","itemId":"item-1","delta":"resumed "}}"#,
            #"{"method":"item/agentMessage/delta","params":{"threadId":"thread-existing","turnId":"turn-resumed","itemId":"item-1","delta":"answer"}}"#,
            #"{"method":"item/completed","params":{"threadId":"thread-existing","turnId":"turn-resumed","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"resumed answer"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-existing","turn":{"id":"turn-resumed","status":"completed","error":null}}}"#
        ])
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }
        let response = try await backend.invoke(PromptRequest(promptText: "resume", attachments: []), sessionId: "thread-existing", onEvent: nil)
        try expect(response.text == "resumed answer", "app-server resume final answer")
        try expect(response.sessionId == "thread-existing", "app-server resume keeps thread id")
        try expect(fake.sentMethods == ["initialize", "initialized", "thread/resume", "turn/start"], "app-server resume request sequence")
    }

    private static func testAppServerBackendErrorNotificationThrowsBridgeFailure() async throws {
        let fake = FakeCodexAppServerConnection(lines: [
            #"{"id":1,"result":{"ok":true}}"#,
            #"{"id":2,"result":{"thread":{"id":"thread-error"}}}"#,
            #"{"id":3,"result":{"turn":{"id":"turn-error"}}}"#,
            #"{"method":"error","params":{"threadId":"thread-error","turnId":"turn-error","error":{"message":"boom"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread-error","turn":{"id":"turn-error","status":"completed","error":null}}}"#
        ], diagnostics: "stderr details")
        var config = defaultBridgeConfig(paths: testPaths(), codexCommand: "/bin/echo")
        config.timeoutMs = 1_000
        let backend = CodexAppServerBackend(config: config, paths: testPaths()) { fake }
        do {
            _ = try await backend.invoke(PromptRequest(promptText: "fail", attachments: []), sessionId: nil, onEvent: nil)
            throw TestFailure(description: "Expected app-server backend failure")
        } catch let error as CodexBackendFailure {
            try expect(error.message.contains("boom"), "app-server error notification text")
            try expect(error.stderr == "stderr details", "app-server error diagnostics")
        }
    }

    private static func testCodexProgressSummaryHandlesAppServerNotifications() throws {
        try expect(codexProgressSummary(from: ["method": "turn/started", "params": ["turnId": "turn-1"]]) == "Codex turn started.", "turn started summary")
        try expect(codexProgressSummary(from: ["method": "item/started", "params": ["item": ["type": "mcp_tool_call", "tool": "computer-use"]]]) == "Started computer-use", "tool started summary")
        let summary = codexProgressSummary(from: [
            "method": "item/completed",
            "params": ["item": ["type": "command_execution", "command": "swift test", "status": "completed"]]
        ])
        try expect(summary == "Completed swift test (completed)", "app-server progress formatter emits command completion")
    }

    private static func testCodexProgressSummaryUsesCommentaryText() throws {
        let summary = codexProgressSummary(from: [
            "method": "item/completed",
            "params": [
                "item": [
                    "type": "agentMessage",
                    "phase": "commentary",
                    "text": "Verified the wrapper fix in source; rebuilding the helper next."
                ]
            ]
        ])
        try expect(summary == "Verified the wrapper fix in source; rebuilding the helper next.", "commentary agent messages become visible progress summaries")
    }

}
}
