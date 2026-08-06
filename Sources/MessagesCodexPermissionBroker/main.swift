import AppKit
import ApplicationServices
import BridgeCore
import Foundation

@main
struct MessagesCodexPermissionBroker {
    static func main() async {
        let paths = RuntimePaths.current()
        let metrics = RuntimeMetricsRecorder(role: .broker, snapshotDirectory: paths.runtimeMetricsDir)
        RuntimeMetricsRegistry.configure(metrics)
        let stores = RuntimeStores(paths: paths)
        let bridgeConfig = (try? stores.config.load()) ?? defaultBridgeConfig(paths: paths)
        let broker = PermissionBroker(
            paths: paths,
            config: bridgeConfig.effectivePermissionBroker,
            runtimeMode: bridgeConfig.effectivePermissionBrokerMode,
            metrics: metrics
        )
        let termination = RuntimeTerminationController()
        let signalObserver = RuntimeTerminationSignalObserver(termination: termination)
        defer { signalObserver.cancel() }

        await runRuntimeMetricsLifecycle(metrics: metrics) {
            if CommandLine.arguments.contains("--dry-run-scan") {
                broker.scan(dryRun: true)
            } else if CommandLine.arguments.contains("--once") {
                broker.scan(dryRun: false)
            } else {
                await broker.runForever(termination: termination)
            }
        }
    }
}

@MainActor
private final class PermissionBroker {
    private let paths: RuntimePaths
    private let config: PermissionBrokerConfig
    private let runtimeMode: PermissionBrokerRuntimeMode
    private let metrics: any RuntimeMetricsRecording
    private let statusCoordinator = PermissionBrokerStatusCoordinator()
    private var recentActions: [String: Date] = [:]
    private var lastKnownAccessibilityTrusted: Bool?

    init(paths: RuntimePaths, config: PermissionBrokerConfig, runtimeMode: PermissionBrokerRuntimeMode, metrics: any RuntimeMetricsRecording) {
        self.paths = paths
        self.config = config
        self.runtimeMode = runtimeMode
        self.metrics = metrics
    }

    nonisolated func runForever(termination: RuntimeTerminationController) async {
        try? await runOrderlyRuntimeLoop(termination: termination) {
            await MainActor.run {
                autoreleasepool {
                    self.scan(dryRun: false)
                }
                return UInt64(max(self.config.scanIntervalMs, 100)) * 1_000_000
            }
        }
    }

    func scan(dryRun: Bool) {
        var nodesVisited = 0
        var statusWriteAttempts = 0
        var statusWrites = 0
        defer {
            metrics.recordBrokerScan(
                nodesVisited: nodesVisited,
                statusWriteAttempts: statusWriteAttempts,
                statusWrites: statusWrites
            )
            metrics.flushIfDue()
        }
        func persistStatus(_ status: PermissionBrokerStatus) {
            guard statusCoordinator.shouldWrite(status) else { return }
            statusWriteAttempts += 1
            do {
                try writePermissionBrokerStatus(status, paths: paths)
                statusWrites += 1
            } catch {
                // Broker status is diagnostic; the scan continues.
            }
        }
        guard permissionBrokerShouldScanAccessibility(enabled: config.enabled, dryRun: dryRun) else {
            persistStatus(PermissionBrokerStatus(
                running: true,
                accessibilityTrusted: false,
                mode: runtimeMode.rawValue,
                lastScanAt: DateCodec.iso(),
                lastActionAt: nil,
                lastEventId: nil,
                lastSummary: "Permission broker is disabled; Accessibility scanning is off.",
                processId: getpid()
            ))
            return
        }

        let trusted = checkAccessibilityTrust()
        var status = PermissionBrokerStatus(
            running: true,
            accessibilityTrusted: trusted,
            mode: dryRun ? "dryRun" : runtimeMode.rawValue,
            lastScanAt: DateCodec.iso(),
            lastActionAt: nil,
            lastEventId: nil,
            lastSummary: trusted ? "Scanning." : "Accessibility is not granted to Messages Codex Permission Broker.",
            processId: getpid()
        )
        guard trusted else {
            persistStatus(status)
            return
        }

        let candidates = collectPrompts(nodesVisited: &nodesVisited)
        if candidates.isEmpty {
            status.lastSummary = "No permission prompts visible."
            persistStatus(status)
            return
        }

        for candidate in candidates {
            let decision = permissionBrokerDecision(for: candidate.snapshot, config: config)
            let kind = decision.shouldClick ? (dryRun ? "wouldClick" : "clicked") : "ignored"
            var event = PermissionBrokerEvent(
                kind: kind,
                ownerName: candidate.snapshot.ownerName,
                ownerBundleId: candidate.snapshot.ownerBundleId,
                windowTitle: candidate.snapshot.windowTitle,
                promptText: candidate.snapshot.promptText,
                buttonLabel: decision.buttonLabel,
                requesterMatched: decision.requesterMatched,
                actionResult: decision.reason,
                activeJobId: activeJobId()
            )

            if decision.shouldClick, let label = decision.buttonLabel {
                let fingerprint = permissionPromptFingerprint(candidate.snapshot, buttonLabel: label)
                if recentlyClicked(fingerprint) {
                    event.kind = "rateLimited"
                    event.actionResult = "recently clicked this prompt"
                } else if dryRun {
                    event.actionResult = "dry run"
                } else if let button = candidate.buttons.first(where: { $0.label.caseInsensitiveCompare(label) == .orderedSame }) {
                    let result = AXUIElementPerformAction(button.element, kAXPressAction as CFString)
                    if result == .success {
                        recentActions[fingerprint] = Date()
                        event.actionResult = "pressed \(label)"
                        status.lastActionAt = event.timestamp
                    } else {
                        event.kind = "error"
                        event.actionResult = "AX press failed: \(result.rawValue)"
                    }
                } else {
                    event.kind = "error"
                    event.actionResult = "button disappeared before click"
                }
            }

            try? appendPermissionBrokerEvent(event, paths: paths)
            status.lastEventId = event.eventId
            status.lastSummary = "\(event.kind): \(event.ownerName) \(event.windowTitle) \(event.actionResult)"
            persistStatus(status)

            if decision.shouldClick { break }
        }
    }

    /// Checks Accessibility trust at the start of a scan cycle. When untrusted,
    /// the caller skips window enumeration entirely for the cycle. The system
    /// trust prompt is requested only on the transition into the untrusted
    /// state, and the condition is logged only when it changes — never once per
    /// cycle.
    private func checkAccessibilityTrust() -> Bool {
        var trusted = AXIsProcessTrusted()
        if !trusted, lastKnownAccessibilityTrusted != false {
            trusted = requestAccessibilityTrust()
        }
        if trusted != lastKnownAccessibilityTrusted {
            let message = trusted
                ? "accessibility trust granted; window scanning enabled"
                : "accessibility not granted; skipping window scans until granted"
            fputs("MessagesCodexPermissionBroker: \(message)\n", stderr)
            lastKnownAccessibilityTrusted = trusted
        }
        return trusted
    }

    private func activeJobId() -> String? {
        let stores = RuntimeStores(paths: paths)
        return (try? stores.state.load().activeJob?.jobId) ?? nil
    }

    private func recentlyClicked(_ fingerprint: String) -> Bool {
        let cutoff = Date().addingTimeInterval(-30)
        recentActions = recentActions.filter { $0.value > cutoff }
        return recentActions[fingerprint] != nil
    }

    private func collectPrompts(nodesVisited: inout Int) -> [PromptCandidate] {
        NSWorkspace.shared.runningApplications.flatMap { app -> [PromptCandidate] in
            guard !app.isTerminated else { return [] }
            let ownerBundleId = app.bundleIdentifier
            let localizedName = app.localizedName
            guard brokerShouldInspectApp(bundleId: ownerBundleId, localizedName: localizedName, config: config) else { return [] }
            let ownerName = localizedName ?? ownerBundleId ?? "pid \(app.processIdentifier)"
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            let windows = axArray(axApp, kAXWindowsAttribute)
            return windows.compactMap { window in
                promptCandidate(window: window, ownerName: ownerName, ownerBundleId: ownerBundleId, nodesVisited: &nodesVisited)
            }
        }
    }

    private func promptCandidate(window: AXUIElement, ownerName: String, ownerBundleId: String?, nodesVisited: inout Int) -> PromptCandidate? {
        let role = axString(window, kAXRoleAttribute)
        let subrole = axString(window, kAXSubroleAttribute)
        let title = axString(window, kAXTitleAttribute)
        let texts = collectTexts(window, nodesVisited: &nodesVisited)
        let buttons = collectButtons(window)
        let promptText = texts
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .uniqued()
            .joined(separator: "\n")
        let combined = [role, subrole, title, promptText, buttons.map(\.label).joined(separator: " ")].joined(separator: "\n")
        guard !buttons.isEmpty, looksLikePermissionPrompt(combined) || role == "AXDialog" || subrole == "AXDialog" else { return nil }
        let snapshot = PermissionPromptSnapshot(
            ownerName: ownerName,
            ownerBundleId: ownerBundleId,
            windowTitle: title,
            promptText: promptText.isEmpty ? combined : promptText,
            buttonLabels: buttons.map(\.label)
        )
        return PromptCandidate(snapshot: snapshot, buttons: buttons)
    }
}

private func requestAccessibilityTrust() -> Bool {
    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
}

private struct PromptCandidate {
    var snapshot: PermissionPromptSnapshot
    var buttons: [AXButton]
}

private struct AXButton {
    var label: String
    var element: AXUIElement
}

private func collectTexts(_ element: AXUIElement, depth: Int = 0, nodesVisited: inout Int) -> [String] {
    guard depth < 7 else { return [] }
    nodesVisited += 1
    var texts: [String] = []
    for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute] {
        let value = axString(element, attr)
        if !value.isEmpty { texts.append(value) }
    }
    for child in axArray(element, kAXChildrenAttribute) {
        texts += collectTexts(child, depth: depth + 1, nodesVisited: &nodesVisited)
    }
    return texts
}

private func collectButtons(_ element: AXUIElement, depth: Int = 0) -> [AXButton] {
    guard depth < 7 else { return [] }
    var buttons: [AXButton] = []
    if axString(element, kAXRoleAttribute) == "AXButton" {
        let label = axString(element, kAXTitleAttribute)
        if !label.isEmpty {
            buttons.append(AXButton(label: label, element: element))
        }
    }
    for child in axArray(element, kAXChildrenAttribute) {
        buttons += collectButtons(child, depth: depth + 1)
    }
    return buttons
}

private func axArray(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let array = value as? [AXUIElement] else { return [] }
    return array
}

private func axString(_ element: AXUIElement, _ attribute: String) -> String {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let value else { return "" }
    if let string = value as? String { return string }
    if let number = value as? NSNumber { return number.stringValue }
    return ""
}

private extension Array where Element == String {
    func uniqued() -> [String] {
        var seen = Set<String>()
        return filter { seen.insert($0).inserted }
    }
}
