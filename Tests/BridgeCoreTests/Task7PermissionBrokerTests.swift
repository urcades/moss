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

    @Test("event authority falls back to shadow until durable seven-day evidence is eligible")
    func eventAuthorityGate() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(permissionBrokerEffectiveRuntimeMode(requested: .event, status: nil, now: now) == .shadow)
        var status = task7Status(summary: "eligible")
        status.shadowStartedAt = DateCodec.iso(now.addingTimeInterval(-7 * 24 * 60 * 60))
        status.shadowObservedPrompts = 2_000
        status.shadowMissedPrompts = 1
        status.shadowMissRate = 0.0005
        status.eventAuthorityEligible = true
        #expect(permissionBrokerEffectiveRuntimeMode(requested: .event, status: status, now: now) == .event)
        let admittedEvidence = permissionBrokerShadowSnapshot(from: status)
        let eventScanStatus = permissionBrokerStatus(task7Status(summary: "event scan"), applying: admittedEvidence)
        #expect(permissionBrokerEffectiveRuntimeMode(requested: .event, status: eventScanStatus, now: now) == .event)
        status.shadowMissRate = 0.001
        #expect(permissionBrokerEffectiveRuntimeMode(requested: .event, status: status, now: now) == .shadow)
        #expect(permissionBrokerEffectiveRuntimeMode(requested: .poll, status: nil, now: now) == .poll)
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

        let snapshot = PermissionBrokerShadowTracker(startedAt: clock.now()).snapshot(at: clock.now())
        let complete = permissionBrokerStatus(status, applying: snapshot)
        #expect(coordinator.shouldWrite(complete))
        for _ in 1...20 {
            let rebuilt = permissionBrokerStatus(status, applying: snapshot)
            #expect(!coordinator.shouldWrite(rebuilt))
        }
        status.lastScanAt = DateCodec.iso(Date(timeIntervalSince1970: 5_000))
        #expect(!coordinator.shouldWrite(permissionBrokerStatus(status, applying: snapshot)))
    }

    @Test("unchanged prompt candidates emit at most once per thirty seconds")
    func eventDeduplication() {
        let clock = Task7Clock()
        let deduplicator = PermissionBrokerEventDeduplicator(now: clock.now)

        #expect(deduplicator.shouldReport(fingerprint: "persistent-prompt"))
        for _ in 1...59 {
            clock.advance(seconds: 0.5)
            #expect(!deduplicator.shouldReport(fingerprint: "persistent-prompt"))
        }
        clock.advance(seconds: 0.5)
        #expect(deduplicator.shouldReport(fingerprint: "persistent-prompt"))
        #expect(deduplicator.shouldReport(fingerprint: "changed-prompt"))
        #expect(!deduplicator.shouldReport(fingerprint: "changed-prompt"))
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
        #expect(!shadow.takeDecision(at: 500_000_000).runFullScan)
        #expect(shadow.takeDecision(at: 5_000_000_000).runFullScan)
    }

    @Test("process registry seeds and returns every eligible process for fallback scans")
    func processRegistrySeedAndFallback() {
        let registry = PermissionBrokerProcessRegistry()
        registry.seed([
            PermissionBrokerProcessIdentity(processIdentifier: 42, startIdentity: "first"),
            PermissionBrokerProcessIdentity(processIdentifier: 7, startIdentity: "second"),
        ])

        #expect(registry.processIdentifiersForFallbackScan() == [7, 42])
        #expect(registry.identity(for: 42)?.startIdentity == "first")
    }

    @Test("process registry deduplicates launches and replaces reused process identifiers")
    func processRegistryLaunchAndPIDReuse() {
        let registry = PermissionBrokerProcessRegistry()
        let original = PermissionBrokerProcessIdentity(processIdentifier: 42, startIdentity: "original")
        let reused = PermissionBrokerProcessIdentity(processIdentifier: 42, startIdentity: "reused")

        #expect(registry.register(original) == .inserted)
        #expect(registry.register(original) == .unchanged)
        #expect(registry.register(reused) == .replaced)
        #expect(registry.processIdentifiersForFallbackScan() == [42])
        #expect(registry.identity(for: 42) == reused)
    }

    @Test("process registry ignores stale termination after process identifier reuse")
    func processRegistryTerminationIdentity() {
        let registry = PermissionBrokerProcessRegistry()
        let original = PermissionBrokerProcessIdentity(processIdentifier: 42, startIdentity: "original")
        let reused = PermissionBrokerProcessIdentity(processIdentifier: 42, startIdentity: "reused")
        _ = registry.register(original)
        _ = registry.register(reused)

        #expect(!registry.remove(original))
        #expect(registry.identity(for: 42) == reused)
        #expect(registry.remove(reused))
        #expect(registry.processIdentifiersForFallbackScan().isEmpty)
    }

    @Test("window fingerprints reuse unchanged fallback results and traverse changes")
    func windowFingerprintReuseAndChanges() {
        let clock = Task7MonotonicClock()
        let cache = PermissionBrokerWindowFingerprintCache(now: clock.now)

        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "first") == .traverse)
        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "first") == .reuse)
        clock.advance(seconds: 29)
        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "first") == .reuse)
        clock.advance(seconds: 1)
        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "first") == .traverse)
        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "changed") == .traverse)
        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "changed") == .reuse)
    }

    @Test("window fingerprints always traverse events dialogs and metadata errors")
    func windowFingerprintForcedTraversal() {
        let cache = PermissionBrokerWindowFingerprintCache()
        _ = cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "same")

        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "same", forceTraversal: true) == .traverse)
        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "same", isDialogLike: true) == .traverse)
        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "same", metadataValid: false) == .traverse)
        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "same") == .traverse)
    }

    @Test("window fingerprint invalidation is process-scoped and stale windows are removed")
    func windowFingerprintInvalidation() {
        let cache = PermissionBrokerWindowFingerprintCache()
        _ = cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "a")
        _ = cache.decision(windowKey: "42:2", processIdentifier: 42, fingerprint: "b")
        _ = cache.decision(windowKey: "7:1", processIdentifier: 7, fingerprint: "c")

        cache.retain(windowKeys: ["42:2"], processIdentifier: 42)
        #expect(cache.decision(windowKey: "42:1", processIdentifier: 42, fingerprint: "a") == .traverse)
        #expect(cache.decision(windowKey: "42:2", processIdentifier: 42, fingerprint: "b") == .reuse)
        #expect(cache.decision(windowKey: "7:1", processIdentifier: 7, fingerprint: "c") == .reuse)

        cache.invalidate(processIdentifier: 42)
        #expect(cache.decision(windowKey: "42:2", processIdentifier: 42, fingerprint: "b") == .traverse)
        cache.invalidateAll()
        #expect(cache.decision(windowKey: "7:1", processIdentifier: 7, fingerprint: "c") == .traverse)
    }

    @Test("cached prompt evidence is refreshed before an authoritative action")
    func cachedPromptActionRefresh() {
        #expect(permissionBrokerShouldRefreshCandidate(isCached: true, observationOnly: false))
        #expect(!permissionBrokerShouldRefreshCandidate(isCached: true, observationOnly: true))
        #expect(!permissionBrokerShouldRefreshCandidate(isCached: false, observationOnly: false))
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

        let restarted = PermissionBrokerShadowTracker(
            startedAt: start,
            observedPrompts: 5,
            missedPrompts: 1,
            establishBaselineOnNextFullScan: true
        )
        restarted.recordEventCandidates(["stale"])
        restarted.recordFullScanCandidates(["visible-across-restart"])
        var restartSnapshot = restarted.snapshot(at: start.addingTimeInterval(8 * 24 * 60 * 60))
        #expect(restartSnapshot.observedPrompts == 5)
        #expect(restartSnapshot.missedPrompts == 1)
        restarted.recordFullScanCandidates([])
        restarted.recordEventCandidates(["later"])
        restarted.recordFullScanCandidates(["later"])
        restartSnapshot = restarted.snapshot(at: start.addingTimeInterval(8 * 24 * 60 * 60))
        #expect(restartSnapshot.observedPrompts == 6)
        #expect(restartSnapshot.missedPrompts == 1)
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
        try appendRotatingFile(Data(repeating: 0x78, count: 100), to: log, maximumBytes: 8, generations: 5)
        let activeSize = try #require((try FileManager.default.attributesOfItem(atPath: log.path)[.size]) as? NSNumber)
        #expect(activeSize.intValue <= 8)
    }

    @Test("launchd streams cannot create separate unbounded log files")
    func boundedLaunchdStreams() throws {
        let paths = makeTestRuntimePaths()
        for data in [
            try helperLaunchAgentPlistData(paths: paths, helperExecutable: paths.builtHelperExecutablePath),
            try permissionBrokerLaunchAgentPlistData(paths: paths, brokerExecutable: paths.builtPermissionBrokerExecutablePath)
        ] {
            let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            #expect(plist["StandardOutPath"] as? String == "/dev/null")
            #expect(plist["StandardErrorPath"] as? String == "/dev/null")
        }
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

    @Test("owned artifact retention reports before enforcement and protects references")
    func reportOnlyRetentionAndReferences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("task7-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let oldCandidate = root.appendingPathComponent("old.json")
        let referenced = root.appendingPathComponent("referenced.json")
        let young = root.appendingPathComponent("young.json")
        for file in [oldCandidate, referenced, young] { try Data("x".utf8).write(to: file) }
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: oldCandidate.path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: referenced.path)

        let retention = OwnedArtifactRetention(roots: [root])
        let report = retention.run(mode: .reportOnly, referencedPaths: [referenced.path], now: old.addingTimeInterval(9 * 24 * 60 * 60))
        #expect(report.candidates == 1)
        #expect(report.referencedFiles == 1)
        #expect(report.youngFiles == 1)
        #expect(report.removedFiles == 0)
        #expect(FileManager.default.fileExists(atPath: oldCandidate.path))

        let enforced = retention.run(mode: .enforce, referencedPaths: [referenced.path], now: old.addingTimeInterval(9 * 24 * 60 * 60))
        #expect(enforced.removedFiles == 1)
        #expect(!FileManager.default.fileExists(atPath: oldCandidate.path))
        #expect(FileManager.default.fileExists(atPath: referenced.path))
        #expect(FileManager.default.fileExists(atPath: young.path))
    }

    @Test("owned artifact retention rejects symlinks and path escapes")
    func retentionRejectsSymlinksAndEscapes() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("task7-retention-safety-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("owned")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let outside = parent.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        let link = root.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let escapedRoot = parent.appendingPathComponent("escaped-root")
        try FileManager.default.createSymbolicLink(at: escapedRoot, withDestinationURL: parent)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-9 * 24 * 60 * 60)], ofItemAtPath: outside.path)

        let report = OwnedArtifactRetention(roots: [root, escapedRoot]).run(
            mode: .enforce,
            referencedPaths: [],
            now: now
        )
        #expect(report.rejectedSymlinks == 1)
        #expect(report.rejectedPathEscapes == 1)
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }
}

private final class Task7Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000)
    func now() -> Date { lock.withLock { value } }
    func advance(seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

private final class Task7MonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func now() -> UInt64 { lock.withLock { value } }
    func advance(seconds: UInt64) { lock.withLock { value += seconds * 1_000_000_000 } }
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
