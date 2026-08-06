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
