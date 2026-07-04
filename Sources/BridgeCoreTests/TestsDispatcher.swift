import BridgeCore
import Foundation

func runDispatcherTests() async throws {
    try testDispatchModelConfigDefaultsNilAndValidatesNonEmpty()
    try testDispatchPromptListsRegistryDigestAndBatchText()
    try testParseThreadDispatchDecisionAcceptsCleanFencedAndProseJSON()
    try testParseThreadDispatchDecisionRejectsUnknownKeysActionsAndEmpty()
}

// MARK: - Task 1: config knob + dispatch decision engine

func testDispatchModelConfigDefaultsNilAndValidatesNonEmpty() throws {
    let paths = testPaths()
    var config = defaultBridgeConfig(paths: paths)
    try expect(config.codex.dispatchModel == nil, "the dispatcher is opt-in: dispatchModel defaults to nil")
    try expect(config.codex.effectiveDispatchModel == nil, "the effective accessor mirrors the nil default")
    try validateConfig(config)

    config.codex.dispatchModel = " gpt-5.2 "
    try expect(config.codex.effectiveDispatchModel == "gpt-5.2", "a configured model is exposed trimmed")
    try validateConfig(config)

    config.codex.dispatchModel = "   "
    try expect(config.codex.effectiveDispatchModel == nil, "a blank model reads as disabled")
    try expect((try? validateConfig(config)) == nil, "a blank dispatchModel is rejected by validation")
}

func testDispatchPromptListsRegistryDigestAndBatchText() throws {
    var blog = BridgeThread.forTesting(key: "blog")
    blog.status = ThreadStatus.running.rawValue
    blog.summary = "Writing the launch post"
    blog.lastActivityAt = "2026-07-04T10:00:00.000Z"
    var docs = BridgeThread.forTesting(key: "docs")
    docs.lastActivityAt = "2026-07-04T09:00:00.000Z"

    let prompt = dispatchPrompt(registryDigest: [blog, docs], batchText: "tighten the intro paragraph")

    try expect(prompt.contains("blog | running | Writing the launch post | 2026-07-04T10:00:00.000Z"), "the digest line carries key | status | summary | last activity")
    try expect(prompt.contains("docs | idle | (no summary) | 2026-07-04T09:00:00.000Z"), "a summary-less thread renders a placeholder instead of dropping columns")
    try expect(prompt.contains("tighten the intro paragraph"), "the batch text is embedded in the prompt")
    try expect(prompt.contains("exactly one JSON object"), "the prompt demands strict JSON only")
    try expect(prompt.contains(#"Prefer "new""#), "the tie-break rule prefers a new thread over a doubtful continue")
}

func testParseThreadDispatchDecisionAcceptsCleanFencedAndProseJSON() throws {
    let live: Set<String> = ["blog", "docs"]

    try expect(
        parseThreadDispatchDecision(#"{"action":"continue","threadKey":"blog"}"#, liveKeys: live)
            == ThreadDispatchDecision(action: .continueThread(key: "blog")),
        "clean continue JSON parses"
    )
    let fenced = """
    ```json
    {"action":"new","name":"parser work"}
    ```
    """
    try expect(
        parseThreadDispatchDecision(fenced, liveKeys: live)
            == ThreadDispatchDecision(action: .newThread(name: "parser work")),
        "fenced JSON parses and the proposed name passes through"
    )
    let prose = #"Sure — here is my routing decision: {"action":"continue","threadKey":"docs"} because it matches."#
    try expect(
        parseThreadDispatchDecision(prose, liveKeys: live)
            == ThreadDispatchDecision(action: .continueThread(key: "docs")),
        "prose-wrapped JSON parses by extracting the first JSON object"
    )
    let bracesInValues = #"{"action":"new","name":"fix {weird} braces"}"#
    try expect(
        parseThreadDispatchDecision(bracesInValues, liveKeys: live)
            == ThreadDispatchDecision(action: .newThread(name: "fix {weird} braces")),
        "braces inside string values do not unbalance extraction"
    )
    try expect(
        parseThreadDispatchDecision(#"{"action":"new"}"#, liveKeys: live)
            == ThreadDispatchDecision(action: .newThread(name: nil)),
        "new without a name passes nil through"
    )
    try expect(
        parseThreadDispatchDecision(#"{"action":"new","name":"   "}"#, liveKeys: live)
            == ThreadDispatchDecision(action: .newThread(name: nil)),
        "a blank proposed name normalizes to nil"
    )
}

func testParseThreadDispatchDecisionRejectsUnknownKeysActionsAndEmpty() throws {
    let live: Set<String> = ["blog"]

    try expect(parseThreadDispatchDecision(#"{"action":"continue","threadKey":"ghost"}"#, liveKeys: live) == nil, "continue with a key that is not live falls back")
    try expect(parseThreadDispatchDecision(#"{"action":"continue"}"#, liveKeys: live) == nil, "continue without a threadKey falls back")
    try expect(parseThreadDispatchDecision(#"{"action":"continue","threadKey":""}"#, liveKeys: live) == nil, "continue with an empty threadKey falls back")
    try expect(parseThreadDispatchDecision(#"{"action":"merge","threadKey":"blog"}"#, liveKeys: live) == nil, "an unknown action falls back")
    try expect(parseThreadDispatchDecision(#"{"threadKey":"blog"}"#, liveKeys: live) == nil, "a missing action falls back")
    try expect(parseThreadDispatchDecision("", liveKeys: live) == nil, "empty output falls back")
    try expect(parseThreadDispatchDecision("no json here at all", liveKeys: live) == nil, "output without any JSON falls back")
    try expect(parseThreadDispatchDecision("{broken json", liveKeys: live) == nil, "malformed JSON falls back")
}
