package enum BridgeVersion {
    /// Single source of truth for the bridge version at runtime.
    /// Must match the top-level VERSION file; CI verifies they agree.
    package static let current = "0.11.0"
}
