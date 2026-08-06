@testable import BridgeCore
import Testing

extension BridgeCoreFocusedTests {
@Suite("Workstream registration")
struct FocusedWorkstreamRegistrationTests {
    @Test static func sharedFoundations() throws { try runSharedFoundationsTests() }
    @Test static func appServerRobustness() async throws { try await runAppServerRobustnessTests() }
    @Test static func bridgeServiceLifecycle() async throws { try await runBridgeServiceLifecycleTests() }
    @Test static func automationDelivery() async throws { try await runAutomationDeliveryTests() }
    @Test static func sqlConstruction() throws { try runSQLConstructionTests() }
    @Test static func brokerScanFiltering() throws { try runBrokerScanFilteringTests() }
    @Test static func argumentParser() throws { try runArgParserTests() }
    @Test static func activeJobStatus() throws { try runActiveJobStatusTests() }
    @Test static func threadRegistry() throws { try runThreadRegistryTests() }
    @Test static func aggregatorService() async throws { try await runAggregatorServiceTests() }
    @Test static func smokeVariants() async throws { try await runSmokeVariantTests() }
    @Test static func steering() async throws { try await runSteeringTests() }
    @Test static func automationChannel() async throws { try await runAutomationChannelTests() }
    @Test static func codexSurface() async throws { try await runCodexSurfaceTests() }
}
}
