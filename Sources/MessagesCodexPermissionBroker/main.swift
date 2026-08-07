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
        let requestedRuntimeMode = bridgeConfig.effectivePermissionBrokerMode
        let runtimeMode = permissionBrokerEffectiveRuntimeMode(
            requested: requestedRuntimeMode,
            status: readPermissionBrokerStatus(paths: paths)
        )
        let broker = PermissionBroker(
            paths: paths,
            config: bridgeConfig.effectivePermissionBroker,
            runtimeMode: runtimeMode,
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
    private let eventDeduplicator = PermissionBrokerEventDeduplicator()
    private let scheduler: PermissionBrokerEventScheduler
    private let shadowTracker: PermissionBrokerShadowTracker?
    private var currentShadowSnapshot: PermissionBrokerShadowSnapshot?
    private var eventSource: BrokerAccessibilityEventSource?
    private var recentActions: [String: Date] = [:]
    private var lastKnownAccessibilityTrusted: Bool?

    init(paths: RuntimePaths, config: PermissionBrokerConfig, runtimeMode: PermissionBrokerRuntimeMode, metrics: any RuntimeMetricsRecording) {
        self.paths = paths
        self.config = config
        self.runtimeMode = runtimeMode
        self.metrics = metrics
        self.scheduler = PermissionBrokerEventScheduler(
            mode: runtimeMode,
            pollIntervalMilliseconds: config.scanIntervalMs,
            now: DispatchTime.now().uptimeNanoseconds
        )
        let prior = readPermissionBrokerStatus(paths: paths)
        if runtimeMode == .shadow {
            let tracker = PermissionBrokerShadowTracker(
                startedAt: prior?.shadowStartedAt.flatMap(DateCodec.parse) ?? Date(),
                observedPrompts: prior?.shadowObservedPrompts ?? 0,
                missedPrompts: prior?.shadowMissedPrompts ?? 0,
                establishBaselineOnNextFullScan: prior?.shadowStartedAt != nil
            )
            self.shadowTracker = tracker
            self.currentShadowSnapshot = tracker.snapshot()
        } else {
            self.shadowTracker = nil
            self.currentShadowSnapshot = runtimeMode == .event
                ? permissionBrokerShadowSnapshot(from: prior)
                : nil
        }
    }

    nonisolated func runForever(termination: RuntimeTerminationController) async {
        await MainActor.run { self.startEventSourceIfNeeded() }
        try? await runOrderlyRuntimeLoop(termination: termination) {
            await MainActor.run {
                autoreleasepool {
                    let decision = self.scheduler.takeDecision(at: DispatchTime.now().uptimeNanoseconds)
                    var recordedEvents = false
                    if self.runtimeMode != .poll {
                        for processIdentifier in decision.processIdentifiers {
                            let candidates = self.scan(
                                dryRun: false,
                                processIdentifier: processIdentifier,
                                observationOnly: self.runtimeMode == .shadow,
                                receivedEvents: recordedEvents ? 0 : decision.receivedEventCount
                            )
                            self.shadowTracker?.recordEventCandidates(candidates)
                            recordedEvents = true
                        }
                    }
                    if decision.runFullScan {
                        let candidates = self.scan(
                            dryRun: false,
                            receivedEvents: recordedEvents ? 0 : decision.receivedEventCount
                        )
                        if let shadowTracker = self.shadowTracker {
                            shadowTracker.recordFullScanCandidates(candidates)
                            self.persistShadowStatus(shadowTracker.snapshot())
                        }
                        recordedEvents = true
                    }
                    if !recordedEvents, decision.receivedEventCount > 0 {
                        self.metrics.recordBrokerScan(nodesVisited: 0, receivedEvents: decision.receivedEventCount)
                    }
                }
                return PermissionBrokerEventScheduler.coalescingNanoseconds
            }
        }
        await MainActor.run { self.stopEventSource() }
    }

    @discardableResult
    func scan(
        dryRun: Bool,
        processIdentifier: Int32? = nil,
        observationOnly: Bool = false,
        receivedEvents: Int = 0
    ) -> Set<String> {
        var nodesVisited = 0
        var statusWriteAttempts = 0
        var statusWrites = 0
        defer {
            metrics.recordBrokerScan(
                nodesVisited: nodesVisited,
                receivedEvents: receivedEvents,
                statusWriteAttempts: statusWriteAttempts,
                statusWrites: statusWrites
            )
            metrics.flushIfDue()
        }
        func persistStatus(_ status: PermissionBrokerStatus) {
            let completeStatus = permissionBrokerStatus(status, applying: currentShadowSnapshot)
            guard statusCoordinator.shouldWrite(completeStatus) else { return }
            statusWriteAttempts += 1
            do {
                try writePermissionBrokerStatus(completeStatus, paths: paths)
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
            return []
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
            return []
        }

        let candidates = collectPrompts(processIdentifier: processIdentifier, nodesVisited: &nodesVisited)
        let fingerprints = Set(candidates.map { permissionPromptFingerprint($0.snapshot, buttonLabel: nil) })
        if observationOnly { return fingerprints }
        if candidates.isEmpty {
            status.lastSummary = "No permission prompts visible."
            persistStatus(status)
            return []
        }

        for candidate in candidates {
            let decision = permissionBrokerDecision(for: candidate.snapshot, config: config)
            let eventFingerprint = permissionPromptFingerprint(candidate.snapshot, buttonLabel: decision.buttonLabel)
            guard eventDeduplicator.shouldReport(fingerprint: eventFingerprint) else { continue }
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
        return fingerprints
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
            let line = "MessagesCodexPermissionBroker: \(message)"
            fputs("\(line)\n", stderr)
            try? appendRotatingFile(
                Data("\(DateCodec.iso()) \(line)\n".utf8),
                to: paths.logsDir.appendingPathComponent("permission-broker.log")
            )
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

    private func collectPrompts(processIdentifier: Int32?, nodesVisited: inout Int) -> [PromptCandidate] {
        NSWorkspace.shared.runningApplications.flatMap { app -> [PromptCandidate] in
            guard !app.isTerminated else { return [] }
            if let processIdentifier, app.processIdentifier != processIdentifier { return [] }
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

    private func startEventSourceIfNeeded() {
        guard permissionBrokerShouldObserveEvents(enabled: config.enabled, mode: runtimeMode), eventSource == nil else { return }
        let source = BrokerAccessibilityEventSource(config: config, scheduler: scheduler)
        source.start()
        eventSource = source
    }

    private func stopEventSource() {
        eventSource?.stop()
        eventSource = nil
    }

    private func persistShadowStatus(_ snapshot: PermissionBrokerShadowSnapshot) {
        currentShadowSnapshot = snapshot
        guard var status = readPermissionBrokerStatus(paths: paths) else { return }
        status = permissionBrokerStatus(status, applying: snapshot)
        guard statusCoordinator.shouldWrite(status) else { return }
        let attempted = true
        let written = (try? writePermissionBrokerStatus(status, paths: paths)) != nil
        metrics.recordBrokerScan(
            nodesVisited: 0,
            receivedEvents: 0,
            statusWriteAttempts: attempted ? 1 : 0,
            statusWrites: written ? 1 : 0
        )
    }

    private func promptCandidate(window: AXUIElement, ownerName: String, ownerBundleId: String?, nodesVisited: inout Int) -> PromptCandidate? {
        let role = axString(window, kAXRoleAttribute)
        let subrole = axString(window, kAXSubroleAttribute)
        let title = axString(window, kAXTitleAttribute)
        let contents = collectPromptContents(window, nodesVisited: &nodesVisited)
        let texts = contents.texts
        let buttons = contents.buttons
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

private final class BrokerAXRegistration {
    let processIdentifier: Int32
    let scheduler: PermissionBrokerEventScheduler
    init(processIdentifier: Int32, scheduler: PermissionBrokerEventScheduler) {
        self.processIdentifier = processIdentifier
        self.scheduler = scheduler
    }
}

private let brokerAXObserverCallback: AXObserverCallback = { _, _, _, context in
    guard let context else { return }
    let registration = Unmanaged<BrokerAXRegistration>.fromOpaque(context).takeUnretainedValue()
    registration.scheduler.recordEvent(
        processIdentifier: registration.processIdentifier,
        at: DispatchTime.now().uptimeNanoseconds
    )
}

@MainActor
private final class BrokerAccessibilityEventSource {
    private let config: PermissionBrokerConfig
    private let scheduler: PermissionBrokerEventScheduler
    private var observers: [Int32: AXObserver] = [:]
    private var registrations: [Int32: BrokerAXRegistration] = [:]
    private var workspaceToken: NSObjectProtocol?
    private var terminationToken: NSObjectProtocol?

    init(config: PermissionBrokerConfig, scheduler: PermissionBrokerEventScheduler) {
        self.config = config
        self.scheduler = scheduler
    }

    func start() {
        for application in NSWorkspace.shared.runningApplications { install(application) }
        workspaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.install(application) }
        }
        terminationToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.remove(processIdentifier: application.processIdentifier) }
        }
    }

    func stop() {
        if let workspaceToken { NSWorkspace.shared.notificationCenter.removeObserver(workspaceToken) }
        if let terminationToken { NSWorkspace.shared.notificationCenter.removeObserver(terminationToken) }
        workspaceToken = nil
        terminationToken = nil
        for pid in Array(observers.keys) { remove(processIdentifier: pid) }
    }

    private func install(_ application: NSRunningApplication) {
        let pid = application.processIdentifier
        guard pid > 0, observers[pid] == nil, !application.isTerminated,
              brokerShouldInspectApp(bundleId: application.bundleIdentifier, localizedName: application.localizedName, config: config) else { return }
        var observer: AXObserver?
        guard AXObserverCreate(pid, brokerAXObserverCallback, &observer) == .success, let observer else { return }
        let registration = BrokerAXRegistration(processIdentifier: pid, scheduler: scheduler)
        let context = Unmanaged.passUnretained(registration).toOpaque()
        let applicationElement = AXUIElementCreateApplication(pid)
        var registered = false
        for notification in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification] {
            if AXObserverAddNotification(observer, applicationElement, notification as CFString, context) == .success {
                registered = true
            }
        }
        guard registered else { return }
        registrations[pid] = registration
        observers[pid] = observer
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        scheduler.recordEvent(processIdentifier: pid, at: DispatchTime.now().uptimeNanoseconds)
    }

    private func remove(processIdentifier: Int32) {
        if let observer = observers.removeValue(forKey: processIdentifier) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        registrations.removeValue(forKey: processIdentifier)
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

private func collectPromptContents(
    _ element: AXUIElement,
    depth: Int = 0,
    nodesVisited: inout Int
) -> (texts: [String], buttons: [AXButton]) {
    guard depth < 7 else { return ([], []) }
    nodesVisited += 1
    var texts: [String] = []
    var buttons: [AXButton] = []
    let contents = axPromptNodeContents(element)
    let attributes = contents.strings
    let title = attributes[0]
    texts.append(contentsOf: attributes.prefix(4).filter { !$0.isEmpty })
    if attributes[4] == "AXButton" {
        if !title.isEmpty {
            buttons.append(AXButton(label: title, element: element))
        }
    }
    for child in contents.children {
        let childContents = collectPromptContents(child, depth: depth + 1, nodesVisited: &nodesVisited)
        texts += childContents.texts
        buttons += childContents.buttons
    }
    return (texts, buttons)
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

private func axStrings(_ element: AXUIElement, _ attributes: [String]) -> [String] {
    var copiedValues: CFArray?
    let result = AXUIElementCopyMultipleAttributeValues(
        element,
        attributes as CFArray,
        AXCopyMultipleAttributeOptions(),
        &copiedValues
    )
    guard result == .success,
          let values = copiedValues as? [Any],
          values.count == attributes.count else {
        return attributes.map { axString(element, $0) }
    }
    return values.map { value in
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }
}

private struct AXPromptNodeContents {
    var strings: [String]
    var children: [AXUIElement]
}

private func axPromptNodeContents(_ element: AXUIElement) -> AXPromptNodeContents {
    let stringAttributes = [
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXHelpAttribute,
        kAXRoleAttribute,
    ]
    let attributes = stringAttributes + [kAXChildrenAttribute]
    var copiedValues: CFArray?
    let result = AXUIElementCopyMultipleAttributeValues(
        element,
        attributes as CFArray,
        AXCopyMultipleAttributeOptions(),
        &copiedValues
    )
    guard result == .success,
          let values = copiedValues as? [Any],
          values.count == attributes.count else {
        return AXPromptNodeContents(
            strings: axStrings(element, stringAttributes),
            children: axArray(element, kAXChildrenAttribute)
        )
    }
    let strings = values.prefix(stringAttributes.count).map { value -> String in
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }
    return AXPromptNodeContents(
        strings: strings,
        children: values.last as? [AXUIElement] ?? []
    )
}

private extension Array where Element == String {
    func uniqued() -> [String] {
        var seen = Set<String>()
        return filter { seen.insert($0).inserted }
    }
}
