import BridgeCore
import Foundation

func runAppServerRobustnessTests() async throws {
    try testTerminateProcessTreeKillsSurvivorsAfterGrace()
    try testTerminateProcessTreeSkipsKillWhenProcessesExitInGrace()
    try testLineChunkBufferSplitsChunkedOutput()
    try testAppServerRequestTimeoutGuardsAgainstLateFiring()
    try await testAppServerRequestTimeoutScheduling()
    try await testCompletedRequestDoesNotDoubleCloseConnection()
    try testTurnCollectorBoundsAndClearsDeltaBuffers()
    try testTurnCollectorAssemblesFinalAnswerFromDeltas()
    try testAppServerMethodTyping()
    try testApprovalDeclinesCarryReason()
    try testInteractiveCallbackErrorsIncludeMethodName()
    try testInteractiveCallbackSlotRejectsSecondJob()
    try testInteractiveCallbackBusyDeclineShape()
    try testAppServerParamsReflectConfiguredPolicies()
    try testDefaultAppServerParamsRemainByteIdentical()
    try testInitializeParamsUseBridgeVersion()
    try testAppServerRequestTimeoutMsRespectsConfig()
    try testPromptRequestThreadNamePolicyDefaultsToLegacyBehavior()
    try await testAppServerEnforcedThreadNameAppliesBeforeAndAfterFirstTurn()
    try await testAppServerEnforcedThreadNameAppliesOnResume()
    try await testAppServerThreadNameErrorsAreNonFatalAndDiagnosed()
}

// MARK: - Item 1: SIGKILL fallback

func testTerminateProcessTreeKillsSurvivorsAfterGrace() throws {
    let fake = FakeProcessCleanupRunner(childrenByPid: [100: [200]], stubbornPids: [200])
    var now = Date(timeIntervalSince1970: 1_000)
    let result = terminateProcessTree(
        rootPid: 100,
        runner: fake,
        graceSeconds: 5,
        killPollIntervalSeconds: 1,
        sleeper: { now.addTimeInterval($0) },
        clock: { now }
    )

    try expect(result.rootPid == 100, "kill fallback keeps root pid")
    try expect(result.terminatedPids == [200, 100], "kill fallback records TERM order descendants first")
    try expect(result.killedPids == [200], "surviving pid is recorded in killedPids")
    let commands = fake.commandLines()
    try expect(commands.contains("/bin/kill -TERM 200"), "kill fallback TERMs the descendant")
    try expect(commands.contains("/bin/kill -TERM 100"), "kill fallback TERMs the root")
    try expect(commands.contains("/bin/kill -KILL 200"), "survivor receives SIGKILL after the grace period")
    try expect(!commands.contains("/bin/kill -KILL 100"), "exited root is not SIGKILLed")
    try expect(now >= Date(timeIntervalSince1970: 1_005), "kill fallback waits out the grace period before KILL")
}

func testTerminateProcessTreeSkipsKillWhenProcessesExitInGrace() throws {
    let fake = FakeProcessCleanupRunner(childrenByPid: [100: [200, 300]], stubbornPids: [])
    var now = Date(timeIntervalSince1970: 2_000)
    let result = terminateProcessTree(
        rootPid: 100,
        runner: fake,
        graceSeconds: 5,
        killPollIntervalSeconds: 1,
        sleeper: { now.addTimeInterval($0) },
        clock: { now }
    )

    try expect(result.killedPids.isEmpty, "no killedPids when everything exits within grace")
    try expect(result.terminatedPids == [200, 300, 100], "terminated pids keep descendants-then-root order")
    try expect(!fake.commandLines().contains { $0.hasPrefix("/bin/kill -KILL") }, "no SIGKILL issued when all pids exit in grace")
    // Existing constructor shape must keep working for older call sites.
    try expect(ProcessCleanupResult(rootPid: 1, terminatedPids: [1]).killedPids.isEmpty, "ProcessCleanupResult defaults killedPids to empty")
}

// MARK: - Item 2: buffered line reading

func testLineChunkBufferSplitsChunkedOutput() throws {
    var buffer = LineChunkBuffer()
    try expect(buffer.append(Data("{\"a\":1".utf8)) == [], "chunk ending mid-line yields no lines")
    try expect(
        buffer.append(Data("}\n{\"b\":2}\n{\"c\"".utf8)) == ["{\"a\":1}", "{\"b\":2}"],
        "one chunk completes the pending line and yields every full line"
    )
    try expect(buffer.append(Data(":3}\n".utf8)) == ["{\"c\":3}"], "trailing partial line is completed by the next chunk")
    try expect(buffer.append(Data("\n\n".utf8)) == ["", ""], "empty lines are preserved")
    try expect(buffer.append(Data()) == [], "empty chunk yields no lines")
    try expect(buffer.flush() == nil, "flush with no partial line returns nil")
    _ = buffer.append(Data("tail without newline".utf8))
    try expect(buffer.flush() == "tail without newline", "EOF flush returns the partial line")
    try expect(buffer.flush() == nil, "flush consumes the partial line")
}

// MARK: - Item 3: RPC timeout race

func testAppServerRequestTimeoutGuardsAgainstLateFiring() throws {
    let completedCloses = RobustnessCounter()
    let completedTimeout = AppServerRequestTimeout { completedCloses.increment() }
    completedTimeout.markCompleted()
    completedTimeout.fire()
    try expect(completedCloses.value() == 0, "timer firing after completion must not close the connection again")

    let expiredCloses = RobustnessCounter()
    let expiredTimeout = AppServerRequestTimeout { expiredCloses.increment() }
    expiredTimeout.fire()
    expiredTimeout.fire()
    try expect(expiredCloses.value() == 1, "timeout closes the connection exactly once")
    expiredTimeout.markCompleted()
    try expect(expiredCloses.value() == 1, "completion after an expired timeout does not close again")
}

func testAppServerRequestTimeoutScheduling() async throws {
    let cancelled = RobustnessCounter()
    let cancelledTimeout = AppServerRequestTimeout { cancelled.increment() }
    cancelledTimeout.schedule(afterMs: 20)
    cancelledTimeout.markCompleted()
    try await Task.sleep(nanoseconds: 120_000_000)
    try expect(cancelled.value() == 0, "completing before the deadline cancels the scheduled timeout")

    let fired = RobustnessCounter()
    let firedTimeout = AppServerRequestTimeout { fired.increment() }
    firedTimeout.schedule(afterMs: 20)
    try await Task.sleep(nanoseconds: 120_000_000)
    try expect(fired.value() == 1, "an uncompleted request fires the scheduled timeout once")
}

func testCompletedRequestDoesNotDoubleCloseConnection() async throws {
    let fake = CloseCountingAppServerConnection(lines: [
        #"{"id":1,"result":{"ok":true}}"#,
        #"{"id":2,"result":{"thread":{"id":"thread-1","turns":[]}}}"#
    ])
    let client = CodexAppServerClient(timeoutMs: 150) { fake }
    _ = try await client.threadRead(threadId: "thread-1")
    try await Task.sleep(nanoseconds: 400_000_000)
    try expect(fake.closeCount() == 1, "fast completion followed by the elapsed timer closes the connection exactly once")
}

// MARK: - Item 5(bounded buffers): delta buffer lifecycle

func testTurnCollectorBoundsAndClearsDeltaBuffers() throws {
    let collector = CodexAppServerTurnCollector(onEvent: nil)
    for index in 0..<20 {
        collector.handleNotification([
            "method": "item/agentMessage/delta",
            "params": ["threadId": "thread-1", "itemId": "item-\(index)", "delta": "d\(index)"]
        ])
    }
    try expect(collector.bufferedAgentMessageItemIds.count == 16, "delta buffers are capped at 16 in-flight items")
    try expect(collector.bufferedAgentMessageItemIds.first == "item-4", "oldest delta buffers are evicted first")
    try expect(collector.bufferedAgentMessageItemIds.last == "item-19", "newest delta buffer is retained")
    try expect(
        collector.bufferedAgentMessageItemIds == (4..<20).map { "item-\($0)" },
        "eviction preserves insertion order of the surviving items"
    )

    collector.handleNotification([
        "method": "item/completed",
        "params": ["item": ["type": "agentMessage", "id": "item-10", "status": "completed", "text": "done"]]
    ])
    try expect(!collector.bufferedAgentMessageItemIds.contains("item-10"), "item/completed clears that item's delta buffer")

    collector.handleNotification([
        "method": "turn/completed",
        "params": ["turn": ["id": "turn-1", "status": "completed", "error": NSNull()]]
    ])
    try expect(collector.bufferedAgentMessageItemIds.isEmpty, "turn completion clears every delta buffer")
    try expect(collector.isFinished, "turn completion still finishes the collector")
}

func testTurnCollectorAssemblesFinalAnswerFromDeltas() throws {
    let collector = CodexAppServerTurnCollector(onEvent: nil)
    collector.handleNotification([
        "method": "item/agentMessage/delta",
        "params": ["itemId": "item-1", "delta": "Hello "]
    ])
    collector.handleNotification([
        "method": "item/agentMessage/delta",
        "params": ["itemId": "item-1", "delta": "world."]
    ])
    collector.handleNotification([
        "method": "item/completed",
        "params": ["item": ["type": "agentMessage", "id": "item-1", "phase": "final_answer"]]
    ])
    collector.handleNotification([
        "method": "turn/completed",
        "params": ["turn": ["id": "turn-1", "status": "completed", "error": NSNull()]]
    ])
    try expect(collector.finalAnswer == "Hello world.", "final answer is assembled from buffered deltas")
    try expect(collector.bufferedAgentMessageItemIds.isEmpty, "buffers are empty after the turn completes")
}

// MARK: - Item 5(typed methods): AppServerMethod

func testAppServerMethodTyping() throws {
    try expect(AppServerMethod(rawValue: "item/commandExecution/requestApproval") == .commandExecutionRequestApproval, "typed command approval method")
    try expect(AppServerMethod(rawValue: "item/fileChange/requestApproval") == .fileChangeRequestApproval, "typed file change approval method")
    try expect(AppServerMethod(rawValue: "execCommandApproval") == .execCommandApproval, "typed legacy exec approval method")
    try expect(AppServerMethod(rawValue: "applyPatchApproval") == .applyPatchApproval, "typed legacy patch approval method")
    try expect(AppServerMethod(rawValue: "item/tool/call") == .toolCall, "typed dynamic tool call method")
    try expect(AppServerMethod(rawValue: "item/tool/requestUserInput") == .toolRequestUserInput, "typed user input method")
    try expect(AppServerMethod(rawValue: "mcpServer/elicitation/request") == .mcpElicitationRequest, "typed elicitation method")
    try expect(AppServerMethod(rawValue: "item/permissions/requestApproval") == .permissionsRequestApproval, "typed permissions approval method")
    try expect(AppServerMethod(rawValue: "account/chatgptAuthTokens/refresh") == .chatgptAuthTokensRefresh, "typed auth token refresh method")
    try expect(AppServerMethod(rawValue: "attestation/generate") == .attestationGenerate, "typed attestation method")
    try expect(AppServerMethod(rawValue: "thread/started") == .threadStarted, "typed thread started notification")
    try expect(AppServerMethod(rawValue: "turn/started") == .turnStarted, "typed turn started notification")
    try expect(AppServerMethod(rawValue: "item/agentMessage/delta") == .agentMessageDelta, "typed agent delta notification")
    try expect(AppServerMethod(rawValue: "item/completed") == .itemCompleted, "typed item completed notification")
    try expect(AppServerMethod(rawValue: "error") == .errorNotification, "typed error notification")
    try expect(AppServerMethod(rawValue: "turn/completed") == .turnCompleted, "typed turn completed notification")
    try expect(AppServerMethod(rawValue: "thread/status/changed") == .threadStatusChanged, "typed thread status notification")
    try expect(AppServerMethod(rawValue: "bridge/serverRequest/resolved") == .bridgeServerRequestResolved, "typed bridge resolved notification")
    try expect(AppServerMethod(rawValue: "bridge/serverRequest/unsupported") == .bridgeServerRequestUnsupported, "typed bridge unsupported notification")
    try expect(AppServerMethod(rawValue: "made/up/method") == nil, "unknown methods stay untyped")
}

// MARK: - Item 7: decline reasons and method-tagged errors

func testApprovalDeclinesCarryReason() throws {
    for method in ["item/commandExecution/requestApproval", "item/fileChange/requestApproval"] {
        let response = appServerAutomaticServerRequestResponse(method: method)
        let result = response["result"] as? [String: Any]
        try expect(result?["decision"] as? String == "decline", "\(method) still declines")
        try expect(result?["reason"] as? String == appServerApprovalDeclineReason, "\(method) decline carries a human-readable reason")
    }
    for method in ["execCommandApproval", "applyPatchApproval"] {
        let response = appServerAutomaticServerRequestResponse(method: method)
        let result = response["result"] as? [String: Any]
        try expect(result?["decision"] as? String == "denied", "\(method) still denies")
        try expect(result?["reason"] as? String == appServerApprovalDeclineReason, "\(method) denial carries a human-readable reason")
    }
    try expect(
        appServerApprovalDeclineReason.contains("Messages bridge runs with Codex approvals disabled"),
        "decline reason explains the bridge approval posture"
    )
}

func testInteractiveCallbackErrorsIncludeMethodName() throws {
    let methods = [
        "item/tool/requestUserInput",
        "mcpServer/elicitation/request",
        "item/permissions/requestApproval"
    ]
    for method in methods {
        let response = appServerAutomaticServerRequestResponse(method: method)
        let error = response["error"] as? [String: Any]
        try expect(error?["code"] as? Int == -32004, "\(method) keeps the JSON-RPC error code")
        try expect((error?["message"] as? String)?.contains(method) == true, "\(method) error message names the method")
    }
    let userInputMessage = (appServerAutomaticServerRequestResponse(method: "item/tool/requestUserInput")["error"] as? [String: Any])?["message"] as? String ?? ""
    try expect(
        userInputMessage.contains("requires interactive user input that the Messages bridge cannot answer"),
        "user input error keeps its explanatory text"
    )

    let unknown = appServerAutomaticServerRequestResponse(method: "totally/unknown")
    let unknownError = unknown["error"] as? [String: Any]
    try expect(unknownError?["code"] as? Int == -32601, "unknown server requests keep the -32601 code")
    try expect(unknownError?["message"] as? String == "Unsupported app-server request: totally/unknown", "unknown server request message unchanged")
}

// MARK: - Single-slot interactive callback under concurrency

// The full two-concurrent-jobs harness (two ResponderCodexBackend turns racing
// for the slot) is disproportionate for this guard, so the claim is exercised
// at state level — handleAppServerInteractiveCallback performs exactly this
// mutation atomically inside mutateStateAndSave — plus a function-level check
// of the decline shape it returns.
func testInteractiveCallbackSlotRejectsSecondJob() throws {
    func pendingCallback(_ callbackId: String, jobId: String?) -> PendingInteractiveCallback {
        PendingInteractiveCallback(
            callbackId: callbackId,
            jobId: jobId,
            method: "item/tool/requestUserInput",
            recipient: "+15206099095",
            service: "iMessage",
            prompt: "Choose a test answer",
            createdAt: "2026-07-03T12:00:00.000Z",
            expiresAt: "2026-07-03T13:00:00.000Z",
            status: "pending"
        )
    }
    var state = defaultBridgeState()
    try expect(state.claimPendingInteractiveCallbackSlot(pendingCallback("cb-1", jobId: "job-1")), "first callback claims the free slot")
    try expect(!state.claimPendingInteractiveCallbackSlot(pendingCallback("cb-2", jobId: "job-2")), "a different job's callback is declined while the first is pending")
    try expect(state.pendingInteractiveCallback?.callbackId == "cb-1", "the waiting job's callback remains untouched")
    try expect(state.pendingInteractiveCallback?.status == "pending", "the waiting job's callback is still pending")
    try expect(state.claimPendingInteractiveCallbackSlot(pendingCallback("cb-3", jobId: "job-1")), "the same job may replace its own pending callback")
    try expect(state.pendingInteractiveCallback?.callbackId == "cb-3", "same-job replacement lands")
    state.pendingInteractiveCallback?.status = "answered"
    try expect(state.claimPendingInteractiveCallbackSlot(pendingCallback("cb-4", jobId: "job-2")), "a non-pending callback frees the slot for other jobs")
}

func testInteractiveCallbackBusyDeclineShape() throws {
    let response = interactiveCallbackBusyResponse()
    let error = response["error"] as? [String: Any]
    try expect(error?["code"] as? Int == -32004, "busy decline keeps the interactive-callback JSON-RPC error code")
    try expect(error?["message"] as? String == interactiveCallbackBusyDeclineReason, "busy decline carries the human-readable reason")
    try expect(
        interactiveCallbackBusyDeclineReason == "Another thread is already waiting for a Messages reply.",
        "busy reason explains the single-slot constraint"
    )
}

// MARK: - Item 6: configurable policies + version

func testAppServerParamsReflectConfiguredPolicies() throws {
    let (paths, defaultConfig) = appServerRobustnessFixture()
    var config = defaultConfig
    config.codex.sandboxPolicy = "workspace-write"
    config.codex.approvalPolicy = "on-failure"

    let threadStart = appServerThreadStartParams(config: config, paths: paths)
    try expect(threadStart["sandbox"] as? String == "workspace-write", "thread/start honors configured sandbox policy")
    try expect(threadStart["approvalPolicy"] as? String == "on-failure", "thread/start honors configured approval policy")

    let resume = appServerThreadResumeParams(config: config, paths: paths, threadId: "thread-7")
    try expect(resume["sandbox"] as? String == "workspace-write", "thread/resume honors configured sandbox policy")
    try expect(resume["approvalPolicy"] as? String == "on-failure", "thread/resume honors configured approval policy")
    try expect(resume["threadId"] as? String == "thread-7", "thread/resume keeps thread id")

    let turn = appServerTurnStartParams(config: config, request: PromptRequest(promptText: "hello", attachments: []), threadId: "thread-7")
    try expect(turn["approvalPolicy"] as? String == "on-failure", "turn/start honors configured approval policy")
    try expect((turn["sandboxPolicy"] as? [String: Any])?["type"] as? String == "workspaceWrite", "turn/start maps kebab sandbox policy to camelCase")

    try expect(appServerSandboxPolicyType("danger-full-access") == "dangerFullAccess", "danger-full-access maps to dangerFullAccess")
    try expect(appServerSandboxPolicyType("workspace-write") == "workspaceWrite", "workspace-write maps to workspaceWrite")
    try expect(appServerSandboxPolicyType("read-only") == "readOnly", "read-only maps to readOnly")
}

func testDefaultAppServerParamsRemainByteIdentical() throws {
    let (paths, config) = appServerRobustnessFixture()
    let expectedInstructions = BridgeConstants.baseBridgeInstructions.trimmingCharacters(in: .whitespacesAndNewlines)

    let expectedThreadStart: [String: Any] = [
        "cwd": config.codex.cwd,
        "approvalPolicy": "never",
        "sandbox": "danger-full-access",
        "ephemeral": false,
        "sessionStartSource": "clear",
        "threadSource": "user",
        "developerInstructions": expectedInstructions
    ]
    try expect(
        NSDictionary(dictionary: appServerThreadStartParams(config: config, paths: paths)).isEqual(to: expectedThreadStart),
        "default config produces the legacy thread/start payload"
    )

    let expectedResume: [String: Any] = [
        "threadId": "thread-9",
        "cwd": config.codex.cwd,
        "approvalPolicy": "never",
        "sandbox": "danger-full-access",
        "developerInstructions": expectedInstructions
    ]
    try expect(
        NSDictionary(dictionary: appServerThreadResumeParams(config: config, paths: paths, threadId: "thread-9")).isEqual(to: expectedResume),
        "default config produces the legacy thread/resume payload"
    )

    var expectedTurn: [String: Any] = [
        "threadId": "thread-9",
        "input": [["type": "text", "text": "hello", "text_elements": [] as [Any]] as [String: Any]],
        "cwd": config.codex.cwd,
        "approvalPolicy": "never",
        "sandboxPolicy": ["type": "dangerFullAccess"]
    ]
    if let model = config.codex.model, !model.isEmpty { expectedTurn["model"] = model }
    if let effort = config.codex.reasoningEffort, !effort.isEmpty { expectedTurn["effort"] = effort }
    try expect(
        NSDictionary(dictionary: appServerTurnStartParams(config: config, request: PromptRequest(promptText: "hello", attachments: []), threadId: "thread-9")).isEqual(to: expectedTurn),
        "default config produces the legacy turn/start payload plus configured model/effort overrides"
    )

    var tiered = config
    tiered.codex.model = "gpt-5.6-sol"
    tiered.codex.reasoningEffort = "low"
    tiered.codex.serviceTier = "fast"
    let tieredParams = appServerTurnStartParams(config: tiered, request: PromptRequest(promptText: "hello", attachments: []), threadId: "thread-9")
    try expect(tieredParams["model"] as? String == "gpt-5.6-sol", "configured model is sent on turn/start")
    try expect(tieredParams["effort"] as? String == "low", "configured reasoning effort is sent on turn/start")
    try expect(tieredParams["serviceTier"] as? String == "fast", "configured service tier is sent on turn/start")
}

func testInitializeParamsUseBridgeVersion() throws {
    let clientInfo = appServerInitializeParams()["clientInfo"] as? [String: Any]
    try expect(clientInfo?["version"] as? String == BridgeVersion.current, "clientInfo version tracks BridgeVersion.current")
    try expect(clientInfo?["name"] as? String == "messages_codex_bridge_swift", "clientInfo name unchanged")
    try expect(clientInfo?["title"] as? String == "Messages Codex Bridge", "clientInfo title unchanged")
    let capabilities = appServerInitializeParams()["capabilities"] as? [String: Any]
    try expect(capabilities?["experimentalApi"] as? Bool == true, "initialize capabilities unchanged")
}

func testAppServerRequestTimeoutMsRespectsConfig() throws {
    let (_, defaultConfig) = appServerRobustnessFixture()
    try expect(appServerRequestTimeoutMs(config: defaultConfig) == defaultConfig.timeoutMs, "default request timeout matches the overall turn timeout, as on main")

    var custom = defaultConfig
    custom.codex.rpcTimeoutMs = 5_000
    try expect(appServerRequestTimeoutMs(config: custom) == 5_000, "configured rpcTimeoutMs drives the request deadline")

    var shortTurn = defaultConfig
    shortTurn.timeoutMs = 1_000
    try expect(appServerRequestTimeoutMs(config: shortTurn) == 1_000, "without explicit rpcTimeoutMs the deadline follows timeoutMs")
}

// MARK: - Enforced thread naming

func testPromptRequestThreadNamePolicyDefaultsToLegacyBehavior() throws {
    let request = PromptRequest(promptText: "hello", attachments: [], threadName: "July 12 (Day)")
    try expect(request.threadNamePolicy == .newThreadOnly, "PromptRequest defaults to legacy new-thread-only naming")
}

func testAppServerEnforcedThreadNameAppliesBeforeAndAfterFirstTurn() async throws {
    let fake = ThreadNamingAppServerConnection(lines: [
        #"{"id":1,"result":{"ok":true}}"#,
        #"{"id":2,"result":{"thread":{"id":"thread-day"}}}"#,
        #"{"id":3,"result":{"ok":true}}"#,
        #"{"id":4,"result":{"turn":{"id":"turn-day"}}}"#,
        #"{"method":"item/completed","params":{"threadId":"thread-day","turnId":"turn-day","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"created"}}}"#,
        #"{"method":"turn/completed","params":{"threadId":"thread-day","turn":{"id":"turn-day","status":"completed","error":null}}}"#,
        #"{"id":5,"result":{"ok":true}}"#
    ])
    let (paths, defaultConfig) = appServerRobustnessFixture()
    var config = defaultConfig
    config.timeoutMs = 1_000
    let backend = CodexAppServerBackend(config: config, paths: paths) { fake }
    let request = PromptRequest(
        promptText: "hello",
        attachments: [],
        threadName: "July 12 (Day)",
        threadNamePolicy: .enforce
    )

    let response = try await backend.invoke(request, sessionId: nil, onEvent: nil)

    try expect(response.text == "created", "enforced naming preserves the completed turn response")
    try expect(
        fake.methods() == ["initialize", "initialized", "thread/start", "thread/name/set", "turn/start", "thread/name/set"],
        "a new enforced thread is named before its turn and again after its first completed turn"
    )
    let nameRequests = fake.messages().filter { $0["method"] as? String == "thread/name/set" }
    try expect(nameRequests.count == 2, "new enforced thread sends two name requests")
    for nameRequest in nameRequests {
        let params = nameRequest["params"] as? [String: Any]
        try expect(params?["threadId"] as? String == "thread-day", "enforced name targets the known new thread id")
        try expect(params?["name"] as? String == "July 12 (Day)", "enforced name keeps the requested slice label")
    }
    try expect(!fake.methods().contains("thread/list"), "enforced naming never discovers identity through thread/list")
}

func testAppServerEnforcedThreadNameAppliesOnResume() async throws {
    let fake = ThreadNamingAppServerConnection(lines: [
        #"{"id":1,"result":{"ok":true}}"#,
        #"{"id":2,"result":{"thread":{"id":"thread-night"}}}"#,
        #"{"id":3,"result":{"ok":true}}"#,
        #"{"id":4,"result":{"turn":{"id":"turn-night"}}}"#,
        #"{"method":"item/completed","params":{"threadId":"thread-night","turnId":"turn-night","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"resumed"}}}"#,
        #"{"method":"turn/completed","params":{"threadId":"thread-night","turn":{"id":"turn-night","status":"completed","error":null}}}"#
    ])
    let (paths, defaultConfig) = appServerRobustnessFixture()
    var config = defaultConfig
    config.timeoutMs = 1_000
    let backend = CodexAppServerBackend(config: config, paths: paths) { fake }
    let request = PromptRequest(
        promptText: "hello again",
        attachments: [],
        threadName: "July 12 (Night)",
        threadNamePolicy: .enforce
    )

    let response = try await backend.invoke(request, sessionId: "thread-night", onEvent: nil)

    try expect(response.text == "resumed", "enforced resume preserves the completed turn response")
    try expect(
        fake.methods() == ["initialize", "initialized", "thread/resume", "thread/name/set", "turn/start"],
        "an enforced resumed thread is renamed before every later turn"
    )
    let nameRequest = fake.messages().first { $0["method"] as? String == "thread/name/set" }
    let params = nameRequest?["params"] as? [String: Any]
    try expect(params?["threadId"] as? String == "thread-night", "resume naming uses the known resumed thread id")
    try expect(params?["name"] as? String == "July 12 (Night)", "resume naming keeps the requested slice label")
    try expect(!fake.methods().contains("thread/list"), "resume naming never discovers identity through thread/list")
}

func testAppServerThreadNameErrorsAreNonFatalAndDiagnosed() async throws {
    let fake = ThreadNamingAppServerConnection(lines: [
        #"{"id":1,"result":{"ok":true}}"#,
        #"{"id":2,"result":{"thread":{"id":"thread-retry"}}}"#,
        #"{"id":3,"error":{"code":-32000,"message":"pre-turn name rejected"}}"#,
        #"{"id":4,"result":{"turn":{"id":"turn-retry"}}}"#,
        #"{"method":"item/completed","params":{"threadId":"thread-retry","turnId":"turn-retry","item":{"type":"agentMessage","id":"item-1","phase":"final_answer","text":"turn still succeeded"}}}"#,
        #"{"method":"turn/completed","params":{"threadId":"thread-retry","turn":{"id":"turn-retry","status":"completed","error":null}}}"#,
        #"{"id":5,"error":{"code":-32000,"message":"post-turn name rejected"}}"#
    ], diagnostics: "app-server stderr")
    let (paths, defaultConfig) = appServerRobustnessFixture()
    var config = defaultConfig
    config.timeoutMs = 1_000
    let backend = CodexAppServerBackend(config: config, paths: paths) { fake }
    let request = PromptRequest(
        promptText: "hello",
        attachments: [],
        threadName: "July 13 (Day)",
        threadNamePolicy: .enforce
    )

    let response = try await backend.invoke(request, sessionId: nil, onEvent: nil)

    try expect(response.text == "turn still succeeded", "thread naming errors do not fail the Codex turn")
    try expect(response.stderr.contains("app-server stderr"), "thread naming diagnostics preserve process stderr")
    try expect(response.stderr.contains("before turn"), "pre-turn naming failure is visible in diagnostics")
    try expect(response.stderr.contains("pre-turn name rejected"), "pre-turn RPC error detail is visible in diagnostics")
    try expect(response.stderr.contains("after first turn"), "post-turn naming failure is visible in diagnostics")
    try expect(response.stderr.contains("post-turn name rejected"), "post-turn RPC error detail is visible in diagnostics")
    try expect(fake.methods().filter { $0 == "thread/name/set" }.count == 2, "a failed pre-turn name does not suppress the post-turn retry")
    let helperLog = try String(
        contentsOf: paths.logsDir.appendingPathComponent("swift-helper.log"),
        encoding: .utf8
    )
    try expect(helperLog.contains("thread/name/set failed before turn"), "pre-turn naming failure is written to the helper log")
    try expect(helperLog.contains("thread/name/set failed after first turn"), "post-turn naming failure is written to the helper log")
}

// MARK: - Fixtures

func appServerRobustnessFixture() -> (RuntimePaths, BridgeConfig) {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("MessagesCodexBridgeTests")
        .appendingPathComponent(UUID().uuidString)
    let paths = RuntimePaths.current(
        projectRoot: root,
        environment: [
            "MESSAGES_LLM_BRIDGE_HOME": root.appendingPathComponent("app-support").path,
            "MESSAGES_LLM_BRIDGE_LOG_DIR": root.appendingPathComponent("logs").path,
            "MESSAGES_LLM_BRIDGE_LAUNCH_AGENTS_DIR": root.appendingPathComponent("launch-agents").path,
            "CODEX_HOME": root.appendingPathComponent(".codex").path
        ]
    )
    return (paths, defaultBridgeConfig(paths: paths))
}

final class RobustnessCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func value() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

final class CloseCountingAppServerConnection: CodexAppServerConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String]
    private var closes = 0

    init(lines: [String]) {
        self.lines = lines
    }

    var diagnostics: String { "" }
    var processIdentifier: Int32? { nil }

    func start() throws {}

    func send(_ message: [String: Any]) throws {}

    func readLine(deadline: Date) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !lines.isEmpty else { return nil }
        return lines.removeFirst()
    }

    func close() {
        lock.lock()
        closes += 1
        lock.unlock()
    }

    func closeCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return closes
    }
}

final class ThreadNamingAppServerConnection: CodexAppServerConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String]
    private var sentMethods: [String] = []
    private var sentMessages: [[String: Any]] = []
    private let diagnosticsText: String

    init(lines: [String], diagnostics: String = "") {
        self.lines = lines
        self.diagnosticsText = diagnostics
    }

    var diagnostics: String { diagnosticsText }
    var processIdentifier: Int32? { nil }

    func start() throws {}

    func send(_ message: [String: Any]) throws {
        lock.lock()
        sentMethods.append(message["method"] as? String ?? "")
        sentMessages.append(message)
        lock.unlock()
    }

    func readLine(deadline: Date) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !lines.isEmpty else { return nil }
        return lines.removeFirst()
    }

    func close() {}

    func methods() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return sentMethods
    }

    func messages() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return sentMessages
    }
}

final class FakeProcessCleanupRunner: ProcessCleanupCommandRunning, @unchecked Sendable {
    struct CommandFailure: Error {}

    private let lock = NSLock()
    private var commands: [String] = []
    private let childrenByPid: [Int32: [Int32]]
    private let stubbornPids: Set<Int32>
    private var terminated: Set<Int32> = []
    private var killed: Set<Int32> = []

    init(childrenByPid: [Int32: [Int32]], stubbornPids: Set<Int32>) {
        self.childrenByPid = childrenByPid
        self.stubbornPids = stubbornPids
    }

    func runCleanupCommand(_ executable: String, _ arguments: [String]) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        commands.append(([executable] + arguments).joined(separator: " "))
        if executable == "/usr/bin/pgrep", arguments.first == "-P", let pid = Int32(arguments.last ?? "") {
            let children = childrenByPid[pid] ?? []
            guard !children.isEmpty else { throw CommandFailure() }
            return children.map(String.init).joined(separator: "\n")
        }
        guard executable == "/bin/kill", arguments.count == 2, let pid = Int32(arguments[1]) else {
            throw CommandFailure()
        }
        switch arguments[0] {
        case "-TERM":
            terminated.insert(pid)
            return ""
        case "-KILL":
            killed.insert(pid)
            return ""
        case "-0":
            let alive: Bool
            if killed.contains(pid) {
                alive = false
            } else if terminated.contains(pid) {
                alive = stubbornPids.contains(pid)
            } else {
                alive = true
            }
            guard alive else { throw CommandFailure() }
            return ""
        default:
            throw CommandFailure()
        }
    }

    func commandLines() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return commands
    }
}
