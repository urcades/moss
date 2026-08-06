import Foundation

package struct BridgeConfigurationFileMetadata: Equatable, Sendable {
    package var identity: String
    package var modificationStamp: UInt64
    package var size: UInt64

    package init(identity: String, modificationStamp: UInt64, size: UInt64) {
        self.identity = identity
        self.modificationStamp = modificationStamp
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
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.uint64Value else { return nil }
        let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date) ?? .distantPast
        return BridgeConfigurationFileMetadata(
            identity: "\(device):\(inode)",
            modificationStamp: modified.timeIntervalSinceReferenceDate.bitPattern,
            size: size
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
        let metadata = try source.metadata()
        if hasCachedValue, metadata == cachedMetadata, let cachedValue { return cachedValue }
        let value: BridgeConfig
        if metadata == nil {
            value = defaultValue()
        } else {
            let data = try source.read()
            value = try JSONDecoder().decode(BridgeConfig.self, from: data)
        }
        try validateConfig(value)
        cachedMetadata = metadata
        cachedValue = value
        hasCachedValue = true
        return value
    }

    package func invalidate() {
        lock.lock()
        hasCachedValue = false
        cachedMetadata = nil
        cachedValue = nil
        lock.unlock()
    }
}
