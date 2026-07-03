import BridgeCore
import Foundation

func runSharedFoundationsTests() throws {
    try expect(sqlQuotedLiteral("it's") == "'it''s'", "sqlQuotedLiteral escapes embedded quotes")
    try expect(sqlQuotedLiteral("plain") == "'plain'", "sqlQuotedLiteral wraps plain values")

    let parsed = parseJSONObjectLine(" {\"method\":\"turn/started\",\"id\":3} \n")
    try expect(parsed?["method"] as? String == "turn/started", "parseJSONObjectLine reads method")
    try expect(parseJSONObjectLine("not json") == nil, "parseJSONObjectLine rejects non-JSON")
    try expect(parseJSONObjectLine("") == nil, "parseJSONObjectLine rejects empty lines")
    try expect(parseJSONObjectLine("[1,2]") == nil, "parseJSONObjectLine rejects non-object JSON")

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
    var config = defaultBridgeConfig(paths: paths)
    try expect(config.codex.effectiveSandboxPolicy == "danger-full-access", "sandbox policy defaults to danger-full-access")
    try expect(config.codex.effectiveApprovalPolicy == "never", "approval policy defaults to never")
    try expect(config.codex.effectiveRpcTimeoutMs == 15_000, "rpc timeout defaults to 15s")
    try expect(config.effectivePollIdleBackoffEnabled, "poll idle backoff defaults to enabled")
    try expect(config.effectivePollIdleMaxIntervalMs == 10_000, "poll idle max interval defaults to 10s")
    try validateConfig(config)

    config.codex.sandboxPolicy = "workspace-write"
    try validateConfig(config)
    config.codex.sandboxPolicy = "danger full access"
    try expect((try? validateConfig(config)) == nil, "invalid sandbox policy is rejected")
    config.codex.sandboxPolicy = nil

    config.codex.approvalPolicy = "sometimes"
    try expect((try? validateConfig(config)) == nil, "invalid approval policy is rejected")
    config.codex.approvalPolicy = nil

    config.pollIdleMaxIntervalMs = config.pollIntervalMs - 1
    try expect((try? validateConfig(config)) == nil, "pollIdleMaxIntervalMs below pollIntervalMs is rejected")
    config.pollIdleMaxIntervalMs = nil

    try expect(!BridgeVersion.current.isEmpty, "bridge version constant is set")
}
