# Durability Architecture: Codex-Led Bridge Design

**Governing principle (user-stated, binding for all future phases):**
Codex is the deciding factor in bridge architecture. Never rebuild what
Codex provides; never depend on what Codex doesn't guarantee. The bridge
must not break silently when Codex updates.

The bridge is simple, durable infrastructure whose shape is dictated by
Codex's own capabilities: the agent orchestrates (threads, automations,
multitasking) with tools it durably has; the bridge is the trustworthy
pipe between chat.db and Codex that notices — loudly — when Codex drifts
underneath it.

## The four-layer policy table

| Codex surface | Bridge policy | Why |
| --- | --- | --- |
| **`codex` CLI (`codex exec`, on-disk binary)** | **Preferred agent surface.** Bridge-turn agents durably have shell plus the CLI; the orchestration instructions teach `codex exec` for separate-session work. The bridge itself shells out only for narrow probes (`--version`, `generate-json-schema`). | Shell + CLI exist in every bridge turn (verified by capability audit); CLI flags are versioned and fail loudly. |
| **App-server protocol (stdio JSON-RPC)** | **Consume minimally + drift-verified.** The bridge speaks exactly the frozen method set below and nothing more; every consumed method is drift surface. The Task 1 surface check re-verifies the set against `codex app-server generate-json-schema` on startup and daily, and warns the primary recipient BEFORE a missing method breaks silently. New methods (e.g. `turn/steer`, `thread/fork`, `thread/goal/*`) are adopted only when a concrete UX need arrives, gated by that check. | The protocol is self-describing (87 client methods, 68 notifications as of codex-cli 0.142.5) but unversioned from the bridge's point of view — the schema diff is the only early warning available. |
| **`~/.codex` files (automations, session rollouts)** | **Defensive scan + loud drift diagnostics.** Automation results are relayed by scanning rollout files with turn-scoped watermarks; agent-created `automation.toml` files are adopted into routes within minutes; a silent automation trips the staleness alarm. The June 2026 heartbeat outage — an automation that went dark for a month with no visible failure — is the canonical case: "active automation with no visible run" must be a loud diagnostic, never silence. | File formats are undocumented and can drift, so every reader degrades to logging + alarms instead of trusting shape; no protocol notification surface exists for automation events, so the file scan remains the correct relay seam. |
| **`codex_app.*` agent tools** | **Never.** These tools (create_thread, automation_update, read_thread, send_message_to_thread) exist only inside Codex desktop-app sessions; a tool_search probe from exec context returns nothing. The bridge, its turns, and its instructions must never reference or rely on them; the orchestration instructions explicitly warn agents off them. | Explicitly non-public app-internal tools with no availability guarantee anywhere the bridge runs. |

## The bridge's exact consumed protocol surface

Frozen in `CodexConsumedSurface` (`Sources/BridgeCore/CodexSurfaceCheck.swift`),
which must track the consumed methods in `CodexAppServerClient.swift` and
`CodexAppServerRequests.swift`. The
drift alarm diffs exactly this list — 28 methods, split 15 HARD / 13 SOFT
— against the generated schema.

Classification rule:

- **HARD** — the bridge function breaks without it (start/resume/run
  turns, blocking approvals, turn completion). Missing = one ⚠️ text per
  episode + Doctor FAIL.
- **SOFT** — consumed but tolerated; the bridge degrades gracefully
  (optional inventory probes, cosmetic naming, streaming deltas,
  decline-only responders). Missing = "tolerated drift" Doctor note +
  info log; never a text, never a FAIL.

Client requests the bridge sends (checked against `ClientRequest.json`):

- `initialize` — HARD
- `thread/start` — HARD
- `thread/resume` — HARD
- `thread/name/set` — SOFT (cosmetic thread naming)
- `thread/read` — HARD
- `turn/start` — HARD
- `mcpServer/tool/call` — HARD
- `skills/list` — SOFT (optional inventory probe)
- `plugin/list` — SOFT (optional inventory probe)
- `app/list` — SOFT (optional inventory probe)
- `mcpServerStatus/list` — SOFT (optional inventory probe)

Server requests the bridge answers mid-turn (`ServerRequest.json`):

- `item/commandExecution/requestApproval` — HARD
- `item/fileChange/requestApproval` — HARD
- `execCommandApproval` — SOFT (legacy decline-only responder)
- `applyPatchApproval` — SOFT (legacy decline-only responder)
- `item/tool/call` — HARD
- `item/tool/requestUserInput` — SOFT (decline-only responder)
- `mcpServer/elicitation/request` — SOFT (decline-only responder)
- `item/permissions/requestApproval` — SOFT (decline-only responder)
- `account/chatgptAuthTokens/refresh` — SOFT (decline-only responder)
- `attestation/generate` — SOFT (decline-only responder)

Server notifications the turn collector interprets (`ServerNotification.json`):

- `thread/started` — HARD
- `turn/started` — HARD
- `item/agentMessage/delta` — SOFT (streaming nicety; final text arrives in `item/completed`)
- `item/completed` — HARD
- `error` — HARD
- `turn/completed` — HARD
- `thread/status/changed` — HARD

The bridge-synthesized `bridge/serverRequest/resolved` /
`bridge/serverRequest/unsupported` names are internal diagnostics, not
protocol methods, and are excluded from the check.

## How drift is detected and reported

- **Startup + daily:** `codex app-server generate-json-schema --out <tmp>`
  runs detached from message flow with a bounded timeout; `codex --version`
  is recorded alongside.
- **All hard methods present:** info log; `state.codexSurfaceCheck.lastVerifiedAt`
  advances (forward-biased merge — verification never regresses).
- **Missing HARD methods, or generation failing in a new way:** ONE warning
  text to the primary recipient per (missing set, codex version) episode,
  plus a Doctor FAIL row; a version change or a changed missing set re-arms
  the warning.
- **Missing SOFT methods (tolerated drift):** info log plus a Doctor
  "tolerated drift: <methods>" note; the check still verifies, never texts,
  never FAILs.
- **Schema generation unavailable (older codex):** silent Doctor note, never
  a text.
- **Transient failure (spawn/timeout):** log-only; the last verification
  stands, the next attempt retries within ~1h instead of consuming the 24h
  cadence, and an open generation-failed episode's detail is preserved.
- **Doctor:** the "Codex surface" section shows codex version,
  lastVerifiedAt, the hard/soft method counts, and any missing or tolerated
  list — from persisted state, with no subprocess work at doctor time.

## Explicitly NOT built (durability decisions, recorded)

- No bridge-side adoption of `turn/steer`, `thread/fork`,
  `thread/name/set`-beyond-current-use, `thread/goal/*`, etc. — they exist
  in the protocol, but every consumed method is drift surface; adopt only
  when a concrete UX need arrives, gated by the surface check.
- No `thread/list` discovery or title-based task identity. The bridge starts a
  slice task once, persists the returned thread id against its deterministic
  local slice identity, and resumes that id directly. `thread/name/set`
  remains cosmetic and soft-failing.
- No dependence on `codex_app.*` agent tools, ever.
- No persistent app-server event subscription for automation results — the
  file scan is the more durable seam and already hardened.
- No model-selected conversation routing. Deterministic receipt-time slices,
  reply context, and prose orchestration are the model. (Phase 6 removed the
  older escape hatches; v0.10.0 replaced the sliding primary with fixed slices.)

## Fixed Moss conversation slices (v0.10.0)

The ordinary Messages conversation uses a deliberately small identity model:
the deterministic `America/New_York` receipt-time slice stored in bridge state.
Day runs from 6:00 AM inclusive to 6:00 PM exclusive; Night runs from 6:00 PM
inclusive to 6:00 AM exclusive and is labeled by the date on which the evening
begins. New tasks are created lazily and titled exactly `MMMM d (Day)` or
`MMMM d (Night)` using a stable English locale. The deterministic local identity
is independent of that title, for example `slice-2026-07-12-night`; the civil
slice end is a fixed expiry that successful turns do not extend.

`receivedAt` is authoritative, so delayed historical messages route to their
historical task instead of whichever task happens to be newest when the helper
processes them. A missing or invalid receipt timestamp falls back to processing
time with a helper-log warning; malformed metadata never drops a prompt.
Resolution happens before batching, which prevents boundary-crossing messages
from sharing a prompt batch.

The cwd is a portable runtime setting rather than a hardcoded application
default. `mossctl configure --codex-cwd PATH` validates that `PATH` is absolute
and names an existing directory; it can be combined with `--preserve-safety` so
a cwd-only update cannot reset safety settings. This deployment sets it to
`/Users/moss/Developer/Moss`. Cwd is the durable Codex project-grouping surface,
while the persisted app-server thread id is the only resume identity.

At 6:00 AM or 6:00 PM, an in-flight turn may finish in the prior task while a
new message starts the next task. That overlap is expected and bounded by the
existing job queue. `/new` and `/reset` never create tasks or override slice
routing. They return guidance to request separate work naturally, so commands
cannot violate the one-task-per-slice model.

Automation execution sessions remain separate and retain their heartbeat target
thread ids and delivery watermarks. A person's reply to an automation delivery
is ordinary conversation input: it routes by receipt time into the Day/Night
task and carries the quoted delivery as context without resuming or renaming the
automation execution session.

Control traffic remains anchor-aware: tapbacks, callbacks, cancellation, and
inspection commands still act on their referenced task. Upgrade cutover closes
only open, non-pinned conversation records whose saved cwd differs from current
configuration. It does not rewrite existing Codex history, pinned automations,
automation execution sessions, SQLite, rollout files, or global app state.

## Subtraction (Phase 6)

Subtraction is the durability principle in action: every deleted line is
drift surface Codex can no longer break. At v0.9.0, sticky continuity, prose
orchestration, and the automation channel carried the model; that release
removed what the thin model no longer needed:

- **The model-based dispatcher** (`ThreadDispatch.swift`,
  `codex.dispatchModel`): shipped inert and opt-in, never enabled live.
  Sticky continuity was the one layer-4 router until fixed slices replaced it
  in v0.10.0.
- **The `/new <text>` forking escape hatch**: there is no bridge-side
  forking UX. v0.9.0 retained bare `/new`/`/reset` as a start-fresh correction;
  v0.10.0 superseded that behavior with fixed slices, where neither command
  creates a task or overrides its receipt-time destination.
- **The `/threads` command**: the `Threads: N live (M running)` /status
  summary line remains.
- **Thread-cap machinery** (`enforceThreadCap`, `codex.maxThreads`): with
  forking gone, registry growth is structurally bounded. TTL hygiene
  (`expireIdleThreads`) remains.
- **The `codex.maxConcurrentThreads` knob**: replaced by a hardcoded
  internal bound (3); drainQueue gating itself stays (reply-to-digest turns
  run beside the primary).
- **Keyed recoverable-batch slots**: back to the single legacy
  `lastRecoverablePromptBatch` slot (the field never left). Multi-slot
  recovery served concurrent user forks, which no longer exist; automation
  threads re-deliver via their own watermark path. Old state.json files
  carrying the keyed list still decode and fold.
- **The `multithread` smoke**: multi-thread UX is gone; all other smokes
  remain as gate evidence for surviving features (including all publishing
  smokes).

Untouched by the Phase 6 subtraction: StreamPublisher and the whole
blog/website-publishing path (core to this machine's existence), chat.db polling
and trusted senders, the thread registry, interactive-callback relay, tapback
vocabulary v1, inline-reply context, the automation channel end-to-end, the
Codex surface drift alarm, and Doctor/repair/recovery. v0.10.0 changes only the
ordinary conversation's placement and routing policy from sliding continuity to
fixed Day/Night tasks.
