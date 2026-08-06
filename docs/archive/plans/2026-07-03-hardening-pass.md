> Status: Superseded by the completed 0.3.x hardening releases.

# Hardening Pass Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Address all 17 findings from the 2026-07-03 comprehensive review: robustness (SIGKILL fallback, buffered reads, timeout race, transactional automation delivery, bounded buffers, empty-sender warning), legibility (BridgeService decomposition, typed statuses/methods, shared JSON/SQL utilities, internal CLI arg parser), performance (idle poll backoff, broker scan filtering), security configurability (sandbox/approval policy), and build/docs hygiene (version single-sourcing, CI artifacts/structured output, gate-doc discoverability).

**Architecture:** Wave 0 (done, by controller) adds shared foundations: `VERSION`, `BridgeVersion.swift`, `JSONLines.swift`, `SQLUtil.swift`, new config fields (`codex.sandboxPolicy/approvalPolicy/rpcTimeoutMs`, `pollIdleBackoffEnabled/pollIdleMaxIntervalMs`) with `effective*` accessors and validation, plus a test-registration extension point in `BridgeCoreTests`. Wave 1 runs seven parallel workstreams with **exclusive file ownership** in isolated worktrees. Wave 2 (after integration) applies the cross-cutting `ActiveJob` status enum and final verification.

**Tech Stack:** Swift 6 / SwiftPM, zero third-party dependencies (user decision), custom executable test runner (`swift run BridgeCoreTests`), zsh build scripts, GitHub Actions macos-15.

**User decisions (2026-07-03):** internal arg-parser helper (no swift-argument-parser); single integration branch `improve/hardening-pass` with themed commits, unpushed; poll idle backoff default ON with 10s cap.

**Conventions for every workstream:**
- Only touch files you own, plus: your new test file `Sources/BridgeCoreTests/Tests<Theme>.swift` and one registration line in `Sources/BridgeCoreTests/BridgeCoreFocusedTests.swift` immediately after the comment `// Workstream test suites live in sibling files; register their entry calls below.`
- Tests are free functions (not `private`), entry point `func run<Theme>Tests() async throws` (or non-async `throws`). Use the `expect(_:_: )` helper (already visible module-wide). Build fake paths like `TestsSharedFoundations.swift` does.
- TDD: write the failing test, see it fail, implement, see it pass.
- Verify: `swift build && swift run BridgeCoreTests && swift run BridgeCoreSelfTest` all green.
- Commit exactly one commit with the message given in your workstream.

---

## Wave 0 — Shared foundations (controller; DONE)

- [x] `VERSION` file (`0.3.2`), `Sources/BridgeCore/BridgeVersion.swift` (`BridgeVersion.current`)
- [x] `Sources/BridgeCore/JSONLines.swift` (`parseJSONObjectLine`), `Sources/BridgeCore/SQLUtil.swift` (`sqlQuotedLiteral`)
- [x] Config fields + defaults + validation: `CodexConfig.sandboxPolicy/approvalPolicy/rpcTimeoutMs`, `BridgeConfig.pollIdleBackoffEnabled/pollIdleMaxIntervalMs`; `effectiveSandboxPolicy/effectiveApprovalPolicy/effectiveRpcTimeoutMs/effectivePollIdleBackoffEnabled/effectivePollIdleMaxIntervalMs`; `validateConfig` rejects unknown policies, non-positive rpc timeout, `pollIdleMaxIntervalMs < pollIntervalMs`
- [x] Test runner renamed `main.swift` → `BridgeCoreFocusedTests.swift` (`@main` + multi-file target), registration marker added, `TestsSharedFoundations.swift` passing
- [x] Commit: `Add hardening-pass shared foundations and plan`

## Workstream W1 — App-server robustness (items 1, 2, 3, 5, 8-partial, 13, 14)

**Owns:** `Sources/BridgeCore/CodexAppServerSupport.swift`, `Sources/BridgeCore/ProcessCleanup.swift`, `Sources/BridgeCore/CodexBackend.swift`, `Sources/BridgeCore/AppServerCallbackSmoke.swift`. Test file: `TestsAppServerRobustness.swift`.

- [ ] **Item 1 — SIGKILL fallback:** `terminateProcessTree(rootPid:runner:graceSeconds:)` sends SIGTERM to descendants+root (existing behavior), then polls up to `graceSeconds` (default 5, injectable clock/poll interval for tests) for survivors via `kill(pid, 0)`-style probe through `ProcessRunner`; sends SIGKILL to survivors. `ProcessCleanupResult` gains `killedPids: [Int32]`. Existing callers keep working (defaulted parameter). Test with a fake `ProcessRunner` that reports a stubborn PID surviving TERM and asserts KILL is sent; and one where all exit in grace and no KILL is sent (existing test `testTerminateProcessTreeIncludesRoot` must stay green).
- [ ] **Item 2 — buffered stdout reads:** replace the byte-at-a-time `readLine` loop in `ProcessCodexAppServerConnection` (~lines 1055-1068) with a buffered reader: read `availableData` chunks into a `Data` buffer, split on `\n`, yield complete lines, retain remainder. Preserve blocking semantics and EOF handling. Test the line-splitting helper directly (chunk boundaries mid-line, multiple lines per chunk, trailing partial line, empty lines).
- [ ] **Item 3 — RPC timeout race:** the deadline paths (~lines 465-516) currently schedule an async close that can fire after success and double-close the connection. Rework so a completed read cancels the pending timeout (e.g. `DispatchWorkItem` cancelled on completion, or a locked `finished` flag checked before close — flag must be set before returning success). Make `close()` idempotent. Test: simulate fast completion + elapsed timer, assert no second close/no error.
- [ ] **Item 5 — bounded delta buffers:** clear `agentMessageBuffers` entries on `item/completed` for that itemId and clear the whole map when the turn finishes; cap the map at 16 items evicting oldest. Test: feed deltas for many itemIds, assert cap; assert buffers empty after turn completion.
- [ ] **Item 8 (partial) — typed protocol surface:** add `enum AppServerMethod: String` covering every method string currently matched in `serverRequestResponse`/`handleNotification` (e.g. `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`, `execCommandApproval`, `applyPatchApproval`, `item/tool/call`, `item/tool/requestUserInput`, `mcpServer/elicitation/request`, `item/permissions/requestApproval`, `thread/started`, `turn/started`, `item/agentMessage/delta`, `item/completed`, `turn/completed`, `thread/status/changed`, `bridge/serverRequest/unsupported`, ...) and switch on the enum (unknown methods keep current fallback behavior). Use `parseJSONObjectLine` from JSONLines.swift for line parsing here instead of local `JSONSerialization` calls.
- [ ] **Item 13 — configurable sandbox/approval/timeout:** thread `config.codex.effectiveSandboxPolicy`, `effectiveApprovalPolicy`, `effectiveRpcTimeoutMs` through `appServerThreadStartParams()`, thread-resume params, `appServerTurnStartParams()`, and the RPC deadline (currently hardcoded 15s). Map kebab-case sandbox to the turn param casing (`danger-full-access`→`dangerFullAccess`, `workspace-write`→`workspaceWrite`, `read-only`→`readOnly`). Defaults must keep behavior identical. Also replace the hardcoded `"version": "0.3.1"` in `clientInfo` (~line 436) with `BridgeVersion.current`. Tests: params builders reflect non-default config; defaults unchanged; clientInfo uses `BridgeVersion.current`.
- [ ] **Item 14 — decline reasons:** approval declines return a reason (e.g. `{"decision": "decline"}` → include reason field or log line: "Messages bridge runs with approvals disabled"); interactive-callback error responses include the method name in the error message. Keep JSON-RPC error codes unchanged. Test: response payloads carry the reason/method.
- [ ] Verify all suites; single commit: `Harden app-server transport and make Codex policies configurable`

## Workstream W2 — BridgeService legibility & lifecycle (items 5-partial, 6, 7, 11)

**Owns:** `Sources/BridgeCore/BridgeService.swift` + any new `Sources/BridgeCore/BridgeService*.swift` split files you create. Test file: `TestsBridgeServiceLifecycle.swift`.

- [ ] **Item 6 — empty trusted senders warning:** during `initialize()`, if `config.effectiveTrustedSenders.isEmpty`, emit a clear logger warning ("bridge is running but will ignore all inbound messages until a trusted sender is added"). Must not throw. Test via injected logger or observable state.
- [ ] **Item 11 — idle poll backoff:** in `runForever()`, track consecutive empty ticks (`tick()` should return whether it did meaningful work — messages fetched, jobs run, batch pending, active job present). When `config.effectivePollIdleBackoffEnabled` and idle streak > ~30 ticks (≈1 min at 2s), grow sleep interval by 1.5x per empty tick from `pollIntervalMs` up to `effectivePollIdleMaxIntervalMs`; any activity resets to `pollIntervalMs` immediately. Never back off while a batch is pending, a job is active, or a callback/stream publish is pending. Extract interval computation as a pure function `nextPollIntervalMs(current:idleTicks:config:hasPendingWork:)` and test it exhaustively (never below pollIntervalMs, capped at max, resets on activity/pending work, disabled flag keeps constant interval).
- [ ] **Item 5 (partial) — streamPublishLedger TTL:** add pruning of `state.streamPublishLedger` entries older than 7 days (by their timestamp field) for terminal statuses, run inside `tick()` (or a helper it calls). Keep non-terminal entries. Test with fabricated ledger entries.
- [ ] **Item 7 — decomposition:** split `tick()` into named private helpers (e.g. `processInboundMessages`, `expireAndRecover`, `forwardAutomations`) without behavior change. Split `runCodexSmokeCommand()` (~220 lines) into one private handler function per smoke subcommand dispatched from a small switch or `[String: handler]` table; same for `runCodexCommand()`'s larger branches. If `BridgeService.swift` remains > ~2000 lines, move cohesive clusters (e.g. smoke handlers) into `BridgeService+Smoke.swift` as an extension. Pure refactor: the full existing test suite is the safety net; do NOT change reply text or ordering.
- [ ] Verify all suites; single commit: `Decompose BridgeService and add idle backoff, sender warning, ledger pruning`

## Workstream W3 — Transactional automation delivery (item 4)

**Owns:** `Sources/BridgeCore/CodexAutomationRouting.swift`. Test file: `TestsAutomationDelivery.swift`.

- [ ] **Item 4:** in `forwardCompletedAutomationRunsOnce()` (~lines 104-142), persist `lastDeliveredSessionId` (and any watermark state) **before** calling `replySink.sendReply`, so a crash between send and save cannot double-deliver; on send failure, roll the state back (restore prior value and save) so the run is retried next poll. Document the chosen at-most-once semantics in a doc comment. Adopt `parseJSONObjectLine` for the session JSONL parsing in this file. Tests: (a) sink that throws — state shows the run undelivered afterwards; (b) sink that records sends — state marked before sink invoked (verify via a sink that inspects state when called); (c) existing forwarding tests stay green.
- [ ] Verify all suites; single commit: `Make automation completion delivery crash-safe`

## Workstream W4 — SQL centralization (item 10)

**Owns:** `Sources/BridgeCore/MessagesSource.swift`, `Sources/BridgeCore/ReplySink.swift`, `Sources/BridgeCore/TrustedGateEvidence.swift`. Test file: `TestsSQLConstruction.swift`.

- [ ] Replace every inline `replacingOccurrences(of: "'", with: "''")` SQL-escaping site in the three owned files with `sqlQuotedLiteral(...)` from `SQLUtil.swift`.
- [ ] Refactor the ~98-line hand-interpolated trusted-gate SQL (TrustedGateEvidence.swift ~lines 114-212): extract named query-fragment builders (e.g. `latestInboundForCommandSQL(...)`, `earliestOutboundAfterSQL(...)`) with `sqlQuotedLiteral` for all injected values; extract the hardcoded callback-command strings (~lines 169-175) into a named constant next to `defaultTrustedGateCommands`. Resulting SQL must be byte-identical for representative inputs unless a change is a strict escaping fix — add a golden test asserting the generated SQL for a fixture command list matches expectations (containment assertions on key clauses are acceptable; full-string equality preferred).
- [ ] Tests: escaping of a sender id containing `'` flows through each query builder without breaking the statement; golden SQL test.
- [ ] Verify all suites; single commit: `Centralize SQL literal escaping and extract trusted-gate query builders`

## Workstream W5 — Permission broker scan efficiency (item 12)

**Owns:** `Sources/MessagesCodexPermissionBroker/main.swift`, `Sources/BridgeCore/PermissionBroker.swift`. Test file: `TestsBrokerScanFiltering.swift`.

- [ ] Add a pure function in `PermissionBroker.swift`: `brokerShouldInspectApp(bundleId:localizedName:config:) -> Bool` returning true only when the app plausibly matches `config.trustedPromptOwners`/`trustedRequesters` (case-insensitive substring/prefix on name or bundle id) — plus always-inspect for system dialog owners already implied by the config lists. In the broker main scan loop, call it before `AXUIElementCreateApplication` so untrusted apps are skipped entirely.
- [ ] Early Accessibility-trust check: if not trusted, skip window enumeration for the whole cycle (log once per state change, not per cycle).
- [ ] Tests for the pure filter: trusted owner matches, unrelated apps skipped, empty config lists → nothing inspected when broker disabled semantics preserved (`permissionBrokerDecision` behavior unchanged — keep its existing tests green if any).
- [ ] Verify all suites; single commit: `Skip untrusted apps in permission broker scans`

## Workstream W6 — Internal CLI arg parser (item 9)

**Owns:** `Sources/codexmsgctl-swift/main.swift`, new `Sources/BridgeCore/ArgParser.swift`. Test file: `TestsArgParser.swift`.

- [ ] Create `ArgParser.swift`: a small utility (~100-150 lines) supporting: positional subcommand words, `--flag` booleans, `--option value` strings/ints with defaults, unknown-argument errors with a helpful message, and per-command usage text assembly. API sketch: `struct ParsedArgs { subcommand path, flags: Set<String>, options: [String: String], positionals: [String] }` + `func parseCommandLine(_ args: [String], spec: CommandSpec) throws -> ParsedArgs` where `CommandSpec` declares allowed flags/options per subcommand.
- [ ] Migrate `codexmsgctl-swift/main.swift` dispatch to it: all subcommands (`install`, `start`, `stop`, `repair`, `status`, `configure`, `doctor`, `gates`, `trusted-gates`, `smoke`, `automation-forward`, `broker`, `reset`, `help`) keep byte-identical behavior and help output for valid invocations; invalid invocations may produce improved (clearer) errors. The duplicated `--recipient/--service` parsing in the smoke dispatch (~lines 205-250) collapses into one spec-driven path.
- [ ] Tests: each subcommand's flag/option matrix parses to the expected `ParsedArgs`; unknown flag errors; `smoke` recipient/service options; `configure --safety` value passthrough.
- [ ] Verify all suites AND `swift run codexmsgctl-swift help` prints usage; single commit: `Add internal argument parser and migrate mossctl dispatch`

## Workstream W7 — Build, CI, release, docs (items 15, 16, 17)

**Owns:** `BuildSupport/*.zsh`, `.github/workflows/ci.yml`, `README.md`, `CONTRIBUTING.md`, `CHANGELOG.md`, `RELEASE_CHECKLIST.md`, `docs/` (markdown only), new `BuildSupport/check-version-consistency.zsh`, new `BuildSupport/release-checks.zsh`. **No Swift source edits** (BridgeVersion.swift stays as-is; report if it drifts).

- [ ] **Item 15 — version single-sourcing:** `build-app.zsh` reads `VERSION` at repo root into `$APP_VERSION` and uses it for all three `CFBundleShortVersionString` writes (drop the three hardcoded `0.3.2`); add `BuildSupport/check-version-consistency.zsh` verifying `VERSION` == `BridgeVersion.current` (grep from `Sources/BridgeCore/BridgeVersion.swift`) == newest `## vX.Y.Z` heading in `CHANGELOG.md`, exiting nonzero with a clear diff message on mismatch; fix `README.md` first-run header text to `0.3.2` and reference that the version comes from `VERSION`.
- [ ] **Item 16 — CI:** in `ci.yml`: add `./BuildSupport/check-version-consistency.zsh` as a step; capture `swift run BridgeCoreTests` and `swift run BridgeCoreSelfTest` output to log files and upload as artifacts (`actions/upload-artifact@v4`, retention ~7 days) along with the built `.build/app` bundle (zipped); add `timeout-minutes` to the job. Create `BuildSupport/release-checks.zsh` running the automated portion of RELEASE_CHECKLIST.md (script syntax check, version consistency, swift test, both runners, app build) with a pass/fail summary; reference it from `RELEASE_CHECKLIST.md`.
- [ ] **Item 17 — docs discoverability:** add a "QA and gate methodology" section to `README.md` linking `docs/BRIDGE_HARDENING_MATRIX.md`, `docs/BRIDGE_GATE_GOALS.md`, `docs/BRIDGE_CONTINUOUS_GOALS.md`; link the same from `CONTRIBUTING.md`'s validation section; add a `CHANGELOG.md` entry under `## Unreleased` summarizing this hardening pass (all 17 items, one line each theme).
- [ ] Verify: `zsh -n BuildSupport/*.zsh`, run `./BuildSupport/check-version-consistency.zsh` (must pass), run `./BuildSupport/build-app.zsh` (must produce app with version 0.3.2 from VERSION — check with PlistBuddy print), `./BuildSupport/release-checks.zsh` passes. Single commit: `Single-source version, strengthen CI and release checks, surface gate docs`

## Wave 2 — Cross-cutting after integration (controller-dispatched)

- [ ] **Item 8 (remainder) — ActiveJob status enum:** `enum ActiveJobStatus: String, Codable` (`pending`, `running`, `waitingForPermission`, `canceling`, `failed`, `completed`, + any others found by grep) in Models.swift; migrate `ActiveJob.status` uses across BridgeService/others. Runs alone on the integration branch (touches W1+W2 files).
- [ ] Final integration verification: `swift build`, `swift test`, both runners, `zsh -n BuildSupport/*.zsh`, `./BuildSupport/build-app.zsh`, version-consistency check.
- [ ] Final whole-branch code review by a reviewer agent; fix loop until approved.

## Verification gate for the whole pass

Every box above checked; all commands green on `improve/hardening-pass`; each of the 17 review items maps to a commit on the branch; branch left unpushed for user review.
