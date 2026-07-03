import BridgeCore
import Foundation

func runThreadRegistryTests() throws {
    try testThreadPolicyConfigDefaultsAndValidation()
}

func testThreadPolicyConfigDefaultsAndValidation() throws {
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
    try expect(config.codex.effectiveMaxConcurrentThreads == 3, "default maxConcurrentThreads should be 3")
    try expect(config.codex.effectiveMaxThreads == 12, "default maxThreads should be 12")
    try expect(config.codex.effectiveThreadTtlMs(sessionTtlMs: config.sessionTtlMs) == config.sessionTtlMs, "threadTtl falls back to sessionTtlMs")

    config.codex.maxConcurrentThreads = 0
    do {
        try validateConfig(config)
        throw TestFailure(description: "maxConcurrentThreads=0 must fail validation")
    } catch let error as StoreError {
        _ = error
    }
}
