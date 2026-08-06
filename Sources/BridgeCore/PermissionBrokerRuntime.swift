import Foundation

package func permissionBrokerShouldScanAccessibility(enabled: Bool, dryRun: Bool) -> Bool {
    enabled || dryRun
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
