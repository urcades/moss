import Foundation

package enum RuntimeProcessRole: String, Codable, Hashable, Sendable {
    case app
    case helper
    case broker
    case cli
}

package enum RuntimeSQLiteMode: Sendable {
    case cli
    case native
}

package struct RuntimeMetricAggregates: Codable, Equatable, Sendable {
    package var tickCount: UInt64 = 0
    package var meaningfulTickCount: UInt64 = 0
    package var cumulativeTickDurationNanoseconds: UInt64 = 0
    package var maximumTickDurationNanoseconds: UInt64 = 0
    package var automationScanCount: UInt64 = 0
    package var automationFilesEnumerated: UInt64 = 0
    package var automationFilesOpened: UInt64 = 0
    package var automationRolloutBytesRead: UInt64 = 0
    package var stateSaveAttempts: UInt64 = 0
    package var stateWrites: UInt64 = 0
    package var stateSkippedUnchangedWrites: UInt64 = 0
    package var processLaunches: UInt64 = 0
    package var processTimeouts: UInt64 = 0
    package var processStdoutBytes: UInt64 = 0
    package var processStderrBytes: UInt64 = 0
    package var sqliteCLIQueries: UInt64 = 0
    package var sqliteNativeQueries: UInt64 = 0
    package var brokerScans: UInt64 = 0
    package var brokerNodesVisited: UInt64 = 0
    package var brokerReceivedEvents: UInt64 = 0
    package var brokerStatusWriteAttempts: UInt64 = 0
    package var brokerStatusWrites: UInt64 = 0
    package var temporaryFilesCreated: UInt64 = 0
    package var temporaryFilesRemoved: UInt64 = 0
    package var temporaryFilesCurrent: UInt64 = 0
    package var temporaryFileBytesCurrent: UInt64 = 0

    package init() {}
}

package struct RuntimeMetricsSnapshot: Codable, Equatable, Sendable {
    package var schemaVersion: Int
    package var processRole: RuntimeProcessRole
    package var processStartedAt: Date
    package var generatedAt: Date
    package var metrics: RuntimeMetricAggregates

    package init(
        schemaVersion: Int = 1,
        processRole: RuntimeProcessRole,
        processStartedAt: Date,
        generatedAt: Date,
        metrics: RuntimeMetricAggregates
    ) {
        self.schemaVersion = schemaVersion
        self.processRole = processRole
        self.processStartedAt = processStartedAt
        self.generatedAt = generatedAt
        self.metrics = metrics
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case processRole
        case processStartedAt
        case generatedAt
        case metrics
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        processRole = try container.decode(RuntimeProcessRole.self, forKey: .processRole)
        let started = try container.decode(String.self, forKey: .processStartedAt)
        let generated = try container.decode(String.self, forKey: .generatedAt)
        guard let parsedStarted = DateCodec.parse(started),
              let parsedGenerated = DateCodec.parse(generated) else {
            throw DecodingError.dataCorruptedError(
                forKey: .generatedAt,
                in: container,
                debugDescription: "Runtime metrics timestamps must be ISO 8601."
            )
        }
        processStartedAt = parsedStarted
        generatedAt = parsedGenerated
        metrics = try container.decode(RuntimeMetricAggregates.self, forKey: .metrics)
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(processRole, forKey: .processRole)
        try container.encode(DateCodec.iso(processStartedAt), forKey: .processStartedAt)
        try container.encode(DateCodec.iso(generatedAt), forKey: .generatedAt)
        try container.encode(metrics, forKey: .metrics)
    }
}

package protocol RuntimeMetricsRecording: Sendable {
    func recordTick(meaningful: Bool, durationNanoseconds: UInt64)
    func recordAutomationScan(filesEnumerated: Int, filesOpened: Int, rolloutBytesRead: UInt64)
    func recordStateSaveAttempt()
    func recordStateWrite()
    func recordStateSaveSkippedUnchanged()
    func recordProcessLaunch()
    func recordProcessTimeout()
    func recordProcessOutput(stdoutBytes: Int, stderrBytes: Int)
    func recordSQLiteQuery(mode: RuntimeSQLiteMode)
    func recordBrokerScan(nodesVisited: Int, receivedEvents: Int, statusWriteAttempts: Int, statusWrites: Int)
    func recordTemporaryFileCreated(bytes: UInt64)
    func recordTemporaryFileReplaced(previousBytes: UInt64, newBytes: UInt64)
    func recordTemporaryFileRemoved(bytes: UInt64)
    func recordTemporaryFileWrite(identity: String, previousBytes: UInt64?, newBytes: UInt64)
    func recordTemporaryFileRemoval(identity: String, lastKnownBytes: UInt64)
    func flushIfDue()
    func flushForCleanShutdown()
}

package extension RuntimeMetricsRecording {
    func recordBrokerScan(
        nodesVisited: Int,
        receivedEvents: Int = 0,
        statusWriteAttempts: Int = 0,
        statusWrites: Int = 0
    ) {
        recordBrokerScan(
            nodesVisited: nodesVisited,
            receivedEvents: receivedEvents,
            statusWriteAttempts: statusWriteAttempts,
            statusWrites: statusWrites
        )
    }

    func recordTemporaryFileWrite(identity: String, previousBytes: UInt64?, newBytes: UInt64) {
        if let previousBytes {
            recordTemporaryFileReplaced(previousBytes: previousBytes, newBytes: newBytes)
        } else {
            recordTemporaryFileCreated(bytes: newBytes)
        }
    }

    func recordTemporaryFileRemoval(identity: String, lastKnownBytes: UInt64) {
        recordTemporaryFileRemoved(bytes: lastKnownBytes)
    }
}

package final class NoopRuntimeMetricsRecorder: RuntimeMetricsRecording, @unchecked Sendable {
    package static let shared = NoopRuntimeMetricsRecorder()
    private init() {}

    @inline(__always) package func recordTick(meaningful: Bool, durationNanoseconds: UInt64) {}
    @inline(__always) package func recordAutomationScan(filesEnumerated: Int, filesOpened: Int, rolloutBytesRead: UInt64) {}
    @inline(__always) package func recordStateSaveAttempt() {}
    @inline(__always) package func recordStateWrite() {}
    @inline(__always) package func recordStateSaveSkippedUnchanged() {}
    @inline(__always) package func recordProcessLaunch() {}
    @inline(__always) package func recordProcessTimeout() {}
    @inline(__always) package func recordProcessOutput(stdoutBytes: Int, stderrBytes: Int) {}
    @inline(__always) package func recordSQLiteQuery(mode: RuntimeSQLiteMode) {}
    @inline(__always) package func recordBrokerScan(nodesVisited: Int, receivedEvents: Int, statusWriteAttempts: Int, statusWrites: Int) {}
    @inline(__always) package func recordTemporaryFileCreated(bytes: UInt64) {}
    @inline(__always) package func recordTemporaryFileReplaced(previousBytes: UInt64, newBytes: UInt64) {}
    @inline(__always) package func recordTemporaryFileRemoved(bytes: UInt64) {}
    @inline(__always) package func flushIfDue() {}
    @inline(__always) package func flushForCleanShutdown() {}
}

/// Process-local composition seam. It remains a no-op until an executable
/// selects its role and installs a recorder during startup.
package enum RuntimeMetricsRegistry {
    private static let storage = RuntimeMetricsRegistryStorage()

    package static var current: any RuntimeMetricsRecording {
        storage.current()
    }

    package static func configure(_ recorder: any RuntimeMetricsRecording) {
        storage.configure(recorder)
    }
}

private final class RuntimeMetricsRegistryStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var recorder: any RuntimeMetricsRecording = NoopRuntimeMetricsRecorder.shared

    func current() -> any RuntimeMetricsRecording {
        lock.lock()
        defer { lock.unlock() }
        return recorder
    }

    func configure(_ recorder: any RuntimeMetricsRecording) {
        lock.lock()
        self.recorder = recorder
        lock.unlock()
    }
}

package typealias RuntimeMetricsSnapshotWriter = @Sendable (_ data: Data, _ destination: URL) throws -> Void

package final class RuntimeMetricsRecorder: RuntimeMetricsRecording, @unchecked Sendable {
    package static let persistenceInterval: TimeInterval = 300

    private let role: RuntimeProcessRole
    private let processStartedAt: Date
    private let destination: URL
    private let now: @Sendable () -> Date
    private let writer: RuntimeMetricsSnapshotWriter
    private let interval: TimeInterval
    private let lock = NSLock()
    private let flushLock = NSLock()
    private var aggregates = RuntimeMetricAggregates()
    private var observedTemporaryFiles: [String: UInt64] = [:]
    private var lastFlushAttemptAt: Date

    package init(
        role: RuntimeProcessRole,
        snapshotDirectory: URL,
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier,
        processStartedAt: Date? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        persistenceInterval: TimeInterval = RuntimeMetricsRecorder.persistenceInterval,
        writer: @escaping RuntimeMetricsSnapshotWriter = RuntimeMetricsRecorder.atomicSnapshotWriter
    ) {
        let startedAt = processStartedAt ?? now()
        self.role = role
        self.processStartedAt = startedAt
        self.destination = snapshotDirectory.appendingPathComponent("\(role.rawValue)-\(processIdentifier).json")
        self.now = now
        self.writer = writer
        self.interval = persistenceInterval
        self.lastFlushAttemptAt = startedAt
    }

    @inline(__always)
    package func recordTick(meaningful: Bool, durationNanoseconds: UInt64) {
        mutate { metrics in
            metrics.tickCount &+= 1
            if meaningful { metrics.meaningfulTickCount &+= 1 }
            metrics.cumulativeTickDurationNanoseconds &+= durationNanoseconds
            metrics.maximumTickDurationNanoseconds = max(metrics.maximumTickDurationNanoseconds, durationNanoseconds)
        }
    }

    package func recordAutomationScan(filesEnumerated: Int, filesOpened: Int, rolloutBytesRead: UInt64) {
        mutate { metrics in
            metrics.automationScanCount &+= 1
            metrics.automationFilesEnumerated &+= nonnegative(filesEnumerated)
            metrics.automationFilesOpened &+= nonnegative(filesOpened)
            metrics.automationRolloutBytesRead &+= rolloutBytesRead
        }
    }

    package func recordStateSaveAttempt() { mutate { $0.stateSaveAttempts &+= 1 } }
    package func recordStateWrite() { mutate { $0.stateWrites &+= 1 } }
    package func recordStateSaveSkippedUnchanged() { mutate { $0.stateSkippedUnchangedWrites &+= 1 } }
    package func recordProcessLaunch() { mutate { $0.processLaunches &+= 1 } }
    package func recordProcessTimeout() { mutate { $0.processTimeouts &+= 1 } }

    package func recordProcessOutput(stdoutBytes: Int, stderrBytes: Int) {
        mutate { metrics in
            metrics.processStdoutBytes &+= nonnegative(stdoutBytes)
            metrics.processStderrBytes &+= nonnegative(stderrBytes)
        }
    }

    package func recordSQLiteQuery(mode: RuntimeSQLiteMode) {
        mutate { metrics in
            switch mode {
            case .cli: metrics.sqliteCLIQueries &+= 1
            case .native: metrics.sqliteNativeQueries &+= 1
            }
        }
    }

    package func recordBrokerScan(nodesVisited: Int, receivedEvents: Int, statusWriteAttempts: Int, statusWrites: Int) {
        mutate { metrics in
            metrics.brokerScans &+= 1
            metrics.brokerNodesVisited &+= nonnegative(nodesVisited)
            metrics.brokerReceivedEvents &+= nonnegative(receivedEvents)
            metrics.brokerStatusWriteAttempts &+= nonnegative(statusWriteAttempts)
            metrics.brokerStatusWrites &+= nonnegative(statusWrites)
        }
    }

    package func recordTemporaryFileCreated(bytes: UInt64) {
        mutate { metrics in
            metrics.temporaryFilesCreated &+= 1
            metrics.temporaryFilesCurrent &+= 1
            metrics.temporaryFileBytesCurrent &+= bytes
        }
    }

    package func recordTemporaryFileReplaced(previousBytes: UInt64, newBytes: UInt64) {
        mutate { metrics in
            metrics.temporaryFileBytesCurrent = metrics.temporaryFileBytesCurrent >= previousBytes
                ? metrics.temporaryFileBytesCurrent - previousBytes
                : 0
            metrics.temporaryFileBytesCurrent &+= newBytes
        }
    }

    package func recordTemporaryFileRemoved(bytes: UInt64) {
        mutate { metrics in
            metrics.temporaryFilesRemoved &+= 1
            if metrics.temporaryFilesCurrent > 0 { metrics.temporaryFilesCurrent -= 1 }
            metrics.temporaryFileBytesCurrent = metrics.temporaryFileBytesCurrent > bytes
                ? metrics.temporaryFileBytesCurrent - bytes
                : 0
        }
    }

    package func recordTemporaryFileWrite(identity: String, previousBytes: UInt64?, newBytes: UInt64) {
        lock.lock()
        if let observedBytes = observedTemporaryFiles[identity] {
            aggregates.temporaryFileBytesCurrent = aggregates.temporaryFileBytesCurrent >= observedBytes
                ? aggregates.temporaryFileBytesCurrent - observedBytes
                : 0
            aggregates.temporaryFileBytesCurrent &+= newBytes
        } else {
            if previousBytes == nil {
                aggregates.temporaryFilesCreated &+= 1
            }
            aggregates.temporaryFilesCurrent &+= 1
            aggregates.temporaryFileBytesCurrent &+= newBytes
        }
        observedTemporaryFiles[identity] = newBytes
        lock.unlock()
    }

    package func recordTemporaryFileRemoval(identity: String, lastKnownBytes: UInt64) {
        lock.lock()
        guard let observedBytes = observedTemporaryFiles.removeValue(forKey: identity) else {
            lock.unlock()
            return
        }
        aggregates.temporaryFilesRemoved &+= 1
        if aggregates.temporaryFilesCurrent > 0 { aggregates.temporaryFilesCurrent -= 1 }
        aggregates.temporaryFileBytesCurrent = aggregates.temporaryFileBytesCurrent > observedBytes
            ? aggregates.temporaryFileBytesCurrent - observedBytes
            : 0
        lock.unlock()
    }

    package func snapshot() -> RuntimeMetricsSnapshot {
        let generatedAt = now()
        lock.lock()
        let metrics = aggregates
        lock.unlock()
        return RuntimeMetricsSnapshot(
            processRole: role,
            processStartedAt: processStartedAt,
            generatedAt: generatedAt,
            metrics: metrics
        )
    }

    package func flushIfDue() {
        flush(force: false)
    }

    package func flushForCleanShutdown() {
        flush(force: true)
    }

    package static func atomicSnapshotWriter(_ data: Data, _ destination: URL) throws {
        let fileManager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let temporary = directory.appendingPathComponent(".runtime-metrics-\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: temporary) }
        try data.write(to: temporary, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try fileManager.moveItem(at: temporary, to: destination)
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    @inline(__always)
    private func mutate(_ body: (inout RuntimeMetricAggregates) -> Void) {
        lock.lock()
        body(&aggregates)
        lock.unlock()
    }

    private func flush(force: Bool) {
        flushLock.lock()
        defer { flushLock.unlock() }
        let generatedAt = now()
        lock.lock()
        guard force || generatedAt.timeIntervalSince(lastFlushAttemptAt) >= interval else {
            lock.unlock()
            return
        }
        lastFlushAttemptAt = generatedAt
        let metrics = aggregates
        lock.unlock()

        let snapshot = RuntimeMetricsSnapshot(
            processRole: role,
            processStartedAt: processStartedAt,
            generatedAt: generatedAt,
            metrics: metrics
        )
        if let data = try? JSONEncoder.runtimeMetrics.encode(snapshot) {
            do {
                try writer(data, destination)
            } catch {
                // Metrics are diagnostic only. Bridge work must continue.
            }
        }
    }
}

private extension JSONEncoder {
    static var runtimeMetrics: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

@inline(__always)
private func nonnegative(_ value: Int) -> UInt64 {
    UInt64(max(0, value))
}

internal func bridgeOwnedTemporaryFileSize(at url: URL) -> UInt64? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
          attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
    return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
}

/// Enumerates only regular files owned beneath a bridge-created temporary
/// directory. The directory itself is not a file gauge entry.
internal func bridgeOwnedTemporaryFiles(in directory: URL) -> [(url: URL, bytes: UInt64)] {
    guard let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
        options: [.skipsHiddenFiles]
    ) else { return [] }
    var files: [(url: URL, bytes: UInt64)] = []
    for case let file as URL in enumerator {
        guard let bytes = bridgeOwnedTemporaryFileSize(at: file) else { continue }
        files.append((file, bytes))
    }
    return files
}

internal func recordBridgeOwnedTemporaryFilesCreated(
    _ files: [(url: URL, bytes: UInt64)],
    metrics: any RuntimeMetricsRecording
) {
    for file in files {
        metrics.recordTemporaryFileWrite(
            identity: file.url.path,
            previousBytes: nil,
            newBytes: file.bytes
        )
    }
}

internal func recordBridgeOwnedTemporaryFilesRemovedIfConfirmed(
    _ files: [(url: URL, bytes: UInt64)],
    metrics: any RuntimeMetricsRecording
) {
    for file in files {
        recordBridgeOwnedTemporaryFileRemovalIfConfirmed(
            at: file.url,
            previousBytes: file.bytes,
            metrics: metrics
        )
    }
}

/// Records only a file that now exists after its owning write succeeded.
/// Paths stay at this boundary and never enter the aggregate recorder.
internal func recordBridgeOwnedTemporaryFileWrite(
    at url: URL,
    previousBytes: UInt64?,
    metrics: any RuntimeMetricsRecording
) {
    guard let newBytes = bridgeOwnedTemporaryFileSize(at: url) else { return }
    metrics.recordTemporaryFileWrite(
        identity: url.path,
        previousBytes: previousBytes,
        newBytes: newBytes
    )
}

/// A failed deletion leaves the file present and therefore leaves gauges
/// unchanged. The decrement occurs only after absence is directly observed.
internal func recordBridgeOwnedTemporaryFileRemovalIfConfirmed(
    at url: URL,
    previousBytes: UInt64,
    metrics: any RuntimeMetricsRecording
) {
    guard !FileManager.default.fileExists(atPath: url.path) else { return }
    metrics.recordTemporaryFileRemoval(
        identity: url.path,
        lastKnownBytes: previousBytes
    )
}
