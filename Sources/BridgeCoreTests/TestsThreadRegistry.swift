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
    } catch StoreError.validation(let message) {
        try expect(message.contains("codex.maxConcurrentThreads"), "maxConcurrentThreads validation error names the field")
    }

    config.codex.maxConcurrentThreads = 3
    config.codex.maxThreads = 0
    do {
        try validateConfig(config)
        throw TestFailure(description: "maxThreads=0 must fail validation")
    } catch StoreError.validation(let message) {
        try expect(message.contains("codex.maxThreads"), "maxThreads validation error names the field")
    }

    config.codex.maxThreads = 12
    config.codex.threadTtlMs = 0
    do {
        try validateConfig(config)
        throw TestFailure(description: "threadTtlMs=0 must fail validation")
    } catch StoreError.validation(let message) {
        try expect(message.contains("codex.threadTtlMs"), "threadTtlMs validation error names the field")
    }
}
