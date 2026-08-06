import Foundation

package struct BridgeConfigurationFileMetadata: Equatable, Sendable {
    package var identity: String
    package var modificationStamp: UInt64
    package var changeStamp: UInt64
    package var size: UInt64

    package init(identity: String, modificationStamp: UInt64, changeStamp: UInt64 = 0, size: UInt64) {
        self.identity = identity
        self.modificationStamp = modificationStamp
        self.changeStamp = changeStamp
        self.size = size
    }
}

package protocol BridgeConfigurationSource: Sendable {
    func metadata() throws -> BridgeConfigurationFileMetadata?
    func read() throws -> Data
}

package protocol BridgeConfigurationProviding: Sendable {
    func load() throws -> BridgeConfig
}

package final class LocalBridgeConfigurationSource: BridgeConfigurationSource, @unchecked Sendable {
    private let url: URL
    package init(url: URL) { self.url = url }

    package func metadata() throws -> BridgeConfigurationFileMetadata? {
        guard let metadata = try strictFileMetadata(at: url, followSymbolicLinks: true) else {
            if try strictFileMetadata(at: url) != nil {
                throw StoreError.validation("Configuration symbolic-link target is unavailable.")
            }
            return nil
        }
        return BridgeConfigurationFileMetadata(
            identity: metadata.identity,
            modificationStamp: metadata.modificationStamp,
            changeStamp: metadata.changeStamp,
            size: metadata.size
        )
    }

    package func read() throws -> Data { try Data(contentsOf: url) }
}

package final class CachedBridgeConfigurationProvider: BridgeConfigurationProviding, @unchecked Sendable {
    private let source: any BridgeConfigurationSource
    private let defaultValue: @Sendable () -> BridgeConfig
    private let lock = NSLock()
    private var hasCachedValue = false
    private var cachedMetadata: BridgeConfigurationFileMetadata?
    private var cachedValue: BridgeConfig?

    package init(
        source: any BridgeConfigurationSource,
        defaultValue: @escaping @Sendable () -> BridgeConfig
    ) {
        self.source = source
        self.defaultValue = defaultValue
    }

    package convenience init(url: URL, defaultValue: @escaping @Sendable () -> BridgeConfig) {
        self.init(source: LocalBridgeConfigurationSource(url: url), defaultValue: defaultValue)
    }

    package func load() throws -> BridgeConfig {
        lock.lock()
        defer { lock.unlock() }
        let observed = try source.metadata()
        try validateMetadata(observed)
        if hasCachedValue, observed == cachedMetadata, let cachedValue { return cachedValue }
        for _ in 0..<3 {
            let before = try source.metadata()
            try validateMetadata(before)
            let data = try before == nil ? nil : source.read()
            let after = try source.metadata()
            try validateMetadata(after)
            guard before == after else { continue }
            let value = try data.map { try JSONDecoder().decode(BridgeConfig.self, from: $0) } ?? defaultValue()
            try validateConfig(value)
            cachedMetadata = after
            cachedValue = value
            hasCachedValue = true
            return value
        }
        throw StoreError.validation("Configuration changed repeatedly while it was being read; retry after the update completes.")
    }

    private func validateMetadata(_ metadata: BridgeConfigurationFileMetadata?) throws {
        guard let metadata else { return }
        guard metadata.identity != "0:0", !metadata.identity.isEmpty else {
            throw StoreError.validation("Required configuration file identity metadata is unavailable.")
        }
    }

    package func invalidate() {
        lock.lock()
        hasCachedValue = false
        cachedMetadata = nil
        cachedValue = nil
        lock.unlock()
    }
}
