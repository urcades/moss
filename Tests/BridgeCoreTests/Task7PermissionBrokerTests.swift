@testable import BridgeCore
import Foundation
import Testing

@Suite("Task 7 permission broker runtime", .serialized)
struct Task7PermissionBrokerTests {
    @Test("broker runtime mode defaults to poll and validates explicit modes")
    func modeCompatibility() throws {
        let paths = makeTestRuntimePaths()
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        #expect(config.effectivePermissionBrokerMode == .poll)
        for mode in ["poll", "shadow", "event"] {
            config.permissionBrokerMode = mode
            try validateConfig(config)
            #expect(config.effectivePermissionBrokerMode.rawValue == mode)
        }
        config.permissionBrokerMode = "automatic"
        #expect(throws: StoreError.self) { try validateConfig(config) }
    }

    @Test("disabled broker performs no Accessibility scan")
    func disabledScanGate() {
        #expect(!permissionBrokerShouldScanAccessibility(enabled: false, dryRun: false))
        #expect(permissionBrokerShouldScanAccessibility(enabled: true, dryRun: false))
        #expect(permissionBrokerShouldScanAccessibility(enabled: false, dryRun: true))
        #expect(!permissionBrokerShouldObserveEvents(enabled: false, mode: .event))
        #expect(!permissionBrokerShouldObserveEvents(enabled: true, mode: .poll))
        #expect(permissionBrokerShouldObserveEvents(enabled: true, mode: .shadow))
        #expect(permissionBrokerShouldObserveEvents(enabled: true, mode: .event))
    }

    @Test("status writes occur on semantic change or thirty-second heartbeat only")
    func statusWriteThrottle() {
        let clock = Task7Clock()
        let coordinator = PermissionBrokerStatusCoordinator(now: clock.now)
        var status = task7Status(summary: "idle")
        #expect(coordinator.shouldWrite(status))

        var unchangedWrites = 0
        for _ in 1...60 {
            clock.advance(seconds: 1)
            if coordinator.shouldWrite(status) { unchangedWrites += 1 }
        }
        #expect(unchangedWrites == 2)

        status.lastSummary = "prompt visible"
        #expect(coordinator.shouldWrite(status))
        #expect(!coordinator.shouldWrite(status))
        status.lastScanAt = DateCodec.iso(Date(timeIntervalSince1970: 5_000))
        #expect(!coordinator.shouldWrite(status))
    }

    @Test("event scheduler coalesces by process and bounds fallback scans")
    func eventScheduler() {
        let scheduler = PermissionBrokerEventScheduler(mode: .event, pollIntervalMilliseconds: 500, now: 0)
        #expect(scheduler.takeDecision(at: 0).runFullScan)
        scheduler.recordEvent(processIdentifier: 42, at: 10)
        scheduler.recordEvent(processIdentifier: 42, at: 20)
        scheduler.recordEvent(processIdentifier: 7, at: 30)
        let beforeWindow = scheduler.takeDecision(at: 99_999_999)
        #expect(beforeWindow.processIdentifiers.isEmpty)
        #expect(beforeWindow.receivedEventCount == 3)
        let coalesced = scheduler.takeDecision(at: 100_000_030)
        #expect(coalesced.processIdentifiers == [7, 42])
        #expect(coalesced.receivedEventCount == 0)

        var fallbackScans = 0
        for tenth in 1...600 {
            if scheduler.takeDecision(at: UInt64(tenth) * 100_000_000).runFullScan { fallbackScans += 1 }
        }
        #expect(fallbackScans == 12)
    }

    @Test("poll ignores events while shadow keeps poll authority and event observations")
    func compatibilitySchedules() {
        let poll = PermissionBrokerEventScheduler(mode: .poll, pollIntervalMilliseconds: 500, now: 0)
        _ = poll.takeDecision(at: 0)
        poll.recordEvent(processIdentifier: 9, at: 1)
        #expect(poll.takeDecision(at: 100_000_001).processIdentifiers.isEmpty)
        #expect(poll.takeDecision(at: 500_000_000).runFullScan)

        let shadow = PermissionBrokerEventScheduler(mode: .shadow, pollIntervalMilliseconds: 500, now: 0)
        #expect(shadow.takeDecision(at: 0).runFullScan)
        shadow.recordEvent(processIdentifier: 9, at: 1)
        #expect(shadow.takeDecision(at: 100_000_001).processIdentifiers == [9])
        #expect(shadow.takeDecision(at: 500_000_000).runFullScan)
    }

    @Test("shadow tracker counts prompt episodes and gates event authority for seven days")
    func shadowMissGate() {
        let start = Date(timeIntervalSince1970: 1_000)
        let tracker = PermissionBrokerShadowTracker(startedAt: start)
        tracker.recordEventCandidates(["seen"])
        tracker.recordFullScanCandidates(["seen", "missed"])
        tracker.recordFullScanCandidates(["seen", "missed"])
        var snapshot = tracker.snapshot(at: start.addingTimeInterval(6 * 24 * 60 * 60))
        #expect(snapshot.observedPrompts == 2)
        #expect(snapshot.missedPrompts == 1)
        #expect(snapshot.missRate == 0.5)
        #expect(!snapshot.eventAuthorityEligible)

        let eligible = PermissionBrokerShadowTracker(startedAt: start)
        for index in 0..<1_001 {
            let fingerprint = "prompt-\(index)"
            eligible.recordEventCandidates([fingerprint])
            eligible.recordFullScanCandidates([fingerprint])
            eligible.recordFullScanCandidates([])
        }
        snapshot = eligible.snapshot(at: start.addingTimeInterval(7 * 24 * 60 * 60))
        #expect(snapshot.missRate == 0)
        #expect(snapshot.eventAuthorityEligible)

        let resumed = PermissionBrokerShadowTracker(
            startedAt: snapshot.startedAt,
            observedPrompts: snapshot.observedPrompts,
            missedPrompts: snapshot.missedPrompts
        ).snapshot(at: start.addingTimeInterval(8 * 24 * 60 * 60))
        #expect(resumed == snapshot)
    }

    @Test("owned logs rotate to five generations and tails read from the end")
    func boundedLogsAndTail() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("task7-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("broker.log")
        for index in 0..<30 {
            try appendRotatingFile(Data("\(index)\n".utf8), to: log, maximumBytes: 8, generations: 5)
        }
        #expect(FileManager.default.fileExists(atPath: log.path))
        for generation in 1...5 {
            #expect(FileManager.default.fileExists(atPath: log.path + ".\(generation)"))
        }
        #expect(!FileManager.default.fileExists(atPath: log.path + ".6"))
        #expect(try tailTextLines(from: log, maximumBytes: 5).last == "29")
    }

    @Test("recent broker events span rotated files in chronological order")
    func rotatedEventTail() throws {
        let paths = makeTestRuntimePaths()
        try FileManager.default.createDirectory(at: paths.permissionBrokerDir, withIntermediateDirectories: true)
        let older = PermissionBrokerEvent(kind: "older", ownerName: "A", ownerBundleId: nil, windowTitle: "", promptText: "", buttonLabel: nil, requesterMatched: nil, actionResult: "", activeJobId: nil)
        let newer = PermissionBrokerEvent(kind: "newer", ownerName: "B", ownerBundleId: nil, windowTitle: "", promptText: "", buttonLabel: nil, requesterMatched: nil, actionResult: "", activeJobId: nil)
        try JSONEncoder().encode(older).appendingNewline().write(to: URL(fileURLWithPath: paths.permissionBrokerEventsPath.path + ".1"))
        try JSONEncoder().encode(newer).appendingNewline().write(to: paths.permissionBrokerEventsPath)
        #expect(recentPermissionBrokerEvents(paths: paths, limit: 2).map(\.kind) == ["older", "newer"])
    }
}

private final class Task7Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000)
    func now() -> Date { lock.withLock { value } }
    func advance(seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

private func task7Status(summary: String) -> PermissionBrokerStatus {
    PermissionBrokerStatus(
        running: true,
        accessibilityTrusted: true,
        mode: "poll",
        lastScanAt: DateCodec.iso(Date(timeIntervalSince1970: 1_000)),
        lastActionAt: nil,
        lastEventId: nil,
        lastSummary: summary,
        processId: 42
    )
}

private extension Data {
    func appendingNewline() -> Data {
        var copy = self
        copy.append(0x0A)
        return copy
    }
}
