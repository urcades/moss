@testable import BridgeCore
import Foundation
import Testing

extension BridgeCoreFocusedTests {
  @Suite("Package-internal surface")
  struct PublicSurfaceTests {
    @Test
    func packageSurfaceAndReleaseVersion() {
      #expect(bridgeLocalCommandName("/codex status") == "/codex")
      #expect(normalizedTrustedSenderIdentity("User@Example.COM") == "user@example.com")
      #expect(BridgeVersion.current == "0.11.0")
    }

    @Test
    func releaseIdentityComparisonReportsEveryFieldAndFailsMismatches() {
      let built = BundleReleaseIdentity(
        version: "0.11.0",
        build: "7",
        gitRevision: String(repeating: "a", count: 40),
        gitDirty: "false",
        executableSHA256: String(repeating: "b", count: 64),
        signingIdentity: "ad hoc"
      )
      let matching = runtimeBundleIdentityComparisonCheck(
        name: "Helper built-vs-installed identity",
        built: built,
        installed: built
      )
      #expect(matching.ok)
      #expect(matching.detail.contains("version=0.11.0"))
      #expect(matching.detail.contains("build=7"))
      #expect(matching.detail.contains("revision=" + String(repeating: "a", count: 40)))
      #expect(matching.detail.contains("dirty=false"))
      #expect(matching.detail.contains("sha256=" + String(repeating: "b", count: 64)))
      #expect(matching.detail.contains("signing=ad hoc"))

      var mismatched = built
      mismatched.build = "8"
      let mismatch = runtimeBundleIdentityComparisonCheck(
        name: "Helper built-vs-installed identity",
        built: built,
        installed: mismatched
      )
      #expect(!mismatch.ok)
      #expect(mismatch.detail.contains("mismatch: build"))

      mismatched = built
      mismatched.gitRevision = nil
      let legacy = runtimeBundleIdentityComparisonCheck(
        name: "Helper built-vs-installed identity",
        built: built,
        installed: mismatched
      )
      #expect(!legacy.ok)
      #expect(legacy.detail.contains("revision=missing"))
    }

    @Test
    func strictIdentityEvidenceRejectsMissingArtifactsAndParsesRunningProvenance() throws {
      let paths = makeTestRuntimePaths()
      let missing = runtimeBundleIdentityCheck(
        name: "Required identity",
        built: paths.builtAppPath,
        installed: paths.userInstalledAppPath
      )
      #expect(!missing.ok)
      #expect(missing.detail.contains("missing"))

      let launchctl = """
        state = running
        program = /tmp/MessagesCodexBridgeHelper
        pid = 4242
        """
      #expect(launchctlPID(from: launchctl) == 4242)
      #expect(launchctlPID(from: "state = waiting") == nil)

      let executable = "/tmp/MessagesCodexBridge.app/Contents/Library/LoginItems/MessagesCodexBridgeHelper.app/Contents/MacOS/MessagesCodexBridgeHelper"
      #expect(
        containingAppBundle(forExecutablePath: executable)?.path
          == "/tmp/MessagesCodexBridge.app/Contents/Library/LoginItems/MessagesCodexBridgeHelper.app"
      )
      #expect(containingAppBundle(forExecutablePath: "/usr/bin/true") == nil)

      let noRunningApp = runningBundleIdentityCheck(
        name: "Running app identity",
        pids: [],
        builtBundle: paths.builtAppPath,
        executablePath: { _ in nil }
      )
      #expect(!noRunningApp.ok)
      #expect(noRunningApp.detail.contains("identity evidence is required"))

      let missingLoadedProgram = launchAgentProvenanceComparisonCheck(
        name: "Helper LaunchAgent provenance",
        expectedExecutable: "/tmp/helper",
        plistProgram: "/tmp/helper",
        loadedProgram: nil
      )
      #expect(!missingLoadedProgram.ok)
      let matchingLoadedProgram = launchAgentProvenanceComparisonCheck(
        name: "Helper LaunchAgent provenance",
        expectedExecutable: "/tmp/helper",
        plistProgram: "/tmp/helper",
        loadedProgram: "/tmp/helper"
      )
      #expect(matchingLoadedProgram.ok)
    }

    @Test
    func runtimeModeConfigurationIsOperatorAccessibleAndSafetyPreserving() throws {
      let paths = makeTestRuntimePaths()
      try ensureRuntimeDirectories(paths)
      let stores = RuntimeStores(paths: paths)
      var original = defaultBridgeConfig(paths: paths)
      applySafetyProfile(.permissive, to: &original)
      try stores.config.save(original)
      let parsed = try parseCommandArgs(
        [
          "--automation-scan-mode", "shadow",
          "--messages-database-mode", "shadow",
          "--permission-broker-mode", "shadow",
        ],
        spec: CodexMsgCtlSpec.configure
      )
      let result = try applyConfigureCommand(parsed, paths: paths, stores: stores)
      #expect(result.safetyProfile == .preserve)
      #expect(result.config.effectiveAutomationScanMode == .shadow)
      #expect(result.config.effectiveMessagesDatabaseMode == .shadow)
      #expect(result.config.effectivePermissionBrokerMode == .shadow)
      #expect(result.config.effectiveOutgoingAttachmentMode == original.effectiveOutgoingAttachmentMode)
      #expect(result.config.effectivePermissionBroker == original.effectivePermissionBroker)

      let invalid = try parseCommandArgs(
        ["--automation-scan-mode", "fast"],
        spec: CodexMsgCtlSpec.configure
      )
      #expect(throws: StoreError.self) {
        _ = try applyConfigureCommand(invalid, paths: paths, stores: stores)
      }
    }

    @Test
    func bundleReleaseIdentityReadsPlistHashesExecutableAndReportsSigning() throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("bridge-bundle-identity-\(UUID().uuidString)")
      let bundle = root.appendingPathComponent("Fixture.app")
      let contents = bundle.appendingPathComponent("Contents")
      let executableDirectory = contents.appendingPathComponent("MacOS")
      defer { try? FileManager.default.removeItem(at: root) }
      try FileManager.default.createDirectory(
        at: executableDirectory, withIntermediateDirectories: true)

      let info: [String: Any] = [
        "CFBundleExecutable": "Fixture",
        "CFBundleShortVersionString": "0.11.0",
        "CFBundleVersion": "7",
        "BridgeGitRevision": String(repeating: "c", count: 40),
        "BridgeGitDirty": "false",
      ]
      let plist = try PropertyListSerialization.data(
        fromPropertyList: info, format: .xml, options: 0)
      try plist.write(to: contents.appendingPathComponent("Info.plist"))
      try Data("fixture executable".utf8).write(
        to: executableDirectory.appendingPathComponent("Fixture"))

      let identity = bundleReleaseIdentity(at: bundle)
      #expect(identity.version == "0.11.0")
      #expect(identity.build == "7")
      #expect(identity.gitRevision == String(repeating: "c", count: 40))
      #expect(identity.gitDirty == "false")
      #expect(
        identity.executableSHA256
          == "6f1af2dfc4d7f16dacf404b1f6c9fd4a65cfffb8edde6dcf957463a0e41fb1ed")
      #expect(identity.signingIdentity == "unsigned or invalid")
    }
  }
}
