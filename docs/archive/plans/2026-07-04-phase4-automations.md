> Status: Superseded by the completed automation-channel implementation.

# Phase 4: Automations as a First-Class Proactive Channel

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development or superpowers:executing-plans.

**Goal:** Promote automation delivery from a background relay into a first-class thread in the aggregator: automation runs arrive as tagged, anchorable messages; replying to a digest continues the automation's own Codex thread; silent outages become loud.

**Design mandate (from the 2026-07-04 morning-digest diagnosis):** stop inferring runs from rollout-file heuristics alone — subscribe per `target_thread_id`; keep `turn_id` watermarks (shipped in 3038b9c); treat "active automation with no visible run" as a loud diagnostic, not silence. The June outage was invisible for a month; that must be impossible now.

**Baseline:** fix/followups after Phase 3 lands. Spec §8. Version target: 0.7.0.

**Conventions:** as prior phase plans. Tests in Sources/BridgeCoreTests/TestsAutomationChannel.swift with `runAutomationChannelTests()` registered once in BridgeCoreFocusedTests.main().

---

### Task 1: Automation routes become pinned registry threads

**Files:** CodexAutomationRouting.swift, BridgeService.swift (or wherever forwardCompletedAutomationRunsOnce sends), BridgeStateThreadMutations.swift if a helper is needed, tests.

- When forwarding a run for route R: ensure a registry thread exists — key = `threadKeySlug(from: R.name, existingKeys:...)` stable per route (persist the chosen key on CodexAutomationRoute as `threadKey: String?` so it never re-slugs; trailing optional, merge support: newest-wins/backfill like other route fields), displayName from the slug, `pinned = true`, `recipient`/`service` from the route, and `codexThreadId` = the automation's heartbeat `target_thread_id` when the automation.toml declares one (read it where the scan already reads automation metadata; nil otherwise). Reuse/update via upsertThread (caller-owned timestamps).
- The delivery send goes through `sendReplyRecording(..., threadKey: routeThreadKey, kind: .automation)` with `taggedText` — automation messages become anchorable: an inline REPLY to a digest routes a follow-up batch into that pinned thread (existing layer-1 anchor routing), and because `codexThreadId` is the heartbeat thread, the follow-up turn RESUMES the automation's own Codex session. ❓/👎 tapbacks work via Phase 2 vocabulary unchanged.
- Preserve at-most-once semantics exactly (persist-before-send untouched); the thread upsert happens in the same mutation that advances the watermark.
- Tests: forwarding creates the pinned thread once (stable key across runs), send indexed kind .automation, reply-anchor resolution lands on the automation thread with the heartbeat codexThreadId, non-heartbeat routes get codexThreadId nil, merge round-trip of the new route field.

### Task 2: Staleness alarm

**Files:** Models.swift (route field + config knob), Stores.swift (validation + merge), CodexAutomationRouting.swift or BridgeService tick, /status + /codex automations builders, tests.

- Config: `automationStaleAfterMs: Int?` on BridgeConfig (effective default 36h; validate positive).
- Route gains `staleWarnedAt: String?` (trailing optional; merge: latestNonNilTimestamp, cleared — set nil — by a successful delivery which must win the merge: clear it inside the same delivery mutation that advances lastDeliveredAt, and gate re-warning on `staleWarnedAt == nil`).
- Tick-side check (cheap, piggyback where automation forwarding already runs): for each route with lastDeliveredAt (or createdAt when never delivered) older than the threshold and staleWarnedAt nil → send ONE warning text to the route's recipient (`⚠️ 【<name>】 hasn't produced a run since <plain-words age>. Check /codex automations or the Codex app.`, kind .automation, tagged via the route thread when it exists) and stamp staleWarnedAt.
- `/status` appends `Automations: N routes (M stale)` when routes exist; `/codex automations` marks stale routes with ⚠️ and plain-words age.
- Tests: warning fires once and only once; delivery clears staleWarnedAt and re-arms; never-delivered routes measure from createdAt; status/automations text shapes.

### Task 3: Docs + version 0.7.0

**Files:** docs/BRIDGE_GATE_GOALS.md (Goal 10: automation-channel rows — deterministic suites, live reply-to-digest-continues-thread evidence, staleness warning evidence via a short threshold), docs/KNOWN_LIMITATIONS.md (update automation bullets: proactive channel semantics, at-most-once, newest-run-only backfill), CHANGELOG.md 0.7.0, VERSION/BridgeVersion/app fallback, consistency script.

---

## Gate (before merge)
Deterministic suites; live: next real digest arrives tagged 【morning-news-and-weather-digest】; replying to it continues the heartbeat thread; `/codex automations` shows the route healthy; staleness warning verified with a temporarily short threshold.

---

## Carry-overs (recorded from final review, 2026-07-04 — both Low, non-blocking)

- The bridge's automation write path now goes through the in-memory state box:
  a route present on disk but absent from the box (out-of-band creation while
  the helper runs) is skipped every poll until restart. Normal operation
  creates routes via the bridge, and `codexmsgctl automation-forward` still
  works from disk; fix by re-syncing the box from disk before the scan if
  out-of-band route creation ever becomes a real workflow.
- A delivered run whose `completedAt` predates the staleness warning stamp
  does not clear `staleWarnedAt` (merge resurrects the stamp over the clear),
  so a second stale episode after such a delivery never warns. Self-heals on
  any run completing after the stamp; fix by clearing on `lastDeliveredAt`
  advance rather than comparing against `completedAt`.
