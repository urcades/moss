import BridgeCore
import Foundation

func runBrokerScanFilteringTests() throws {
    try testBrokerScanFilterMatchesTrustedOwnerName()
    try testBrokerScanFilterIsCaseInsensitive()
    try testBrokerScanFilterMatchesBundleIdSubstring()
    try testBrokerScanFilterMatchesWhenOwnerEntryContainsAppName()
    try testBrokerScanFilterMatchesTrustedRequesterList()
    try testBrokerScanFilterSkipsUnrelatedApps()
    try testBrokerScanFilterSkipsAppWithNoIdentity()
    try testBrokerScanFilterSkipsEverythingWithEmptyOwnerLists()
    try testPermissionBrokerDecisionStillDeclinesWhenDisabled()
}

func brokerScanFilteringConfig(
    enabled: Bool = true,
    trustedRequesters: [String] = [],
    trustedPromptOwners: [String] = []
) -> PermissionBrokerConfig {
    PermissionBrokerConfig(
        enabled: enabled,
        mode: "broadAuto",
        scanIntervalMs: 500,
        recoveryTimeoutMs: 10_000,
        maxRecoveryAttempts: 3,
        trustedRequesters: trustedRequesters,
        trustedPromptOwners: trustedPromptOwners,
        positiveButtonLabels: ["Allow", "OK"],
        ignoredButtonLabels: ["Don't Allow", "Deny"]
    )
}

func testBrokerScanFilterMatchesTrustedOwnerName() throws {
    let config = brokerScanFilteringConfig(trustedPromptOwners: ["Sky"])
    try expect(
        brokerShouldInspectApp(bundleId: "com.openai.sky", localizedName: "Sky", config: config),
        "trusted owner exact name match inspects the app"
    )
    try expect(
        brokerShouldInspectApp(bundleId: nil, localizedName: "Sky", config: config),
        "trusted owner name match works without a bundle id"
    )
}

func testBrokerScanFilterIsCaseInsensitive() throws {
    let config = brokerScanFilteringConfig(trustedPromptOwners: ["sky"])
    try expect(
        brokerShouldInspectApp(bundleId: "COM.OPENAI.SKY", localizedName: "SKY", config: config),
        "owner match is case-insensitive on name and bundle id"
    )
    let upper = brokerScanFilteringConfig(trustedPromptOwners: ["CODEX"])
    try expect(
        brokerShouldInspectApp(bundleId: nil, localizedName: "codex", config: upper),
        "uppercase owner entry matches lowercase app name"
    )
}

func testBrokerScanFilterMatchesBundleIdSubstring() throws {
    let config = brokerScanFilteringConfig(trustedPromptOwners: ["com.openai.sky.CUAService"])
    try expect(
        brokerShouldInspectApp(bundleId: "com.openai.sky.CUAService", localizedName: nil, config: config),
        "full bundle-id owner entry matches the app bundle id"
    )
    let fragment = brokerScanFilteringConfig(trustedRequesters: ["CUAService"])
    try expect(
        brokerShouldInspectApp(bundleId: "com.openai.sky.CUAService", localizedName: nil, config: fragment),
        "bundle-id substring owner entry matches the app bundle id"
    )
}

func testBrokerScanFilterMatchesWhenOwnerEntryContainsAppName() throws {
    let config = brokerScanFilteringConfig(trustedPromptOwners: ["Sky Computer Use Helper"])
    try expect(
        brokerShouldInspectApp(bundleId: nil, localizedName: "Computer Use", config: config),
        "owner entry containing the app name inspects the app"
    )
}

func testBrokerScanFilterMatchesTrustedRequesterList() throws {
    let config = brokerScanFilteringConfig(trustedRequesters: ["Codex"], trustedPromptOwners: [])
    try expect(
        brokerShouldInspectApp(bundleId: "com.openai.codex", localizedName: "Codex", config: config),
        "trustedRequesters list alone is enough to inspect the app"
    )
}

func testBrokerScanFilterSkipsUnrelatedApps() throws {
    let config = brokerScanFilteringConfig(
        trustedRequesters: ["Codex", "com.openai.codex"],
        trustedPromptOwners: ["Sky", "com.openai.sky.CUAService"]
    )
    try expect(
        !brokerShouldInspectApp(bundleId: "com.spotify.client", localizedName: "Spotify", config: config),
        "unrelated app is not inspected"
    )
    try expect(
        !brokerShouldInspectApp(bundleId: "com.apple.finder", localizedName: "Finder", config: config),
        "another unrelated app is not inspected"
    )
}

func testBrokerScanFilterSkipsAppWithNoIdentity() throws {
    let config = brokerScanFilteringConfig(trustedPromptOwners: ["Sky"])
    try expect(
        !brokerShouldInspectApp(bundleId: nil, localizedName: nil, config: config),
        "app with nil bundle id and nil name is never inspected"
    )
}

func testBrokerScanFilterSkipsEverythingWithEmptyOwnerLists() throws {
    let config = brokerScanFilteringConfig(trustedRequesters: [], trustedPromptOwners: [])
    try expect(
        !brokerShouldInspectApp(bundleId: "com.openai.sky.CUAService", localizedName: "Sky", config: config),
        "empty owner lists inspect nothing"
    )
}

func testPermissionBrokerDecisionStillDeclinesWhenDisabled() throws {
    let config = brokerScanFilteringConfig(
        enabled: false,
        trustedRequesters: ["Codex"],
        trustedPromptOwners: ["Sky"]
    )
    let prompt = PermissionPromptSnapshot(
        ownerName: "Sky",
        ownerBundleId: "com.openai.sky",
        windowTitle: "Accessibility Access",
        promptText: "Codex would like to control this computer using accessibility features.",
        buttonLabels: ["Don't Allow", "Allow"]
    )
    let decision = permissionBrokerDecision(for: prompt, config: config)
    try expect(!decision.shouldClick, "disabled broker never clicks")
    try expect(decision.buttonLabel == nil, "disabled broker picks no button")
    try expect(decision.reason == "broker disabled", "disabled broker reports the disabled reason")
}
