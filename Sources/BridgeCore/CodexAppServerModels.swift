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

internal struct CodexCapabilityCacheEntry: Codable {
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
