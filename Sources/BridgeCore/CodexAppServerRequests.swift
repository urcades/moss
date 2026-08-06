import Foundation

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

internal func capabilityInvocationStatusLines(for inventory: CodexToolInventory) -> [String] {
    let invocations = capabilityInvocations(for: inventory)
    guard !invocations.isEmpty else {
        return ["no named capability callability hints"]
    }
    return invocations.map { "\($0.name): \($0.status.rawValue) (\($0.detail))" }
}
