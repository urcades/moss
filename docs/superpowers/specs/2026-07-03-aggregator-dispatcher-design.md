# Aggregator/Dispatcher Design — Messages Chat as a Multiplexer over Concurrent Codex Threads

**Date:** 2026-07-03
**Status:** Approved by user (design dialogue 2026-07-03); Phase 1 implementation authorized
**Baseline:** main @ 66a4416 (post-hardening-pass)

## 1. Goal and Context

Today the bridge models one Messages chat as one Codex session with one active job:
a remote control around a single thread. This design evolves it into an
**aggregator and simultaneous dispatcher**: one chat multiplexes many concurrent,
first-class Codex app-server threads (projects, one-off tasks, and a standing
"desktop" thread for machine-level work via computer use / Chrome), with natural
addressing instead of pseudo-commands.

Motivating observations:

- Codex's app-server protocol now treats threads as first-class objects
  (`thread/start`, `thread/resume`, `thread/list`, child threads, delegation).
  The bridge consumes almost none of this.
- OpenAI's Codex Remote commoditizes "trigger Codex from a phone." The bridge's
  durable value is what iMessage uniquely offers: an ambient, conversational,
  two-way channel over *many* strands of work.
- Messages already has a native addressing system the bridge ignores: inline
  replies and tapbacks are readable rows in `chat.db`.

### Non-goals (explicitly rejected or deferred)

- **Approval gating.** The bridge stays `approvalPolicy: "never"` +
  `sandboxPolicy: "danger-full-access"`. The user intentionally runs dangerously;
  the trusted-sender allowlist remains the trust boundary. What we DO build is a
  steering/question channel (§6) — interaction, not permission.
- **Group chats / multiplayer.** Deferred. Single-player system for now.
- **A `/skills` launcher.** Skills already trigger from natural language inside a
  session; the dispatcher makes them reachable without new surface.
- **Concierge/orchestrator architecture.** Considered and rejected: one mega-thread
  delegating children keeps the bridge simple but grows unbounded context, is less
  legible in Codex.app, and pays an orchestrator round-trip per message. Chosen
  architecture is bridge-side dispatch over first-class threads (a thread can still
  fan out subagents itself; the bridge relays child progress).

## 2. Architecture Overview

```
Messages chat (trusted sender)
   │  polls chat.db: texts, inline replies, tapbacks
   ▼
Routing layers (cheapest first)
   1. inline-reply / tapback anchor  → anchored thread
   2. unique waiting question match  → that thread's pending input
   3. local command (/status, /threads, …)  → bridge
   4. model dispatch (Phase 3)       → continue X | new thread | steer X
      (until Phase 3: anchored → that thread; otherwise → new thread)
   ▼
Per-destination batching (11s window per routed destination)
   ▼
Thread registry: [ThreadKey: BridgeThread] — concurrent jobs (cap ~3)
   │  each job: codex app-server thread, per-thread cwd, streaming events
   ▼
Tagged outbound: 【name】 text/attachments → ReplySink → GUID recorded per thread
```

## 3. State Model

`BridgeState` changes (per-chat where noted; merge rules must follow the
forward-biased conventions in `Stores.swift` — see §9):

```swift
// Replaces the single activeJob/codexSession pair.
public struct BridgeThread: Codable, Sendable {
    var key: String                  // stable slug, e.g. "blog", "moss", "desktop", "task-7f3a"
    var displayName: String          // human tag used in 【name】
    var recipient: String            // originating chat identity (mirrors CodexAutomationRoute)
    var service: String              // "iMessage" | "SMS" — replies/steering always return here
    var codexThreadId: String?       // app-server thread id (nil until first turn)
    var cwd: String                  // per-thread working directory
    var status: ThreadStatus         // idle | running | waitingForUser | failed
    var summary: String?             // one-line, dispatcher-maintained
    var createdAt: Date
    var lastActivityAt: Date
    var expiresAt: Date?             // per-thread TTL (default 4h idle), nil = pinned
    var activeJob: ActiveJob?        // at most one per thread
    var pendingInteractiveCallback: PendingInteractiveCallback?  // moves here from top level
    var closedAt: Date?              // tombstone — required for forward-biased merge (§9)
}

// New top-level fields
var threads: [BridgeThread]?             // registry (replaces codexSession + activeJob)
var sentMessageIndex: [SentMessageRef]?  // GUID → thread key, ring buffer (last ~200)
public struct SentMessageRef: Codable, Sendable {
    var guid: String        // chat.db message GUID of a bridge-sent message
    var threadKey: String
    var sentAt: Date
    var kind: SentKind      // reply | progress | question | automation
}
```

Compatibility: on first load after upgrade, a legacy `codexSession` +
`activeJob` migrates into a single registry entry named `main` (preserving thread
id and TTL) so an in-flight session survives the deploy. Legacy fields are then
left nil and pruned on next save.

**Standing `desktop` thread:** created lazily on first machine-level route,
`cwd = ~`, `expiresAt = nil` (pinned). Codex chooses its own tools there
(computer use, Chrome); the bridge does nothing special beyond the cwd.

**Global default `cwd`** (`BridgeConfig.codex.cwd`) becomes the default for new
threads; each thread carries its own.

## 4. Concurrency Model

- One async job task per running thread; `maxConcurrentThreads` config (default 3).
  Routing to a thread whose job is running produces steering (§6); routing beyond
  the cap queues the batch (existing pending-batch machinery, now per-thread).
- One `codex app-server` connection per running job (process-per-job, as today).
  A shared single connection multiplexing turns is a possible later optimization;
  process-per-job preserves today's crash-isolation and `/cancel` (kill-pid) story.
- Progress throttling (`longTaskProgressIntervalMs`, default 30s) becomes
  per-thread. Outbound sends remain serialized through the existing ReplySink path
  (AppleScript is inherently serial) — interleaving is at message granularity,
  which the 【name】 tags make legible.
- Recovery: `lastRecoverablePromptBatch` and crash recovery become per-thread
  (recoverable batch stores its thread key).

## 5. Native Addressing (inline replies + tapbacks)

`MessagesSource` reads two additional signals from `chat.db`, both scoped to
trusted senders as today:

- **Inline replies:** `message.thread_originator_guid` → if it matches a
  `sentMessageIndex` GUID, the text routes to that thread (layer 1).
- **Tapbacks:** associated-message rows (`associated_message_guid`,
  `associated_message_type` 2000–2005 add / 3000–3005 remove) anchored to a
  bridge-sent GUID. Removals are ignored in v1.

To populate `sentMessageIndex`, `ReplySink`'s post-send verification (which
already locates the outgoing row in the Messages DB) additionally records the
row's `guid`. If verification can't find the row (send unverified), no index
entry is written — the message simply isn't anchorable, which is acceptable.

**Tapback vocabulary v1** (anything else ignored):

| Tapback | On a question message | On progress/result | On a routing-tagged reply |
|---|---|---|---|
| 👍 (2001) | answer: yes / accept proposed default | acknowledge (no-op) | confirm routing (no-op) |
| 👎 (2002) | answer: no | steer: "stop and rethink current approach" | reroute: undo routing, re-dispatch as new thread |
| ❓ (2005) | — | steer: "summarize plainly what you're doing and why" | same |

Tapbacks arrive as normal polled rows; they are routed at layer 1 and never
create new threads. The bridge cannot *send* reactions; acknowledgment is the
resulting behavior.

## 6. Steering and Question Relay

- `item/tool/requestUserInput` (and MCP elicitation) events stop being
  auto-declined. The event becomes a tagged text ending in the question;
  the thread enters `waitingForUser` with a per-thread
  `pendingInteractiveCallback`.
- **Ack-and-inject:** because app-server interactive callbacks have short
  deadlines (~10s observed), the RPC is answered immediately —
  with the user's reply if one is already pending, otherwise with a placeholder
  ("User was asked over Messages; continue with your best judgment, a steering
  message will follow if they respond") — and the human's later reply is
  delivered as a **steering injection** into the running turn. If the turn has
  already completed, the reply becomes a normal follow-up turn on that thread.
  If live probing shows current app-server callbacks can be held open longer,
  hold instead of ack — the plan includes a probe task to decide this
  empirically; ack-and-inject is the guaranteed-safe default.
- **Mid-turn texts:** a message routed to a thread whose job is running is
  steering, not a queued prompt. Bridge acknowledges with a one-liner:
  `(steering 【blog】)`. Steering uses the app-server's current mechanism for
  injecting user input into an active turn; if unavailable, fall back to
  interrupt-and-resume with the message prepended (decided by the same probe).

## 7. Dispatcher (Phase 3)

Layer 4 for unanchored, non-command texts. A dedicated, cheap model call —
`dispatch` request on a lightweight app-server turn (configurable
`codex.dispatchModel`, intended for a fast/mini model; sub-second,
few-hundred-token) — receives the registry digest (key, name, status, summary,
lastActivity, cwd) plus the message, and returns strict JSON:

```json
{ "action": "continue" | "new" | "steer",
  "threadKey": "blog",            // for continue/steer
  "name": "blog-redesign",        // for new
  "cwd": "/Users/moss/Sites/blog" // optional, for new; default global cwd
}
```

- **Confident default, always.** No clarifying questions from the dispatcher.
  Misroutes are cheap by design: 👎 on the tagged response undoes the routing
  and re-dispatches as a new thread; an inline reply overrides everything.
- Malformed/failed dispatch → fallback = Phase 1 behavior (new thread), so the
  dispatcher can never wedge routing.
- The dispatcher also maintains `summary` per thread (updated from turn
  completions, best-effort).
- Until Phase 3 ships, layer 4 is static: **new thread per unanchored prompt**,
  with inline replies as the way to continue work. This is deliberately usable
  on its own.

## 8. Automations as the Proactive Channel (Phase 4)

Blocked on the separate diagnosis task (morning-digest automation unseen since
2026-06-04; `lastSeenSessionId` frozen — detection seam, not send path). Once
fixed:

- Automation runs deliver as tagged texts (`【digest】…`) through the same
  outbound path, and their sent GUIDs are indexed so tapbacks/replies on an
  automation message steer or interrogate it like any thread.
- Automation route management goes through the dispatcher ("stop sending me the
  morning digest" → steer to the automations context), with `/codex automations`
  kept as the escape hatch.

## 9. Merge and Persistence Rules

Per house convention (forward-biased merges in `Stores.swift`):

- `threads` merges by `key`: union of both sides; per-key, newest
  `lastActivityAt` wins field-wise, except **tombstones win**: a `closedAt`
  newer than the other side's `lastActivityAt` keeps the thread closed
  (mirrors the deletions-need-explicit-support rule).
- `sentMessageIndex` merges by GUID union, pruned to the ring-buffer cap by
  `sentAt` (prune-survival mirrors the stream-publish-ledger fix from the
  hardening pass: pruned entries must not resurrect via merge — the cap is
  enforced after union).
- All new timestamps flow through the existing clock-injection seams where they
  exist; new code takes a `now()` injection rather than calling `Date()`
  directly (avoids extending the known `Date()` debt).

## 10. Command Surface Changes (escape hatches, not primary UX)

- `/threads` — registry overview: tag, status, summary, age, cwd.
- `/status` — extended to show all running/waiting threads (existing single-job
  view generalizes).
- `/cancel` — with no anchor: cancels the sole running thread if unambiguous,
  else lists candidates; inline-reply `/cancel` cancels the anchored thread.
- `/reset` — anchored: resets that thread. Unanchored: unchanged legacy meaning
  (resets `main`) plus hint text.
- `/codex open` — anchored variant opens that thread's `codex://threads/{id}`.
- New smoke variants: `/codex smoke multithread`, `smoke reply-anchor`,
  `smoke tapback`, `smoke steering` (Phase-matched).

## 11. Error Handling

- Job failure marks its thread `failed` with a tagged failure text; the thread
  remains resumable (next routed message retries with same codexThreadId; a
  second consecutive failure suggests `/reset` in the reply text).
- Registry cap: threads expire per-TTL; expired threads are tombstoned, and the
  registry keeps at most `maxThreads` (default 12) non-pinned entries by
  last activity.
- Anchor misses (reply to a message older than the ring buffer) fall through to
  layer 4 with a notice line so the user knows the anchor didn't take.
- Dispatcher outage → static fallback (§7). Steering unavailability → probe-decided
  fallback (§6). Neither can block the pipeline.

## 12. Testing (four-evidence gate, per docs/BRIDGE_GATE_GOALS.md)

1. **Deterministic fake-runtime** (`swift run BridgeCoreTests`): registry merge
   laws (union, newest-wins, tombstone-wins, prune-survival); routing layer
   precedence; per-destination batching; concurrency cap + queueing; ack-and-inject
   callback flow; tapback/inline-reply parsing against fixture rows; legacy-state
   migration.
2. **CLI smoke markers**: new smoke variants per phase (§10).
3. **Live trusted-Messages evidence**: real chat runs demonstrating two
   concurrent threads with tagged interleaved output; reply-anchored steering;
   tapback answer to a live question.
4. **Doctor agreement**: Doctor/status extended to report registry counts and
   the new config knobs; must agree with state.json.

## 13. Phasing

| Phase | Scope | Ships value as |
|---|---|---|
| 1 | Registry, concurrency, tagging, sent-GUID index, inline-reply anchoring, per-destination batching, migration, `/threads` | Concurrent projects with reply-to-continue |
| 2 | Tapbacks, question relay, steering (probe + ack-and-inject) | Steerable long tasks, zero-typing answers |
| 3 | Model dispatcher + summaries + 👎 reroute | NL routing; commands become optional |
| 4 | Automation channel promotion (post-diagnosis) | Codex texts first |

Each phase: its own implementation plan, its own gate pass, mergeable alone.

## 14. Config Additions

`codex.maxConcurrentThreads` (3), `codex.maxThreads` (12),
`codex.dispatchModel` (nil → dispatcher disabled even in Phase 3 builds),
`codex.threadTtlMs` (replaces `sessionTtlMs`; legacy key honored),
per-thread `cwd` (runtime, via dispatcher or `/threads set-cwd` escape hatch).
