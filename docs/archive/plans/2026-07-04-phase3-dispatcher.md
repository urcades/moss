> Status: Superseded; the dispatcher shipped and was removed in 0.9.0.

# Phase 3: Model-Based Dispatcher Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development or superpowers:executing-plans.

**Goal:** Route unanchored texts to the right thread by a fast model call instead of always opening a new thread — natural language replaces pseudo-commands as the primary routing UX (spec §7: confident default, never ask).

**Architecture:** Routing layers 1–3 (anchors, pending-question match, local commands) are untouched. Layer 4 changes at ONE seam: `startPromptBatch` currently sends every `threadKey == nil` batch to `resolveOrCreateThread` (new thread). Phase 3 inserts a dispatch step before it: a one-shot Codex call (no session, dispatch model, short timeout) sees a registry digest + the batch text and returns strict JSON `{"action":"continue"|"new","threadKey":"...","name":"..."}`. `continue` re-targets the batch to the existing live thread (if that thread is running, the items append to its keyed pending batch and the Phase 2 queued-ack machinery covers acknowledgment); `new` proceeds to thread creation using the proposed name as the slug preview. ANY dispatcher failure (disabled, timeout, malformed JSON, unknown key) falls back to Phase 1 behavior — new thread — and can never block the pipeline.

**Baseline:** fix/followups @ 9ffe5c1. Spec §7. Version target: 0.6.0.

**Conventions:** as Phase 1/2 plans (custom runner, ISO stamps, injected now(), mutateStateAndSave, explicit git adds). Tests in a new Sources/BridgeCoreTests/TestsDispatcher.swift with `runDispatcherTests()` registered once in BridgeCoreFocusedTests.main().

**Deliberate scope decisions (document in KNOWN_LIMITATIONS):**
- The dispatcher is OFF unless `codex.dispatchModel` is configured (nil default) — Phase 1 behavior is the shipped default until the user opts in.
- 👎-reroute from the spec's table is NOT implemented (Phase 2 already assigned 👎-on-reply to rethink/cancel); the correction path for a misroute is an explicit new-thread escape hatch: a message starting with `/new ` (with trailing text) forces `action = new` for that batch, skipping the dispatcher.
- Thread summaries are maintained bridge-side without extra model calls: `resolveOrCreateThread` seeds `summary = buildBatchPreview(batch)` on creation, and job completion updates it to the completed batch's preview. Good enough for the dispatcher digest.

---

### Task 1: Config + dispatch decision engine

**Files:** Models.swift (CodexConfig.dispatchModel: String?, trailing optional), Stores.swift (effective accessor + validation: non-empty when present), new Sources/BridgeCore/ThreadDispatch.swift, tests.

ThreadDispatch.swift contains the pure pieces (fully unit-testable, no service dependency):
- `struct ThreadDispatchDecision: Equatable { enum Action { case continueThread(key: String); case newThread(name: String?) } ... }`
- `dispatchPrompt(registryDigest: [BridgeThread], batchText: String) -> String` — instructs strict JSON only, lists live threads as `key | status | summary | last activity`, states the tie-break rule: prefer `new` unless the message plainly continues an existing thread's work.
- `parseThreadDispatchDecision(_ raw: String, liveKeys: Set<String>) -> ThreadDispatchDecision?` — tolerant of code fences/surrounding prose (extract first JSON object), returns nil for malformed/unknown action; `continue` with a key not in liveKeys → nil (fallback), `new` passes an optional name through.
- Unit tests: prompt contains digest lines; parser accepts clean JSON, fenced JSON, prose-wrapped JSON; rejects unknown keys/actions/empty; name pass-through.

### Task 2: Wire the dispatcher into startPromptBatch

**Files:** BridgeService.swift, tests.

- New `dispatchRouteIfEnabled(for batch: PendingBatch, config: BridgeConfig) async -> ThreadDispatchDecision?`: returns nil when `dispatchModel` nil, batch.threadKey != nil, batch is a smoke/probe batch, or fewer than 1 live thread exists (nothing to continue into — skip the model call entirely). Otherwise builds a one-shot invoke: `var c = config; c.codex.model = dispatchModel; c.timeoutMs = min(config.timeoutMs, 30_000)`, `PromptRequest(promptText: dispatchPrompt(...), attachments: [], threadName: "Route message")`, `makeCodex(c).invoke(request, sessionId: nil, onEvent: nil)` (precedent: draftCodexAutomationSpec). Parse; log decision via logBridgeServiceInfo; any throw → nil.
- `startPromptBatch`: for unrouted batches, first check the `/new ` escape hatch (first item's text prefix, case-insensitive; strip the prefix from the prompt text and force new-thread with the remainder as preview); else await `dispatchRouteIfEnabled`; on `.continueThread(key)` set `batch.threadKey = key` before `resolveOrCreateThread` (which already reuses live keyed threads); on `.newThread(name)` pass the proposed name into thread creation as the slug preview (fall back to buildBatchPreview when nil/empty). Everything else unchanged.
- Summaries: `resolveOrCreateThread` seeds `summary`; the job-completion path updates `thread.summary` to the batch preview (inside the existing completion mutation).
- Service tests (donor fixtures: TestsAggregatorService.swift): dispatcher-disabled → new thread (unchanged behavior pinned); fake backend returning `{"action":"continue","threadKey":"blog"}` → batch runs on blog's session, no new thread; continue-at-RUNNING-thread → items land in blog's keyed pending batch (queued) — assert no second concurrent job and the queued batch runs after; malformed/unknown-key responses → new thread fallback; `/new build me a parser` → new thread named from "build me a parser", dispatcher never invoked (assert zero dispatch invocations on the fake); summary seeded and updated after completion.

### Task 3: Docs + version 0.6.0

**Files:** docs/KNOWN_LIMITATIONS.md, docs/BRIDGE_GATE_GOALS.md (Goal 9: dispatcher rows incl. live continue-routing evidence + disabled-by-default note), CHANGELOG.md, VERSION, BridgeVersion.swift + app fallback in MessagesCodexBridgeApp/main.swift, mossctl configure docs if codexmsgctl exposes config setting (check `mossctl configure` surface in codexmsgctl-swift/main.swift — if it has per-key config setters add `--codex-dispatch-model`; if it's file-edit-only, document the config key instead).

Consistency script green; all suites green.

---

## Gate (before merge)
Deterministic suites; live evidence once the user sets `codex.dispatchModel`: an unanchored follow-up text routes into the existing thread (tagged reply, same session), a clearly-new topic opens a new thread, `/new` escape hatch works. Documented as opt-in.

---

## Before default-on (recorded from review, 2026-07-04)

`dispatchRouteIfEnabled` runs inside `startPromptBatch`, which the queued-job
drain executes on the tick loop's path — so a slow dispatch call can hold the
poll loop for up to the full `threadDispatchTimeoutCapMs` (30s), delaying
message pickup and other queued work for that window. Acceptable while the
dispatcher is opt-in; before it becomes the default, either move the dispatch
call off the tick loop (into the job task, alongside the Codex invocation it
precedes) or drop the timeout cap to ~10s.
