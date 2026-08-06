# Changelog

## v0.11.0

- Made `swift test` the authoritative discovered, serialized BridgeCore test
  suite and migrated the former integration self-test assertions into it.
- Added deterministic release identity metadata for version 0.11.0, build 7,
  Git revision, tracked-worktree dirty state, executable SHA-256, and signing
  identity across the app, helper, and permission broker.
- Added toolchain preflight and release packaging checks that reject version
  mismatches before producing a release artifact.
- Internalized `BridgeCore`, removed redundant executable test/probe products,
  deleted inert configuration/helpers, and split oversized implementation and
  test support by responsibility.
- Added aggregate runtime metrics, unchanged-save suppression, cached config,
  incremental automation cursors with legacy/shadow/cursor rollout modes, and
  preserved delivery watermarks as the at-most-once authority.
- Added read-only native SQLite support with CLI/shadow/native modes while
  retaining CLI rollback, prepared statements, cancellation, and Full Disk
  Access diagnostics.
- Hardened subprocess execution with concurrent bounded output draining,
  cancellation, explicit timeouts, PID start-identity revalidation, SIGTERM,
  and a two-second process-tree SIGKILL grace.
- Added poll/shadow/event permission-broker modes with event coalescing,
  process-scoped scans, a five-second fallback, a durable seven-day miss-rate
  gate, bounded status writes, and terminated-process observer cleanup.
- Bounded helper, broker, and event logs to five 5 MiB generations; added
  end-tail event reading and report-only eight-day retention for unreferenced
  bridge-owned artifacts with symlink and path-containment protection.
- Measured Codex app-server startup at 34.76 ms median versus 28.835 seconds
  median for short bridge turns. Connection pooling was rejected; one-shot
  isolation remains authoritative.

## v0.10.1

- Added a durable `Notes to Self` inbox. Messages beginning with
  `Note to self:` or `Notes to self:` (case-insensitive) route to one lazy,
  pinned, non-expiring Codex thread instead of a Day/Night slice. Successful
  capture replies exactly `Noted.`; the original text and attachments remain
  in the thread for intentional later synthesis.
- Tapbacks are now first-class inbound conversation events. The bridge reads
  custom reaction glyphs (`associated_message_emoji`, including type 2006),
  routes ordinary adds and all removals to the exact indexed task they target,
  and asks Codex to respond only when useful. Existing 👍/👎 answers on pending
  questions, 👎 cancel/rethink behavior, and ❓ status behavior remain intact.
- Ordinary Apple Messages conversation now lives in lazy, fixed
  `America/New_York` tasks: Day is 6:00 AM–6:00 PM and Night is
  6:00 PM–6:00 AM, titled in stable English as `MMMM d (Day)` or
  `MMMM d (Night)` using the date on which each slice begins. Empty slices
  create no task.
- Added `mossctl configure --codex-cwd PATH`; it accepts only an absolute path
  to an existing directory and can be combined with `--preserve-safety`. This
  deployment uses `/Users/moss/Developer/Moss` so Codex groups conversation
  tasks under the Moss project, while the application default remains portable.
  The bridge persists the thread id returned by `thread/start`; it does not use
  `thread/list` or task titles as identity.
- Routing uses each message's persisted receipt time. Delayed historical input
  returns to its historical slice, and work may overlap a 6:00 boundary: the
  old task can finish while post-boundary input starts the new task. If a
  receipt timestamp is missing or invalid, the bridge uses processing time and
  emits a helper-log warning instead of dropping the prompt. Slice assignment
  happens before batching, so messages on opposite sides of a boundary cannot
  share a prompt batch.
- Slice titles are enforced with `thread/name/set` on create and resume, with a
  second attempt after the first completed turn. Naming errors are non-fatal and
  retried on the next invocation; deterministic slice ids, never titles, remain
  the routing identity. Fixed slice expiry is not extended by successful turns,
  and legacy `codex.threadTtlMs` remains decodable without controlling slices.
- Automation execution sessions keep their heartbeat targets and lifecycle.
  Human replies to automation deliveries now enter the appropriate Day/Night
  task with quoted delivery context instead of resuming the automation session.
- Upgraded startup closes only open, non-pinned conversation records whose saved
  cwd differs from the configured cwd. Existing history, pinned automations,
  automation execution sessions, and Codex-owned storage are not rewritten.
- Bare `/new` and `/reset` no longer create or close Codex tasks or override
  routing. They return guidance to request separate work naturally; the fixed
  receipt-time slice remains the ordinary conversation destination.

## v0.9.2

- Swipe-replies now carry their focus signal into the prompt: intake
  resolves `thread_originator_guid` to the target message's text (decoding
  `attributedBody` for bridge/agent sends whose `text` column is NULL) and
  prompt assembly quotes it — bounded to 300 characters — as
  `(This is a swipe-reply to …: "…")`. This works for any target, including
  agent-sent messages that were never in `sentMessageIndex` and replies
  within the single sticky thread, where anchor-based routing alone is a
  no-op and Codex previously never saw which message the user meant.
  Thread anchoring for indexed sends is unchanged and still runs first.

## v0.9.1

- Fixed conversational replies being tagged forever once any automation
  exists: pinned automation threads never expire, so they were permanently
  satisfying the ">1 live thread" tag rule. Tagging is now split by intent —
  pinned automation deliveries are ALWAYS tagged with their thread name
  (provenance), while ordinary chat replies are tagged only when more than
  one non-pinned conversational thread is live (with sticky continuity,
  effectively never).

## v0.9.0

Phase 6 subtraction: remove everything the thin model (sticky single
session + prose orchestration + automation channel) no longer needs.
Every removal is listed explicitly; no publishing-related behavior changed.

- Removed the model-based dispatcher entirely: `ThreadDispatch.swift`
  (decision engine, prompt, strict-JSON parser), the `dispatchRouteIfEnabled`
  seam in `startPromptBatch`, the `codex.dispatchModel` knob, its validation,
  and its effective accessor. Sticky continuity is the one layer-4 router;
  its tests (continues-live-thread, excludes-pinned,
  continue-at-running re-queues + acks once) moved into the aggregator suite.
- Removed the `/new <text>` forking escape hatch: the prefix-strip routing,
  the bridgeLocalCommandName special-casing, and the
  pending-callback exemption. Bare `/new` (and `/reset`) keeps its
  start-fresh behavior, now argument-tolerant like `/reset`.
- Removed the `/threads` command and its `/help` line; the
  `Threads: N live (M running)` /status summary line stays.
- Removed thread-cap machinery: `enforceThreadCap` (with its `protecting`
  parameter), the `codex.maxThreads` knob, and validation. TTL hygiene
  (`expireIdleThreads`) is unchanged.
- Removed the `codex.maxConcurrentThreads` knob: drainQueue gating stays,
  bounded by the hardcoded internal `BridgeConstants.maxConcurrentThreads`
  (3).
- Reverted keyed recoverable-batch slots to the single legacy
  `lastRecoverablePromptBatch` slot: deleted `lastRecoverablePromptBatches`
  maintenance (fold/set/take keyed logic, `removeRecoverablePromptBatch`,
  the Stores merge helper and its ForTesting seam, BridgeRepair's keyed
  calls). The destination-scoped pending-batch clear on take is KEPT (it
  prevented real message loss), as is repair's registry-aware job clearing.
  Old state.json files carrying the keyed field still decode (fixture
  test); old config.json files carrying the retired knobs still load.
- Removed the `multithread` smoke (handler, whitelist entry, usage/help
  lines, checklist row, tests). All other smokes stay as gate evidence,
  including every publishing smoke.
- Docs: KNOWN_LIMITATIONS rewritten to the thin model; BRIDGE_GATE_GOALS
  marks Goal 9 and the multithread rows RETIRED (history kept);
  ARCHITECTURE_DURABILITY gains a "Subtraction (Phase 6)" section.
- Untouched by declaration: StreamPublisher and all blog/website-publishing
  capability (routing, ledger, smokes, tests) — zero behavioral changes.

## v0.8.0

- Phase 5 durability: the bridge is now explicitly Codex-led infrastructure
  that cannot break silently when Codex updates (governing principle
  codified in the new `docs/ARCHITECTURE_DURABILITY.md` four-layer policy:
  CLI = preferred agent surface; protocol = consume minimally +
  drift-verified; `~/.codex` files = defensive scan + loud drift
  diagnostics; `codex_app.*` = never).
- Protocol surface drift alarm: the exact 28-method app-server surface the
  bridge consumes is frozen in `CodexConsumedSurface` and re-verified
  against `codex app-server generate-json-schema` on helper startup and
  daily (detached, bounded timeout, all failures degrade to logging).
  Missing methods — or schema generation failing in a new way — send ONE
  ⚠️ warning text per (missing set, codex version) episode and a Doctor
  FAIL row; older codex without the generator is a silent Doctor note.
  Doctor gains a "Codex surface" section (version, lastVerifiedAt,
  required-method count, missing list) rendered from the new
  forward-merged `state.codexSurfaceCheck`.
- Agent orchestration over durable surfaces: bridge instructions now teach
  `codex exec` for separate-session work and file-based
  `~/.codex/automations` scheduling (never the desktop-only `codex_app.*`
  tools), and every prompt carries a bounded bridge-context digest
  (primary thread, other live threads, automation routes with
  healthy/stale) so multitasking resolves in prose — `/new <text>` and the
  opt-in dispatcher are demoted to escape hatches.
- Out-of-band automation adoption (Phase 4 carry-over fix): ACTIVE
  automations on disk without a route are adopted into routes before each
  automation scan pass (rate-bounded, through the in-memory state box so
  the same pass forwards their completed runs), announced with one
  "Watching new automation 【name】" text; the startup morning-digest
  backfill is generalized into a silent adoption pass.

## v0.7.1

- Sticky continuity is now the default routing model: an unanchored text
  continues the sender's most-recently-active live thread instead of
  forking a new one, restoring the single-line-of-conversation feel while
  keeping the whole aggregator (anchors, tapbacks, `/new <text>`, the
  opt-in dispatcher) available for explicit forking. New threads open only
  when nothing is live. With one live thread, replies stay untagged.
- Dispatcher failures now fall back to sticky continuity rather than a new
  thread; the sticky decision also excludes pinned automation threads, so
  ordinary chat can never resume an automation's own session unanchored.
- The primary thread's idle lifetime is now 12 hours (new
  `BridgeConstants.defaultThreadTtlMs`; `codex.threadTtlMs` still overrides).
  Previously threads inherited the 4-hour legacy session TTL.

## v0.7.0

- Automation routes are now first-class proactive threads: forwarding a
  run ensures a pinned registry thread per route (stable persisted
  `threadKey` slugged from the route name, never re-slugged), binds the
  thread's Codex session to the automation.toml heartbeat
  `target_thread_id` when declared (nil for legacy cron automations), and
  performs the thread upsert inside the same mutation that advances the
  at-most-once delivery watermark. Bridge deliveries go through the
  recording send path — tagged 【thread】 text, sent guid indexed with the
  kind `.automation` — so an inline reply to a digest anchors into the
  pinned thread and the follow-up turn resumes the automation's own Codex
  session; ❓/👎 tapbacks work on digests via the Phase 2 vocabulary
  unchanged. The standalone `codexmsgctl-swift automation-forward once`
  path keeps its plain un-indexed sends.
- Added the automation staleness alarm so a silent automation is a loud
  diagnostic instead of an invisible outage: a route whose last delivered
  run — or creation, when never delivered — is older than
  `automationStaleAfterMs` (new config knob, validated positive, 36h
  effective default) gets ONE ⚠️ warning text per episode. The
  `staleWarnedAt` stamp persists before the send (at-most-once, like
  delivery) and a successful delivery clears it inside the delivery
  mutation, re-arming the alarm; the concurrent-save merge keeps the
  clear. `/status` appends `Automations: N routes (M stale)` when routes
  exist and `/codex automations` marks stale routes with ⚠️ and a
  plain-words age.
- Added the deterministic automation channel suite
  (`TestsAutomationChannel.swift`), gate Goal 10 with the live
  reply-to-digest-continues-thread and short-threshold staleness evidence
  required before merge, and the automation-channel bullets in
  KNOWN_LIMITATIONS (proactive semantics, at-most-once delivery,
  newest-run-only backfill).

## v0.6.0

- Added the Phase 3 model-based dispatcher for unanchored texts, opt-in via
  the new `codex.dispatchModel` config key (nil default — Phase 1 new-thread
  behavior remains shipped until the user enables it): a one-shot Codex call
  (no session, dispatch model, 30s-capped timeout) sees a live-thread digest
  (`key | status | summary | last activity`) plus the batch text and returns
  strict JSON `{"action":"continue"|"new",...}`; continue re-targets the
  batch at the existing live thread, new proceeds to thread creation with
  the proposed name as the slug source, and ANY failure (disabled, timeout,
  malformed JSON, unknown key) falls back to a new thread without blocking
  the pipeline. Anchors, pending-question routing, and local commands are
  untouched ahead of it. A present-but-blank `codex.dispatchModel` is
  rejected by config validation.
- Continue decisions targeting a RUNNING thread re-queue the batch items
  into that thread's keyed pending batch (normal order/window semantics;
  the existing drainQueue gating runs it after the current job) and send
  the Phase 2 `(queued — applies when the current step finishes)` ack once.
- Added the `/new <text>` escape hatch: it skips the dispatcher and forces
  a fresh thread named from the remainder (the documented correction path
  for a misroute — there is no 👎-reroute, since Phase 2 assigned
  👎-on-reply to rethink/cancel). Bare `/new` keeps its legacy reset
  behavior.
- Thread summaries are now maintained bridge-side for the dispatcher
  digest without extra model calls: seeded from the creating batch's
  preview and refreshed with the completed batch's preview on job
  completion.
- Added the deterministic dispatcher suite (`TestsDispatcher.swift`) and
  gate Goal 9 documenting the disabled-by-default posture and the live
  continue-routing evidence required before merge.

## v0.5.0

- Gave tapbacks their v1 vocabulary, anchored through the sent-message
  index: 👍/👎 on a pending Codex question answer it yes/no through the real
  callback path, 👎 on a reply/progress message cancels that thread's
  running job or queues a rethink follow-up on an idle one, and ❓ on any
  bridge-sent message replies immediately with that thread's plain-words
  status. Removals (3000-band), unlisted kinds, unresolvable targets, and
  closed threads are info-logged no-ops.
- Tagged and indexed the interactive-callback question, timeout, recovery,
  and confirmation sends (kinds question/progress/reply) and tracked the
  owning thread through running → waitingForUser → running as callbacks are
  claimed and answered; added `logBridgeServiceInfo` beside the existing
  warning logger.
- Acknowledged steering texts queued at running threads with exactly one
  tagged `(queued — applies when the current step finishes)` note per batch
  open — no ack for idle threads, no double-ack for multi-message batches —
  while the queued batch still runs after the current job finishes.
- Added `/codex smoke tapback`, a self-verifying ❓-status probe through the
  real tapback handler with probe-thread cleanup on all paths (including
  thrown errors), plus whitelist, usage, `/help`, and gate checklist
  entries and the new deterministic steering suite.
- Documented the Phase 2 descope: no mid-turn input injection into a live
  Codex turn; steering is tapback actions plus queued follow-up turns with
  an immediate ack.

## v0.4.0

- Added a per-chat thread registry (`BridgeState.threads`) with concurrent
  per-thread Codex jobs capped by `codex.maxConcurrentThreads`, per-thread
  sessions and TTL expiry, and legacy `activeJob`/`codexSession` mirrors plus
  migration so existing tooling keeps working.
- Routed inline replies to their anchored thread via a new `sentMessageIndex`
  of bridge-sent message GUIDs; unanchored prompts open new slug-named
  threads, and pending batches are keyed per destination thread.
- Tagged outbound replies with 【thread】 names while more than one thread is
  live; single-thread replies stay unchanged.
- Made `/cancel` and `/reset` thread-aware (anchored or sole-thread targeting
  with an ambiguity listing), keyed recoverable batches by destination, and
  added idle-thread expiry plus multi-job crash recovery.
- Added the `/threads` command, multi-thread `/status` output, and thread
  policy config knobs (`maxConcurrentThreads`, `maxThreads`, `threadTtlMs`).
- Added `/codex smoke multithread` (two synthetic batches through the real
  registry/job pipeline with tagged replies) and `/codex smoke reply-anchor`
  (self-verifying inline-reply anchor resolution) with deterministic
  coverage.
- Hardened the Codex app-server transport with a SIGKILL fallback after the
  termination grace window, buffered stdout line reads, and a fixed RPC
  timeout race with idempotent connection close.
- Added configurable Codex sandbox, approval, and RPC timeout policies with
  behavior-preserving defaults.
- Made automation completion delivery crash-safe by persisting delivery state
  before sending and rolling it back on send failure.
- Decomposed `BridgeService` into focused helpers and added idle poll backoff,
  an empty-trusted-senders startup warning, and stream-publish ledger pruning
  that also holds across concurrent state saves.
- Typed active job statuses and app-server method names with new
  `ActiveJobStatus` and `AppServerMethod` enums while keeping the serialized
  state format unchanged.
- Centralized SQL literal escaping and extracted the trusted-gate query
  builders.
- Filtered permission broker scans down to trusted apps and skipped scan
  cycles without Accessibility trust.
- Added an internal CLI argument parser and migrated `mossctl` dispatch to it.
- Single-sourced the app version from the top-level `VERSION` file across the
  build script, runtime, and changelog, with a new
  `BuildSupport/check-version-consistency.zsh` guard.
- Strengthened CI with a version-consistency step, uploaded test-log and app
  bundle artifacts, a job timeout, and added `BuildSupport/release-checks.zsh`
  for automated release validation.
- Surfaced the gate methodology docs from `README.md` and `CONTRIBUTING.md`.

## v0.3.2

- Replaced the menu bar text title with the `camera.macro` SF Symbol and a
  `Moss` fallback label.

## v0.3.1

- Added and documented the public Homebrew tap for source-building installs.
- Clarified the public security/trust model for trusted senders, Codex
  approval behavior, attachment handling, runtime paths, and Homebrew uninstall.
- Changed outgoing attachment behavior so replies attach files only when the
  bridge output explicitly requests an attachment.
- Fixed local signing identity detection for source-build signing.

## v0.3.0

- Source-build public release.
- Added a generated moss app icon and bundle icon metadata.
- Added Developer ID signing and notarized zip packaging script.
- Added signing/notarization, troubleshooting, privacy, and contributing docs.
- Added uninstall script, issue templates, and GitHub Actions CI.
- Added Doctor/status diagnostics for install paths, versions, and signing.
- Added grouped menubar submenus and Copy Doctor Report.

## v0.2.0

- Flattened the Swift package to the repository root.
- Added the interactive source-build installer.
- Added standard and permissive safety profiles.
- Added the Trusted Senders menu window.
- Added app-server thread naming from Messages prompt text.
- Made the bridge app-server-only by removing the legacy `codex exec` backend.
- Added public install, security, uninstall, and limitations documentation.

## v0.1.0

- Initial Swift menu-bar bridge baseline.
