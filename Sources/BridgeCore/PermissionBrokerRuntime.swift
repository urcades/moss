import Foundation

package func permissionBrokerShouldScanAccessibility(enabled: Bool, dryRun: Bool) -> Bool {
    enabled || dryRun
}

package func permissionBrokerShouldObserveEvents(enabled: Bool, mode: PermissionBrokerRuntimeMode) -> Bool {
    enabled && mode != .poll
}

package func permissionBrokerEffectiveRuntimeMode(
    requested: PermissionBrokerRuntimeMode,
    status: PermissionBrokerStatus?,
    now: Date = Date()
) -> PermissionBrokerRuntimeMode {
    guard requested == .event else { return requested }
    guard let status,
          status.eventAuthorityEligible == true,
          let startedAt = DateCodec.parse(status.shadowStartedAt),
          now.timeIntervalSince(startedAt) >= PermissionBrokerShadowTracker.requiredDuration,
          (status.shadowObservedPrompts ?? 0) > 0,
          let missRate = status.shadowMissRate,
          missRate < PermissionBrokerShadowTracker.maximumMissRate else {
        return .shadow
    }
    return .event
}

package func permissionBrokerStatus(
    _ status: PermissionBrokerStatus,
    applying snapshot: PermissionBrokerShadowSnapshot?
) -> PermissionBrokerStatus {
    guard let snapshot else { return status }
    var result = status
    result.shadowStartedAt = DateCodec.iso(snapshot.startedAt)
    result.shadowObservedPrompts = snapshot.observedPrompts
    result.shadowMissedPrompts = snapshot.missedPrompts
    result.shadowMissRate = snapshot.missRate
    result.eventAuthorityEligible = snapshot.eventAuthorityEligible
    return result
}

package func permissionBrokerShadowSnapshot(from status: PermissionBrokerStatus?) -> PermissionBrokerShadowSnapshot? {
    guard let status,
          let startedAt = DateCodec.parse(status.shadowStartedAt),
          let observedPrompts = status.shadowObservedPrompts,
          let missedPrompts = status.shadowMissedPrompts,
          let missRate = status.shadowMissRate,
          let eventAuthorityEligible = status.eventAuthorityEligible else { return nil }
    return PermissionBrokerShadowSnapshot(
        startedAt: startedAt,
        observedPrompts: observedPrompts,
        missedPrompts: missedPrompts,
        missRate: missRate,
        eventAuthorityEligible: eventAuthorityEligible
    )
}

package struct PermissionBrokerScheduleDecision: Equatable, Sendable {
    package var runFullScan: Bool
    package var processIdentifiers: [Int32]
    package var receivedEventCount: Int
}

package struct PermissionBrokerProcessIdentity: Hashable, Sendable {
    package var processIdentifier: Int32
    package var startIdentity: String

    package init(processIdentifier: Int32, startIdentity: String) {
        self.processIdentifier = processIdentifier
        self.startIdentity = startIdentity
    }
}

package enum PermissionBrokerProcessRegistration: Equatable, Sendable {
    case inserted
    case unchanged
    case replaced
}

package final class PermissionBrokerProcessRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var identities: [Int32: PermissionBrokerProcessIdentity] = [:]

    package init() {}

    package func seed(_ processes: [PermissionBrokerProcessIdentity]) {
        lock.withLock {
            identities = Dictionary(uniqueKeysWithValues: processes.map { ($0.processIdentifier, $0) })
        }
    }

    package func register(_ process: PermissionBrokerProcessIdentity) -> PermissionBrokerProcessRegistration {
        lock.withLock {
            if identities[process.processIdentifier] == process { return .unchanged }
            let result: PermissionBrokerProcessRegistration = identities[process.processIdentifier] == nil ? .inserted : .replaced
            identities[process.processIdentifier] = process
            return result
        }
    }

    package func remove(_ process: PermissionBrokerProcessIdentity) -> Bool {
        lock.withLock {
            guard identities[process.processIdentifier] == process else { return false }
            identities.removeValue(forKey: process.processIdentifier)
            return true
        }
    }

    package func identity(for processIdentifier: Int32) -> PermissionBrokerProcessIdentity? {
        lock.withLock { identities[processIdentifier] }
    }

    package func processIdentifiersForFallbackScan() -> [Int32] {
        lock.withLock { identities.keys.sorted() }
    }
}

package enum PermissionBrokerWindowScanDecision: Equatable, Sendable {
    case traverse
    case reuse
}

package final class PermissionBrokerWindowFingerprintCache: @unchecked Sendable {
    private static let maximumReuseNanoseconds: UInt64 = 30_000_000_000

    private struct Entry {
        var processIdentifier: Int32
        var fingerprint: String
        var lastTraversedAt: UInt64
    }

    private let lock = NSLock()
    private let now: @Sendable () -> UInt64
    private var entries: [String: Entry] = [:]

    package init(now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.now = now
    }

    package func decision(
        windowKey: String,
        processIdentifier: Int32,
        fingerprint: String,
        forceTraversal: Bool = false,
        isDialogLike: Bool = false,
        metadataValid: Bool = true
    ) -> PermissionBrokerWindowScanDecision {
        lock.withLock {
            guard metadataValid else {
                entries.removeValue(forKey: windowKey)
                return .traverse
            }
            let timestamp = now()
            let prior = entries[windowKey]
            let unchanged = prior.map {
                $0.processIdentifier == processIdentifier && $0.fingerprint == fingerprint
            } ?? false
            let expired = prior.map {
                timestamp &- min(timestamp, $0.lastTraversedAt) >= Self.maximumReuseNanoseconds
            } ?? true
            let shouldTraverse = forceTraversal || isDialogLike || !unchanged || expired
            if shouldTraverse {
                entries[windowKey] = Entry(
                    processIdentifier: processIdentifier,
                    fingerprint: fingerprint,
                    lastTraversedAt: timestamp
                )
            }
            return shouldTraverse ? .traverse : .reuse
        }
    }

    package func retain(windowKeys: Set<String>, processIdentifier: Int32) {
        lock.withLock {
            entries = entries.filter { key, entry in
                entry.processIdentifier != processIdentifier || windowKeys.contains(key)
            }
        }
    }

    package func invalidate(processIdentifier: Int32) {
        lock.withLock {
            entries = entries.filter { $0.value.processIdentifier != processIdentifier }
        }
    }

    package func invalidateAll() {
        lock.withLock { entries.removeAll() }
    }
}

package func permissionBrokerShouldRefreshCandidate(isCached: Bool, observationOnly: Bool) -> Bool {
    isCached && !observationOnly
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
        fullScanInterval = mode == .poll
            ? UInt64(max(100, pollIntervalMilliseconds)) * 1_000_000
            : Self.fallbackNanoseconds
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

package final class PermissionBrokerEventDeduplicator: @unchecked Sendable {
    package static let repeatInterval: TimeInterval = 30

    private let lock = NSLock()
    private let repeatInterval: TimeInterval
    private let now: @Sendable () -> Date
    private var lastReportedAt: [String: Date] = [:]

    package init(
        repeatInterval: TimeInterval = PermissionBrokerEventDeduplicator.repeatInterval,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.repeatInterval = repeatInterval
        self.now = now
    }

    package func shouldReport(fingerprint: String) -> Bool {
        lock.withLock {
            let timestamp = now()
            if let prior = lastReportedAt[fingerprint], timestamp.timeIntervalSince(prior) < repeatInterval {
                return false
            }
            lastReportedAt = lastReportedAt.filter { timestamp.timeIntervalSince($0.value) < repeatInterval }
            lastReportedAt[fingerprint] = timestamp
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
        lhs.processId == rhs.processId &&
        lhs.shadowStartedAt == rhs.shadowStartedAt &&
        lhs.shadowObservedPrompts == rhs.shadowObservedPrompts &&
        lhs.shadowMissedPrompts == rhs.shadowMissedPrompts &&
        lhs.shadowMissRate == rhs.shadowMissRate &&
        lhs.eventAuthorityEligible == rhs.eventAuthorityEligible
}

package struct PermissionBrokerShadowSnapshot: Equatable, Sendable {
    package var startedAt: Date
    package var observedPrompts: Int
    package var missedPrompts: Int
    package var missRate: Double
    package var eventAuthorityEligible: Bool
}

package final class PermissionBrokerShadowTracker: @unchecked Sendable {
    package static let requiredDuration: TimeInterval = 7 * 24 * 60 * 60
    package static let maximumMissRate = 0.001

    private let lock = NSLock()
    private let startedAt: Date
    private var eventCandidates: Set<String> = []
    private var priorFullCandidates: Set<String> = []
    private var establishBaselineOnNextFullScan: Bool
    private var observedPrompts = 0
    private var missedPrompts = 0

    package init(startedAt: Date = Date(), observedPrompts: Int = 0, missedPrompts: Int = 0, establishBaselineOnNextFullScan: Bool = false) {
        self.startedAt = startedAt
        self.observedPrompts = max(0, observedPrompts)
        self.missedPrompts = min(max(0, missedPrompts), max(0, observedPrompts))
        self.establishBaselineOnNextFullScan = establishBaselineOnNextFullScan
    }

    package func recordEventCandidates(_ candidates: Set<String>) {
        lock.withLock { eventCandidates.formUnion(candidates) }
    }

    package func recordFullScanCandidates(_ candidates: Set<String>) {
        lock.withLock {
            if establishBaselineOnNextFullScan {
                priorFullCandidates = candidates
                eventCandidates.removeAll()
                establishBaselineOnNextFullScan = false
                return
            }
            let newlyVisible = candidates.subtracting(priorFullCandidates)
            observedPrompts += newlyVisible.count
            missedPrompts += newlyVisible.subtracting(eventCandidates).count
            eventCandidates.removeAll()
            priorFullCandidates = candidates
        }
    }

    package func snapshot(at now: Date = Date()) -> PermissionBrokerShadowSnapshot {
        lock.withLock {
            let rate = observedPrompts == 0 ? 0 : Double(missedPrompts) / Double(observedPrompts)
            return PermissionBrokerShadowSnapshot(
                startedAt: startedAt,
                observedPrompts: observedPrompts,
                missedPrompts: missedPrompts,
                missRate: rate,
                eventAuthorityEligible: now.timeIntervalSince(startedAt) >= Self.requiredDuration && observedPrompts > 0 && rate < Self.maximumMissRate
            )
        }
    }
}
