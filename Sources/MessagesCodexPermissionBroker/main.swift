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
    private let windowFingerprintCache = PermissionBrokerWindowFingerprintCache()
    private let scheduler: PermissionBrokerEventScheduler
    private let shadowTracker: PermissionBrokerShadowTracker?
    private var currentShadowSnapshot: PermissionBrokerShadowSnapshot?
    private var eventSource: BrokerAccessibilityEventSource?
    private var recentActions: [String: Date] = [:]
    private var cachedWindowEvidence: [String: CachedPromptEvidence] = [:]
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

        let candidates = collectPrompts(
            processIdentifier: processIdentifier,
            observationOnly: observationOnly,
            nodesVisited: &nodesVisited
        )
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
            windowFingerprintCache.invalidateAll()
            cachedWindowEvidence.removeAll()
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

    private func collectPrompts(
        processIdentifier: Int32?,
        observationOnly: Bool,
        nodesVisited: inout Int
    ) -> [PromptCandidate] {
        let applications = eventSource?.applications(processIdentifier: processIdentifier)
            ?? NSWorkspace.shared.runningApplications.filter { app in
                !app.isTerminated && (processIdentifier == nil || app.processIdentifier == processIdentifier)
            }
        return applications.flatMap { app -> [PromptCandidate] in
            let ownerBundleId = app.bundleIdentifier
            let localizedName = app.localizedName
            guard brokerShouldInspectApp(bundleId: ownerBundleId, localizedName: localizedName, config: config) else { return [] }
            let ownerName = localizedName ?? ownerBundleId ?? "pid \(app.processIdentifier)"
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            let windows = axArray(axApp, kAXWindowsAttribute)
            let windowKeys = Set(windows.map { brokerWindowKey($0, processIdentifier: app.processIdentifier) })
            if processIdentifier == nil {
                windowFingerprintCache.retain(windowKeys: windowKeys, processIdentifier: app.processIdentifier)
                cachedWindowEvidence = cachedWindowEvidence.filter {
                    $0.value.processIdentifier != app.processIdentifier || windowKeys.contains($0.key)
                }
            }
            return windows.compactMap { window in
                promptCandidate(
                    window: window,
                    processIdentifier: app.processIdentifier,
                    ownerName: ownerName,
                    ownerBundleId: ownerBundleId,
                    forceTraversal: processIdentifier != nil || runtimeMode == .poll,
                    observationOnly: observationOnly,
                    nodesVisited: &nodesVisited
                )
            }
        }
    }

    private func startEventSourceIfNeeded() {
        guard config.enabled, eventSource == nil else { return }
        let source = BrokerAccessibilityEventSource(
            config: config,
            scheduler: scheduler,
            observesAccessibilityEvents: permissionBrokerShouldObserveEvents(enabled: config.enabled, mode: runtimeMode),
            onProcessInvalidated: { [weak self] processIdentifier in
                self?.windowFingerprintCache.invalidate(processIdentifier: processIdentifier)
                self?.cachedWindowEvidence = self?.cachedWindowEvidence.filter {
                    $0.value.processIdentifier != processIdentifier
                } ?? [:]
            }
        )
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

    private func promptCandidate(
        window: AXUIElement,
        processIdentifier: Int32,
        ownerName: String,
        ownerBundleId: String?,
        forceTraversal: Bool,
        observationOnly: Bool,
        nodesVisited: inout Int
    ) -> PromptCandidate? {
        let summary = axWindowSummary(window)
        let role = summary.strings[0]
        let subrole = summary.strings[1]
        let title = summary.strings[2]
        let windowKey = brokerWindowKey(window, processIdentifier: processIdentifier)
        let shallowText = summary.strings.joined(separator: "\n")
        let decision = windowFingerprintCache.decision(
            windowKey: windowKey,
            processIdentifier: processIdentifier,
            fingerprint: summary.fingerprint,
            forceTraversal: forceTraversal,
            isDialogLike: role == "AXDialog" || subrole == "AXDialog" || looksLikePermissionPrompt(shallowText),
            metadataValid: summary.valid
        )
        if decision == .reuse, let cached = cachedWindowEvidence[windowKey] {
            if !permissionBrokerShouldRefreshCandidate(isCached: true, observationOnly: observationOnly) {
                return PromptCandidate(snapshot: cached.snapshot, buttons: [])
            }
        } else if decision == .reuse {
            return nil
        }
        let contents = collectPromptContents(window, nodesVisited: &nodesVisited)
        let texts = contents.texts
        let buttons = contents.buttons
        let promptText = texts
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .uniqued()
            .joined(separator: "\n")
        let combined = [role, subrole, title, promptText, buttons.map(\.label).joined(separator: " ")].joined(separator: "\n")
        guard !buttons.isEmpty, looksLikePermissionPrompt(combined) || role == "AXDialog" || subrole == "AXDialog" else {
            cachedWindowEvidence.removeValue(forKey: windowKey)
            return nil
        }
        let snapshot = PermissionPromptSnapshot(
            ownerName: ownerName,
            ownerBundleId: ownerBundleId,
            windowTitle: title,
            promptText: promptText.isEmpty ? combined : promptText,
            buttonLabels: buttons.map(\.label)
        )
        let candidate = PromptCandidate(snapshot: snapshot, buttons: buttons)
        cachedWindowEvidence[windowKey] = CachedPromptEvidence(processIdentifier: processIdentifier, snapshot: snapshot)
        return candidate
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
    private let observesAccessibilityEvents: Bool
    private let onProcessInvalidated: (Int32) -> Void
    private let processRegistry = PermissionBrokerProcessRegistry()
    private var applications: [Int32: NSRunningApplication] = [:]
    private var observers: [Int32: AXObserver] = [:]
    private var registrations: [Int32: BrokerAXRegistration] = [:]
    private var workspaceToken: NSObjectProtocol?
    private var terminationToken: NSObjectProtocol?
    private var fallbackRequestCount = 0

    init(
        config: PermissionBrokerConfig,
        scheduler: PermissionBrokerEventScheduler,
        observesAccessibilityEvents: Bool,
        onProcessInvalidated: @escaping (Int32) -> Void
    ) {
        self.config = config
        self.scheduler = scheduler
        self.observesAccessibilityEvents = observesAccessibilityEvents
        self.onProcessInvalidated = onProcessInvalidated
    }

    func start() {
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
            MainActor.assumeIsolated { self?.remove(application) }
        }
        reconcileApplications()
    }

    func stop() {
        if let workspaceToken { NSWorkspace.shared.notificationCenter.removeObserver(workspaceToken) }
        if let terminationToken { NSWorkspace.shared.notificationCenter.removeObserver(terminationToken) }
        workspaceToken = nil
        terminationToken = nil
        for pid in Array(observers.keys) { removeAccessibilityObserver(processIdentifier: pid) }
        applications.removeAll()
    }

    private func install(_ application: NSRunningApplication) {
        let pid = application.processIdentifier
        guard isEligible(application) else { return }
        let identity = processIdentity(application)
        let registration = processRegistry.register(identity)
        applications[pid] = application
        if registration == .replaced {
            onProcessInvalidated(pid)
            removeAccessibilityObserver(processIdentifier: pid)
        }
        guard observesAccessibilityEvents, registration != .unchanged else { return }
        installAccessibilityObserver(application)
    }

    private func installAccessibilityObserver(_ application: NSRunningApplication) {
        let pid = application.processIdentifier
        guard observers[pid] == nil else { return }
        var observer: AXObserver?
        guard AXObserverCreate(pid, brokerAXObserverCallback, &observer) == .success, let observer else { return }
        let registration = BrokerAXRegistration(processIdentifier: pid, scheduler: scheduler)
        let context = Unmanaged.passUnretained(registration).toOpaque()
        let applicationElement = AXUIElementCreateApplication(pid)
        var registered = false
        for notification in [
            kAXWindowCreatedNotification,
            kAXFocusedWindowChangedNotification,
            kAXLayoutChangedNotification,
            kAXValueChangedNotification,
            kAXCreatedNotification,
            kAXUIElementDestroyedNotification,
        ] {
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

    private func remove(_ application: NSRunningApplication) {
        let identity = processIdentity(application)
        guard processRegistry.remove(identity) else { return }
        let processIdentifier = identity.processIdentifier
        if let current = applications[processIdentifier], processIdentity(current) == identity {
            applications.removeValue(forKey: processIdentifier)
            onProcessInvalidated(processIdentifier)
            removeAccessibilityObserver(processIdentifier: processIdentifier)
        }
    }

    private func removeAccessibilityObserver(processIdentifier: Int32) {
        if let observer = observers.removeValue(forKey: processIdentifier) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        registrations.removeValue(forKey: processIdentifier)
    }

    func applications(processIdentifier: Int32?) -> [NSRunningApplication] {
        if processIdentifier == nil {
            fallbackRequestCount += 1
            if fallbackRequestCount >= 6 {
                fallbackRequestCount = 0
                reconcileApplications()
            }
        }
        let processIdentifiers = processIdentifier.map { [$0] } ?? processRegistry.processIdentifiersForFallbackScan()
        return processIdentifiers.compactMap { applications[$0] }
    }

    private func reconcileApplications() {
        let eligible = NSWorkspace.shared.runningApplications.filter(isEligible)
        let currentIdentities = Set(eligible.map(processIdentity))
        for application in eligible { install(application) }
        for application in Array(applications.values) where !currentIdentities.contains(processIdentity(application)) {
            remove(application)
        }
    }

    private func isEligible(_ application: NSRunningApplication) -> Bool {
        application.processIdentifier > 0 &&
            !application.isTerminated &&
            brokerShouldInspectApp(
                bundleId: application.bundleIdentifier,
                localizedName: application.localizedName,
                config: config
            )
    }

    private func processIdentity(_ application: NSRunningApplication) -> PermissionBrokerProcessIdentity {
        let startIdentity = application.launchDate.map(DateCodec.iso)
            ?? String(describing: Unmanaged.passUnretained(application).toOpaque())
        return PermissionBrokerProcessIdentity(
            processIdentifier: application.processIdentifier,
            startIdentity: startIdentity
        )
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

private struct CachedPromptEvidence {
    var processIdentifier: Int32
    var snapshot: PermissionPromptSnapshot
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

private struct AXWindowSummary {
    var strings: [String]
    var childCount: Int
    var valid: Bool

    var fingerprint: String {
        (strings + [String(childCount)]).joined(separator: "\u{1f}")
    }
}

private func brokerWindowKey(_ window: AXUIElement, processIdentifier: Int32) -> String {
    "\(processIdentifier):\(CFHash(window))"
}

private func axWindowSummary(_ window: AXUIElement) -> AXWindowSummary {
    let stringAttributes = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXHelpAttribute,
        kAXIdentifierAttribute,
    ]
    let attributes = stringAttributes + [kAXChildrenAttribute]
    var copiedValues: CFArray?
    let result = AXUIElementCopyMultipleAttributeValues(
        window,
        attributes as CFArray,
        AXCopyMultipleAttributeOptions(),
        &copiedValues
    )
    guard result == .success,
          let values = copiedValues as? [Any],
          values.count == attributes.count else {
        return AXWindowSummary(
            strings: stringAttributes.map { axString(window, $0) },
            childCount: axArray(window, kAXChildrenAttribute).count,
            valid: false
        )
    }
    let strings = values.prefix(stringAttributes.count).map { value -> String in
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }
    return AXWindowSummary(
        strings: strings,
        childCount: (values.last as? [AXUIElement])?.count ?? 0,
        valid: true
    )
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
