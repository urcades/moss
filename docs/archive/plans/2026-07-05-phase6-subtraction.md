> Status: Superseded by the completed 0.9.0 subtraction release.

# Phase 6: Subtraction Pass

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development or superpowers:executing-plans.

**Goal:** Remove everything the current model (sticky single session + prose orchestration + automation channel) no longer needs. Thin the bridge; keep its core whole. Subtraction is the durability principle in action: every deleted line is drift surface Codex can no longer break.

**UNTOUCHABLE (user-stated, binding):** StreamPublisher.swift and ALL blog/website-publishing capability — the stream-publish message routing in BridgeService (isStreamPublishMessageText, claim/enqueue/handle/fail paths, waiting-for-media flows, ledger + its merge/prune), its tests, smokes, docs. "Remote website publishing" is core to this machine's existence. The review MUST verify zero publishing-related lines changed beyond mechanical necessity (e.g. an adjacent deleted line), and behavior identical.

**KEEP (core, do not weaken):** chat.db polling + trusted senders + AppleScript send/chunking/attachments/media refs; sticky continuity + 12h TTL + the thread registry (pinned automation threads, reply anchoring, session tracking); interactive-callback question relay; tapback vocabulary v1; inline-reply anchoring; automation channel end-to-end (adoption, forwarding, staleness alarm, heartbeat thread binding); CodexSurfaceCheck drift alarm; Doctor/repair/recovery; the four-evidence gate discipline and all tests of surviving behavior.

**CULL (with judgment calls recorded):**
1. **Model-based dispatcher, entirely**: Sources/BridgeCore/ThreadDispatch.swift; dispatchRouteIfEnabled + its startPromptBatch wiring (sticky decision remains THE layer-4 router — it is small and stays); codex.dispatchModel knob + validation + effective accessor; the /new-bypasses-pending-callback exemption; dispatcher docs (KNOWN_LIMITATIONS bullets, Goal 9 rows → mark retired), CHANGELOG stays (history). TestsDispatcher.swift: DELETE dispatcher tests; MOVE surviving sticky/escape-relevant tests (sticky-continues-live-thread, sticky-excludes-pinned, anything pinning layer-4 fallback) into TestsAggregatorService.swift; delete the file + registration afterward.
2. **`/new <text>` escape hatch**: remove (strippingNewThreadEscapeHatch, the bridgeLocalCommandName special-casing back to simple bare-/new-resets, its tests, docs). Rationale: with sticky + prose orchestration there is no bridge-side forking UX; bare `/new`//`/reset` (start fresh) covers correction. Bridge threads are now structurally: one primary + pinned automation threads.
3. **`/threads` command** + threadsCommandText + its /help line + tests (the `Threads: N live (M running)` /status summary line stays).
4. **Thread cap machinery**: enforceThreadCap + protecting param + maxThreads knob + validation + tests. Rationale: with forking gone, registry growth is structurally bounded (primary + automation routes). Keep expireIdleThreads (TTL hygiene).
5. **maxConcurrentThreads knob**: replace with a hardcoded internal constant (3) — drainQueue gating logic itself STAYS (reply-to-digest turns run beside the primary). Remove knob, validation, accessor, tests of the knob.
6. **Keyed recoverable-batch slots**: revert to the single legacy `lastRecoverablePromptBatch` slot (field never left). Delete lastRecoverablePromptBatches, the fold/set/take keyed logic (take becomes the simple sender-matched single-slot take with the destination-scoped pending-batch clear KEPT — that fix prevented real message loss), removeRecoverablePromptBatch, the Stores merge helper + ForTesting seam, BridgeRepair's keyed calls (repair sets the single slot again; keep its thread-registry-aware job clearing), related tests. Rationale: multi-slot recovery served concurrent user forks, which no longer exist; automation threads re-deliver via their own watermark path.
7. **Smoke pruning**: delete `multithread` (multi-thread UX gone) — handler, whitelist entry, usage/help lines, checklist row, tests. All other smokes stay (they are gate evidence for surviving features, including all publishing smokes).
8. **Dead followers**: after the above, grep-sweep for now-unused symbols/params (e.g. proposedName in resolveOrCreateThread if only the dispatcher fed it, dispatchPromptMarker, requeuePendingBatch if only dispatcher-continue used it — verify sticky-continue-at-running still needs it and keep if so), unused config plumbing, stale doc-comment references to culled features.

**Compatibility rules:** existing config.json files carry the deleted knobs — Codable ignores unknown keys; ensure decode still succeeds (test with a fixture containing the old keys). Existing state.json may carry lastRecoverablePromptBatches — must decode (keep the field as a tolerated-but-unused optional OR strip on migrate; prefer: keep the stored property, fold once into the single slot at load via the existing legacy-fold spot, then always nil — smallest surface). Version 0.9.0.

**Docs:** KNOWN_LIMITATIONS rewritten to the thin model (remove dispatcher//new//threads/cap bullets; keep sticky/tapback/automation/publishing/durability bullets); BRIDGE_GATE_GOALS: mark Goal 9 and the multithread rows RETIRED (do not delete history); ARCHITECTURE_DURABILITY.md gains a short "Subtraction (Phase 6)" section recording what was removed and why; CHANGELOG 0.9.0 lists every removal explicitly.

**Verification bar (higher than usual — this is demolition):**
- All suites green; version script green.
- `grep -rn "dispatchModel\|ThreadDispatchDecision\|dispatchRouteIfEnabled\|enforceThreadCap\|lastRecoverablePromptBatches\|threadsCommandText\|strippingNewThreadEscapeHatch" Sources/` returns ONLY the tolerated state-decode remnant (if that path chosen) — nothing else.
- `git diff --stat` for StreamPublisher.swift and every publishing test/smoke shows ZERO changes (list the publishing surface explicitly in the report: StreamPublisher.swift, stream-publish sections of BridgeService/BridgeStateQueueMutations if any, TestsStreamPublish areas in BridgeCoreFocusedTests).
- Net LOC report: prod before/after, tests before/after.
- Sticky, tapback, callback, automation, publishing, drift-alarm test suites all still present and passing (name them).

## Gate (before merge)
Suites + script; live after deploy: /status healthy, ordinary sticky chat unchanged, a stream-publish message round-trips exactly as before, digest still arrives and reply-anchors, Doctor Codex-surface healthy.
