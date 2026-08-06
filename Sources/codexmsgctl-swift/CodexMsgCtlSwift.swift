import BridgeCore
import Foundation

@main
struct CodexMsgCtlSwift {
    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            fputs("Error: \(error)\n", stderr)
            Foundation.exit(1)
        }
    }

    private static func usage() {
        print("""
        Usage:
          codexmsgctl-swift install [--probe-computer-use]
          codexmsgctl-swift start
          codexmsgctl-swift stop [--remove-plist]
          codexmsgctl-swift repair [--dry-run] [--no-replay] [--max-replay N]
          codexmsgctl-swift status
          codexmsgctl-swift configure [--safety standard|permissive|preserve] [--preserve-safety] [--codex-cwd PATH] [--automation-scan-mode legacy|shadow|cursor] [--messages-database-mode cli|shadow|native] [--permission-broker-mode poll|shadow|event]
          codexmsgctl-swift doctor [--probe-computer-use]
          codexmsgctl-swift gates [--strict]
          codexmsgctl-swift trusted-gates [--runbook] [--recipient HANDLE] [--service iMessage|SMS]
          codexmsgctl-swift smoke text|attachment|bridge-attach|generated-image|edit-image-check|automation|app-server|app-server-callback|mcp-elicitation-callback|inbound-image-check|outbound-image-check|chrome|browser|computer-use [--recipient HANDLE] [--service iMessage|SMS]
          codexmsgctl-swift smoke automation --deactivate-active [--dry-run]
          codexmsgctl-swift automation-forward once [--max-files N]
          codexmsgctl-swift broker start|stop|status|doctor|events|dry-run-scan
          codexmsgctl-swift reset
        """)
    }

    private static func configureUsage() {
        print("""
        Usage:
          codexmsgctl-swift configure [--safety standard|permissive|preserve] [--preserve-safety] [--codex-cwd PATH]
                                      [--automation-scan-mode legacy|shadow|cursor]
                                      [--messages-database-mode cli|shadow|native]
                                      [--permission-broker-mode poll|shadow|event]

        Safety profiles:
          standard    Restricted outgoing attachments and broker auto-clicking off.
          permissive  Full outgoing attachment access and broad broker auto-clicking on.
          preserve    Create/migrate config without changing existing safety fields.

        Codex working directory:
          --codex-cwd PATH  Use an existing absolute directory. With no safety option,
                            existing safety settings are preserved.

        Runtime rollout modes:
          Mode-only changes preserve existing safety settings. Restart the permission
          broker after changing its mode. Authority gates still apply at runtime.
        """)
    }

    private static func run(_ args: [String]) async throws {
        let command = args.first ?? "help"
        let rest = Array(args.dropFirst())
        let paths = RuntimePaths.current()
        let metrics = RuntimeMetricsRecorder(role: .cli, snapshotDirectory: paths.runtimeMetricsDir)
        RuntimeMetricsRegistry.configure(metrics)
        let stores = RuntimeStores(paths: paths, metrics: metrics)

        try await runCLIRuntimeMetricsLifecycle(metrics: metrics) {
            switch command {
        case "help", "--help", "-h":
            usage()
        case "install":
            let parsed = try parseCommandArgs(rest, spec: CodexMsgCtlSpec.install)
            let migration = try Migration(paths: paths).migrateFromExistingRuntime(backup: true)
            let lifecycle = ServiceLifecycle(paths: paths)
            let report = await Doctor(paths: paths).run(includeComputerUseProbe: parsed.has("--probe-computer-use"))
            print(Doctor(paths: paths).format(report))
            print("Migration complete. Last processed row id: \(migration.lastProcessedRowId)")
            if let backupDir = migration.backupDir { print("Backup dir: \(backupDir.path)") }
            try await lifecycle.startHelperLaunchAgent()
            print("Swift helper LaunchAgent installed and started: \(BridgeConstants.helperLaunchAgentLabel)")
        case "start":
            _ = try parseCommandArgs(rest, spec: CodexMsgCtlSpec.start)
            try await ServiceLifecycle(paths: paths).startHelperLaunchAgent()
            print("Swift helper LaunchAgent installed and started: \(BridgeConstants.helperLaunchAgentLabel)")
        case "stop":
            let parsed = try parseCommandArgs(rest, spec: CodexMsgCtlSpec.stop)
            let lifecycle = ServiceLifecycle(paths: paths)
            await lifecycle.stopHelperLaunchAgent(removePlist: parsed.has("--remove-plist"))
            await lifecycle.stopPermissionBrokerLaunchAgent(removePlist: parsed.has("--remove-plist"))
            print("Swift helper and permission broker LaunchAgent stop requested.")
        case "repair":
            let parsed = try parseCommandArgs(rest, spec: CodexMsgCtlSpec.repair)
            let report = try await runBridgeRepair(paths: paths, stores: stores, options: bridgeRepairOptions(parsed))
            print(report.summary)
        case "status":
            _ = try parseCommandArgs(rest, spec: CodexMsgCtlSpec.status)
            let state = try stores.state.load()
            let config = try stores.config.load()
            let lifecycle = ServiceLifecycle(paths: paths)
            let helperState = await lifecycle.helperLaunchAgentState()
            let brokerState = await lifecycle.permissionBrokerLaunchAgentState()
            print("Messages Codex Bridge Swift status:")
            print("Swift helper LaunchAgent loaded: \(helperState.statusText)")
            print("Permission broker LaunchAgent loaded: \(brokerState.statusText)")
            print("Helper LaunchAgent path: \(paths.helperLaunchAgentPath.path)")
            print("Permission broker LaunchAgent path: \(paths.permissionBrokerLaunchAgentPath.path)")
            print("Installed app path: \(paths.installedAppPath.path)")
            print("Installed helper path: \(paths.installedHelperExecutablePath.path)")
            print("Installed permission broker path: \(paths.installedPermissionBrokerExecutablePath.path)")
            print("Running bundle version: \(bundleShortVersion(at: Bundle.main.bundleURL) ?? "unknown")")
            print("Installed app version: \(bundleShortVersion(at: paths.installedAppPath) ?? "unknown")")
            print("Installed helper version: \(bundleShortVersion(at: installedHelperBundlePath(paths: paths)) ?? "unknown")")
            print("Installed permission broker version: \(bundleShortVersion(at: installedPermissionBrokerBundlePath(paths: paths)) ?? "unknown")")
            print("Installed app signing: \(codeSigningSummary(at: paths.installedAppPath))")
            print("Installed helper signing: \(codeSigningSummary(at: installedHelperBundlePath(paths: paths)))")
            print("Installed permission broker signing: \(codeSigningSummary(at: installedPermissionBrokerBundlePath(paths: paths)))")
            print("Config path: \(paths.configPath.path)")
            print("State path: \(paths.statePath.path)")
            print("Allowed sender: \(config.allowedSender)")
            print("Trusted senders: \(config.effectiveTrustedSenders.isEmpty ? "none" : config.effectiveTrustedSenders.joined(separator: ", "))")
            print("Codex command: \(config.codex.command)")
            print("Codex cwd: \(config.codex.cwd)")
            print("Automation scan mode: \(config.effectiveAutomationScanMode.rawValue)")
            print("Messages database mode: \(config.effectiveMessagesDatabaseMode.rawValue)")
            print("Permission broker mode: \(config.effectivePermissionBrokerMode.rawValue)")
            print("Last processed row id: \(state.lastProcessedRowId)")
            print("Last processed guid: \(state.lastProcessedGuid ?? "none")")
            let pendingBatchStatus = state.pendingBatches?.first.map { "\($0.items.count) item(s)" } ?? "none"
            print("Pending batch: \(pendingBatchStatus)")
            let job = state.oldestRunningJob
            print("Active job: \(job?.promptPreview ?? "none")")
            print("Active job status: \(job?.status ?? "none")")
            print("Active job latest progress: \(job?.lastObservedSummary ?? "none")")
            print("Active job Codex thread id: \(job?.codexSessionId ?? "none")")
            print("Active job Codex turn id: \(job?.codexTurnId ?? "none")")
            print("Repair hint: \((job != nil || !helperState.isLoaded || !brokerState.isLoaded) ? "run codexmsgctl-swift repair --dry-run" : "none")")
            print("Last outbound send: \(outboundSendStatusText(state.lastOutboundSend))")
            print("Recent media refs: \(recentMediaRefsStatusText(state.recentMediaRefs ?? []))")
            print("Live smoke results: \(liveSmokeResultsStatusText(state.liveSmokeResults ?? []))")
            print("Bridge smoke automations: \(bridgeSmokeAutomationStatusText(activeBridgeSmokeAutomations(in: paths.codexAutomationsDir)))")
            do {
                let evidence = try await trustedGateEvidence(config: config, service: "iMessage")
                print("Trusted Messages gates: \(trustedGateSummaryText(evidence))")
            } catch {
                print("Trusted Messages gates: unavailable (\(error))")
            }
            print("Automation creation status: \(automationCreationStatusText(state.automationCreationStatus))")
            print("Automation routes: \(automationRoutesStatusText(state.automationRoutes ?? []))")
            do {
                let failures = try await recentFailedOutboundEvidence(config: config, limit: 3)
                print("Recent failed outbound evidence: \(formatRecentFailedOutboundEvidence(failures))")
            } catch {
                print("Recent failed outbound evidence: unavailable (\(error))")
            }
            if let brokerStatus = readPermissionBrokerStatus(paths: paths) {
                print("Permission broker accessibility trusted: \(brokerStatus.accessibilityTrusted ? "yes" : "no")")
                print("Permission broker last update: \(brokerStatus.lastSummary ?? "none")")
            } else {
                print("Permission broker status: none")
            }
            let sessionThread = state.primarySessionThread
            print("Codex session id: \(sessionThread?.codexThreadId ?? "none")")
            if let threadId = sessionThread?.codexThreadId, !threadId.isEmpty {
                print("Codex thread link: \(codexThreadDeepLink(threadId))")
            }
            print("Codex session expires at: \(sessionThread?.expiresAt ?? "none")")
            if let snapshot = await cachedCodexCapabilitiesBestEffort(command: config.codex.command, paths: paths, ttlMs: Int.max, refreshTimeoutMs: 5_000) {
                print(formatCodexCapabilityCacheLine(snapshot))
                print(formatCodexCapabilityLines(snapshot.capabilities).joined(separator: "\n"))
            } else {
                print("Codex capability cache: unavailable or timed out")
            }
        case "configure":
            try configure(parseCommandArgs(rest, spec: CodexMsgCtlSpec.configure), paths: paths, stores: stores)
        case "doctor":
            let parsed = try parseCommandArgs(rest, spec: CodexMsgCtlSpec.doctor)
            let report = await Doctor(paths: paths).run(includeComputerUseProbe: parsed.has("--probe-computer-use"))
            print(Doctor(paths: paths).format(report))
            if !report.ok { Foundation.exit(1) }
        case "gates":
            let parsed = try parseCommandArgs(rest, spec: CodexMsgCtlSpec.gates)
            let service = parsed.value("--service") ?? "iMessage"
            let config = try stores.config.load()
            let state = try stores.state.load()
            let context = BridgeGateChecklistContext(
                allowedSender: config.allowedSender,
                service: service,
                hasActiveJob: !state.runningThreadKeys().isEmpty,
                hasPendingInteractiveCallback: state.pendingInteractiveCallback != nil,
                hasRecentInboundImage: hasUsableRecentMedia(direction: "inbound", recipient: config.allowedSender, service: service, state: state),
                hasRecentOutboundImage: hasUsableRecentMedia(direction: "outbound", recipient: config.allowedSender, service: service, state: state),
                activeBridgeSmokeAutomations: activeBridgeSmokeAutomations(in: paths.codexAutomationsDir),
                liveSmokeResults: state.liveSmokeResults ?? []
            )
            if parsed.has("--strict") {
                let evidence = try await trustedGateEvidence(config: config, service: service)
                let report = bridgeGateStrictReport(context: context, trustedGateEvidence: evidence)
                print(report.text)
                if !report.ok { Foundation.exit(1) }
                return
            }
            print(bridgeGateChecklistText(context: context))
        case "trusted-gates":
            let parsed = try parseCommandArgs(rest, spec: CodexMsgCtlSpec.trustedGates)
            if parsed.has("--runbook") {
                print(trustedGateRunbookText())
                return
            }
            let config = try stores.config.load()
            let recipient = parsed.value("--recipient") ?? config.allowedSender
            let service = parsed.value("--service") ?? "iMessage"
            let evidence = try await trustedGateEvidence(config: config, recipient: recipient, service: service)
            print(formatTrustedGateEvidence(evidence))
        case "smoke":
            try await SmokeCommands.run(rest, paths: paths, stores: stores)
        case "automation-forward":
            try await runAutomationForwardCommand(rest, paths: paths, stores: stores)
        case "reset":
            _ = try parseCommandArgs(rest, spec: CodexMsgCtlSpec.reset)
            var closedCount = 0
            _ = try stores.state.update { state in
                if !state.runningThreadKeys().isEmpty {
                    throw StoreError.validation("Cannot reset while Codex is actively processing a prompt.")
                }
                // The registry is authoritative: a reset closes every live
                // thread so the next prompt starts a fresh Codex session.
                let now = Date()
                let live = state.liveThreads(now: now)
                for thread in live {
                    state.closeThread(key: thread.key, now: now)
                }
                state.codexSession = CodexSessionState()
                closedCount = live.count
            }
            print("Reset Codex session (closed \(closedCount) thread(s)). The next prompt will start fresh.")
        case "broker":
            try await runBrokerCommand(rest, paths: paths)
        default:
            throw StoreError.validation("Unknown command: \(command)")
            }
        }
    }

    private static func nonNegativeIntOption(_ name: String, in parsed: ParsedArgs) throws -> Int? {
        guard let value = try parsed.intValue(name) else { return nil }
        guard value >= 0 else {
            throw StoreError.validation("\(name) must be a non-negative integer.")
        }
        return value
    }

    private static func runAutomationForwardCommand(_ args: [String], paths: RuntimePaths, stores: RuntimeStores) async throws {
        let first = args.first ?? "help"
        if first == "help" || first == "--help" || first == "-h" {
            print("Usage: codexmsgctl-swift automation-forward once [--max-files N]")
            return
        }
        let parsed = try parseCommandArgs(args, spec: CodexMsgCtlSpec.automationForward)
        guard parsed.positionals.first == "once" else {
            throw StoreError.validation("Unknown automation-forward command: \(parsed.positionals.first ?? first)")
        }
        let config = try stores.config.load()
        let sink = AppleMessagesReplySink(
            osascriptCommand: config.osascriptCommand,
            chunkSize: config.chunkSize,
            messagesDbPath: config.messagesDbPath,
            databaseMode: config.effectiveMessagesDatabaseMode
        )
        let result = try await forwardCompletedAutomationRunsOnce(
            paths: paths,
            stores: stores,
            replySink: sink,
            maximumFilesToRead: try nonNegativeIntOption("--max-files", in: parsed) ?? 25
        )
        print("Automation forward once: forwarded \(result.forwardedCount); scanned \(result.scan.readFileCount)/\(result.scan.candidateFileCount) candidate file(s), skipped \(result.scan.skippedFileCount).")
    }

    private static func hasUsableRecentMedia(direction: String, recipient: String, service: String, state: BridgeState) -> Bool {
        latestEligibleRecentImage(
            for: recipient,
            service: service,
            direction: direction,
            in: state.recentMediaRefs ?? []
        ) != nil
    }

    private static func automationCreationStatusText(_ status: AutomationCreationStatus?) -> String {
        guard let status else { return "none" }
        var parts = [
            status.phase,
            status.name ?? status.automationId ?? "unknown"
        ]
        if let path = status.createdFilePath {
            parts.append(path)
        }
        if let routeStatus = status.routeStatus {
            parts.append(routeStatus)
        }
        if let failureText = status.failureText {
            parts.append("failure \(failureText)")
        }
        return parts.joined(separator: "; ")
    }

    private static func automationRoutesStatusText(_ routes: [CodexAutomationRoute]) -> String {
        guard !routes.isEmpty else { return "none" }
        let latest = routes.sorted { $0.createdAt < $1.createdAt }.suffix(3)
        let details = latest.map { route in
            "\(route.name) (\(route.automationId)) -> \(route.recipient) via \(route.service)"
        }.joined(separator: " | ")
        return "\(routes.count) route(s); latest: \(details)"
    }

    private static func configure(_ parsed: ParsedArgs, paths: RuntimePaths, stores: RuntimeStores) throws {
        if parsed.has("--help") || parsed.has("-h") {
            configureUsage()
            return
        }
        let result = try applyConfigureCommand(parsed, paths: paths, stores: stores)
        let profile = result.safetyProfile
        let config = result.config
        print("Config updated: \(paths.configPath.path)")
        print("Safety profile: \(profile.rawValue)")
        print("Codex cwd: \(config.codex.cwd)")
        print("Automation scan mode: \(config.effectiveAutomationScanMode.rawValue)")
        print("Messages database mode: \(config.effectiveMessagesDatabaseMode.rawValue)")
        print("Permission broker mode: \(config.effectivePermissionBrokerMode.rawValue)")
        print("Outgoing attachments: \(config.effectiveOutgoingAttachmentMode), roots: \(config.effectiveOutgoingAttachmentRoots.joined(separator: ", ")), extensions: \(config.effectiveOutgoingAttachmentExtensions.joined(separator: ", "))")
        let broker = config.effectivePermissionBroker
        print("Permission broker auto-clicking: \(broker.enabled ? "on" : "off"), mode: \(broker.mode)")
        print("Trusted senders: \(config.effectiveTrustedSenders.isEmpty ? "none" : config.effectiveTrustedSenders.joined(separator: ", "))")
    }

    private static func bridgeRepairOptions(_ parsed: ParsedArgs) throws -> BridgeRepairOptions {
        var maxReplay = 50
        if let value = try nonNegativeIntOption("--max-replay", in: parsed) {
            maxReplay = value
        }
        return BridgeRepairOptions(
            dryRun: parsed.has("--dry-run"),
            replay: !parsed.has("--no-replay"),
            maxReplay: maxReplay,
            reloadLaunchAgents: !parsed.has("--dry-run")
        )
    }

    private static func runBrokerCommand(_ args: [String], paths: RuntimePaths) async throws {
        let parsed = try parseCommandArgs(args, spec: CodexMsgCtlSpec.broker)
        let subcommand = parsed.positionals.first ?? "status"
        let lifecycle = ServiceLifecycle(paths: paths)
        switch subcommand {
        case "start":
            try await lifecycle.startPermissionBrokerLaunchAgent()
            print("Permission broker LaunchAgent installed and started: \(BridgeConstants.permissionBrokerLaunchAgentLabel)")
        case "stop":
            await lifecycle.stopPermissionBrokerLaunchAgent(removePlist: parsed.has("--remove-plist"))
            print("Permission broker LaunchAgent stop requested.")
        case "status":
            let loaded = await lifecycle.permissionBrokerLaunchAgentLoaded()
            print("Permission broker loaded: \(loaded ? "yes" : "no")")
            print("LaunchAgent path: \(paths.permissionBrokerLaunchAgentPath.path)")
            print("Executable path: \(paths.installedPermissionBrokerExecutablePath.path)")
            if let status = readPermissionBrokerStatus(paths: paths) {
                print("Accessibility trusted: \(status.accessibilityTrusted ? "yes" : "no")")
                print("Mode: \(status.mode)")
                print("Last scan: \(status.lastScanAt ?? "none")")
                print("Last action: \(status.lastActionAt ?? "none")")
                print("Last update: \(status.lastSummary ?? "none")")
            } else {
                print("Status: none")
            }
        case "doctor":
            let report = await Doctor(paths: paths).run()
            let brokerChecks = DoctorReport(ok: report.checks.filter { $0.name.localizedCaseInsensitiveContains("broker") }.allSatisfy(\.ok), checks: report.checks.filter { $0.name.localizedCaseInsensitiveContains("broker") })
            print(Doctor(paths: paths).format(brokerChecks))
            if !brokerChecks.ok { Foundation.exit(1) }
        case "events":
            let limit = Int(parsed.positionals.dropFirst().first ?? "") ?? 20
            let events = recentPermissionBrokerEvents(paths: paths, limit: limit)
            if events.isEmpty {
                print("No permission broker events recorded.")
            } else {
                for event in events {
                    print("\(event.timestamp) \(event.kind) owner=\(event.ownerName) button=\(event.buttonLabel ?? "-") result=\(event.actionResult)")
                }
            }
        case "dry-run-scan":
            let executable = FileManager.default.fileExists(atPath: paths.installedPermissionBrokerExecutablePath.path)
                ? paths.installedPermissionBrokerExecutablePath.path
                : paths.builtPermissionBrokerExecutablePath.path
            _ = try await ProcessRunner().run(executable, ["--dry-run-scan"])
            print("Permission broker dry-run scan complete. Recent events:")
            for event in recentPermissionBrokerEvents(paths: paths, limit: 5) {
                print("\(event.timestamp) \(event.kind) owner=\(event.ownerName) button=\(event.buttonLabel ?? "-") result=\(event.actionResult)")
            }
        default:
            throw StoreError.validation("Unknown broker command: \(subcommand)")
        }
    }
}
