> Status: Superseded by the completed steering release and later fixed-slice routing.

# Phase 2: Tapback Steering + Question Relay Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans. Steps use checkbox syntax.

**Goal:** Give tapbacks their meaning (👍/👎/❓ anchored to bridge messages), make Codex's questions anchorable and answerable precisely, and acknowledge steering texts queued at running threads.

**Architecture:** Builds directly on Phase 1's thread registry, sent-message index, and the EXISTING interactive-callback relay (discovered stronger than the spec assumed: `handleAppServerInteractiveCallback` in BridgeService.swift already texts the question and blocks the RPC up to `config.timeoutMs - 1s` — no ack-and-inject machinery is needed for questions; the spec §6 "10s callback deadline" concern does not apply to the current implementation). Mid-turn input injection into a live Codex turn is NOT attempted in Phase 2 (no steering RPC in the bridge's app-server client); steering is expressed as tapback-driven actions and queued follow-up turns with immediate acknowledgment. Document this as the Phase 2 descope.

**Baseline:** branch off main @ d023fd4 after fix/followups merges. Spec: docs/superpowers/specs/2026-07-03-aggregator-dispatcher-design.md §5–6. Version target: 0.5.0.

**Conventions:** identical to the Phase 1 plan (custom test runner, ISO timestamps, injected now(), mutateStateAndSave-only thread mutations, explicit git adds). New tests go in Sources/BridgeCoreTests/TestsSteering.swift with aggregator `runSteeringTests()` registered once in BridgeCoreFocusedTests.main().

**Descope (Phase 2, shipped in v0.5.0):** mid-turn input injection into a live Codex turn is NOT part of Phase 2 — the bridge's app-server client has no steering RPC, so nothing is injected into a running turn. Steering is expressed entirely as tapback-driven actions (👍/👎 answer a pending question, 👎 cancels a running thread or queues a rethink on an idle one, ❓ returns thread status) plus queued follow-up turns: an anchored text at a RUNNING thread appends to that thread's next batch and is acknowledged exactly once per batch open with `(queued — applies when the current step finishes)`.

---

### Task 1: Info-level logging + tag/index the callback and recovery sends

**Files:** Sources/BridgeCore/BridgeService.swift; tests in TestsSteering.swift (new).

- Add `logBridgeServiceInfo(_:)` beside `logBridgeServiceWarning` (same file/log, "INFO" level).
- `handleAppServerInteractiveCallback`: resolve the job's owning thread key (scan threads for activeJob?.jobId == jobId) and send the "Codex needs your input…" text via `sendReplyRecording(..., threadKey: key, kind: .question)` wrapped in `taggedText`. Set the owning thread's `status = ThreadStatus.waitingForUser.rawValue` when the callback is claimed, and restore `.running` when answered / `.failed`-or-`.idle` per existing outcome paths (timeout keeps existing behavior, status back to running since the job continues with a cancel response).
- Same tag+index treatment (kind .question) for the timeout text and `expirePendingInteractiveCallbackIfNeeded`'s text; tag the detached-job recovery text (kind .progress) in `recoverDetachedActiveJobIfNeeded`.
- `handleInteractiveCallbackReply`'s confirmation ("Got it. I captured…") tagged + kind .reply with the thread key.
- Tests: callback flow (use the existing app-server-callback smoke/test harness patterns in TestsAppServerRobustness.swift) asserting the question send is indexed in sentMessageIndex with kind question and the thread transitions running → waitingForUser → running.

### Task 2: Tapback routing replaces the Phase 1 skip

**Files:** Sources/BridgeCore/BridgeService.swift (processIncoming + new handler); Sources/BridgeCore/ThreadRegistry.swift (tapback type constants); tests.

- Add to ThreadRegistry.swift:
```swift
/// Apple tapback add-codes (removals are 3000-band and ignored).
public enum TapbackKind: Int, Sendable {
    case loved = 2000
    case liked = 2001
    case disliked = 2002
    case laughed = 2003
    case emphasized = 2004
    case questioned = 2005
}
```
- processIncoming: replace the skip-with-WARNING with `handleTapback(message)` when `associatedMessageType` is in 2000...2005 (3000-band and unknown types: `logBridgeServiceInfo` + return; cursor already advanced by caller).
- `handleTapback` resolution: `normalizedAssociatedMessageGuid(message.associatedMessageGuid)` → `state.sentMessageIndex` lookup (need the full SentMessageRef, not just the key — read then match) → (threadKey, SentMessageKind of the target message). Unresolvable (aged out / not bridge-sent): info log, no reply. Closed thread: info log, no reply.
- Vocabulary v1 (anything not listed: info log, no action):
  - **liked (👍) on a .question message** whose callback is still pending and belongs to that thread's job → answer the callback with `"yes"` (reuse the `markPendingInteractiveCallbackAnswered` path by synthesizing the answer; confirmation text tagged as today). If no pending callback: no-op info log.
  - **disliked (👎) on a .question message** with pending callback → answer `"no"`.
  - **disliked (👎) on .reply/.progress**: if that thread is running → same effect as anchored `/cancel` (reuse `cancelJob(threadKey:)`, reply text as-is); if idle+live → enqueue a follow-up batch on that thread with prompt text: `"The user rejected your previous answer with a thumbs-down. Stop and rethink the approach, then revise."` (goes through the normal per-destination batch → job pipeline; reply arrives tagged).
  - **questioned (❓) on any bridge message**: reply immediately (bridge-side, no Codex call) with a plain-words status of that thread: display name, threadStatus, job preview + lastObservedSummary when running, summary/lastActivity when idle. Tag + kind .progress.
- Tests: fixture-driven `MessageItem`s with associatedMessageGuid/Type through `handleTapback` (expose the narrowest seam needed following the public-for-tests precedent): yes-answer path, no-answer path, dislike-cancels-running, dislike-queues-rethink-on-idle, question-status reply, unresolvable-guid no-op, 3000-band ignored.

### Task 3: Steering acknowledgment for texts queued at running threads

**Files:** Sources/BridgeCore/BridgeService.swift; tests.

- In processIncoming, when `resolveAnchoredThreadKey(message)` resolves to a thread whose key is in `state.runningThreadKeys()`, append to the batch as today AND send a one-line ack (once per batch open, not per message — track via the batch's item count == 1): `taggedText("(queued — applies when the current step finishes)", threadKey: key)`, kind .progress.
- The ack is throttle-exempt but must not double-send for multi-message batches (test this).
- Tests: anchored text at running thread produces exactly one ack and the batch still runs after job completion; anchored text at idle thread produces no ack.

### Task 4: Docs, smokes, version 0.5.0

**Files:** Sources/BridgeCore/BridgeService+Smoke.swift (+whitelist/help in BridgeService.swift), BridgeGateChecklist.swift, docs/BRIDGE_GATE_GOALS.md, docs/KNOWN_LIMITATIONS.md, CHANGELOG.md, VERSION, BridgeVersion.swift, TestsSmokeVariants.swift.

- `/codex smoke tapback`: self-verifying — sends a probe (indexed, kind .reply), synthesizes a ❓ tapback MessageItem at the probe guid, runs it through the real tapback handler, asserts the status reply shape; closes the probe thread on all paths (follow the reply-anchor smoke's structure incl. thrown-error cleanup).
- Update the tapback bullets in KNOWN_LIMITATIONS (tapbacks now act; list the v1 vocabulary and what's ignored); Goal 8 gate rows (deterministic suites; `/codex smoke tapback`; live 👍-answers-question evidence; live ❓-status evidence); CHANGELOG 0.5.0; VERSION/BridgeVersion 0.5.0 + consistency script.
- Document the Phase 2 descope in the plan preamble style: no mid-turn injection; steering = tapbacks + queued follow-ups with ack.

---

## Gate (before merge)
Deterministic suites; `/codex smoke tapback` + existing smokes green; live trusted-number evidence: 👍 answers a pending Codex question, 👎 cancels a running thread, ❓ returns thread status, anchored text at a running thread gets the queued ack; version consistency.
