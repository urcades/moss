import Foundation

package func permissionBrokerShouldScanAccessibility(enabled: Bool, dryRun: Bool) -> Bool {
    enabled || dryRun
}

package func permissionBrokerShouldObserveEvents(enabled: Bool, mode: PermissionBrokerRuntimeMode) -> Bool {
    enabled && mode != .poll
}

package struct PermissionBrokerScheduleDecision: Equatable, Sendable {
    package var runFullScan: Bool
    package var processIdentifiers: [Int32]
    package var receivedEventCount: Int
}

package final class PermissionBrokerEventScheduler: @unchecked Sendable {
    package static let coalescingNanoseconds: UInt64 = 100_000_000
    package static let fallbackNanoseconds: UInt64 = 5_000_000_000

    private let lock = NSLock()
    private let mode: PermissionBrokerRuntimeMode
    private let fullScanInterval: UInt64
    private var nextFullScanAt: UInt64
    private var pending: [Int32: UInt64] = [:]
    private var receivedEventCount = 0

    package init(mode: PermissionBrokerRuntimeMode, pollIntervalMilliseconds: Int, now: UInt64) {
        self.mode = mode
        fullScanInterval = mode == .event
            ? Self.fallbackNanoseconds
            : UInt64(max(100, pollIntervalMilliseconds)) * 1_000_000
        nextFullScanAt = now
    }

    package func recordEvent(processIdentifier: Int32, at timestamp: UInt64) {
        guard processIdentifier > 0, mode != .poll else { return }
        lock.withLock {
            pending[processIdentifier] = min(pending[processIdentifier] ?? timestamp, timestamp)
            receivedEventCount += 1
        }
    }

    package func takeDecision(at timestamp: UInt64) -> PermissionBrokerScheduleDecision {
        lock.withLock {
            let runFullScan = timestamp >= nextFullScanAt
            if runFullScan { nextFullScanAt = timestamp &+ fullScanInterval }
            let ready = pending.compactMap { processIdentifier, firstSeen -> Int32? in
                timestamp &- min(timestamp, firstSeen) >= Self.coalescingNanoseconds ? processIdentifier : nil
            }.sorted()
            for processIdentifier in ready { pending.removeValue(forKey: processIdentifier) }
            let events = receivedEventCount
            receivedEventCount = 0
            return PermissionBrokerScheduleDecision(
                runFullScan: runFullScan,
                processIdentifiers: ready,
                receivedEventCount: events
            )
        }
    }
}

package final class PermissionBrokerStatusCoordinator: @unchecked Sendable {
    package static let heartbeatInterval: TimeInterval = 30

    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private let heartbeatInterval: TimeInterval
    private var lastWrittenStatus: PermissionBrokerStatus?
    private var lastWrittenAt: Date?

    package init(
        heartbeatInterval: TimeInterval = PermissionBrokerStatusCoordinator.heartbeatInterval,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.heartbeatInterval = heartbeatInterval
        self.now = now
    }

    package func shouldWrite(_ status: PermissionBrokerStatus) -> Bool {
        lock.withLock {
            let timestamp = now()
            let changed = lastWrittenStatus.map { !permissionBrokerStatusSemanticallyEqual($0, status) } ?? true
            let heartbeatDue = lastWrittenAt.map { timestamp.timeIntervalSince($0) >= heartbeatInterval } ?? true
            guard changed || heartbeatDue else { return false }
            lastWrittenStatus = status
            lastWrittenAt = timestamp
            return true
        }
    }
}

package func permissionBrokerStatusSemanticallyEqual(
    _ lhs: PermissionBrokerStatus,
    _ rhs: PermissionBrokerStatus
) -> Bool {
    lhs.running == rhs.running &&
        lhs.accessibilityTrusted == rhs.accessibilityTrusted &&
        lhs.mode == rhs.mode &&
        lhs.lastActionAt == rhs.lastActionAt &&
        lhs.lastEventId == rhs.lastEventId &&
        lhs.lastSummary == rhs.lastSummary &&
        lhs.processId == rhs.processId
}
