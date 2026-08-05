# Known Limitations

- Ordinary conversation tasks all use the configured global `codex.cwd`; there
  is no per-task cwd override. The deployed Moss bridge uses
  `/Users/moss/Developer/Moss`, configured with `mossctl configure --codex-cwd`.
- Ordinary text is routed strictly by receipt time into fixed New York Day
  (6:00 AM–6:00 PM) or Night (6:00 PM–6:00 AM) tasks. `/new` and `/reset` only
  explain this model; they cannot create an extra task inside a slice. Swipe
  replies retain quoted context but do not override the receipt-time task.
  Tapbacks, callbacks, cancellation, retries, and inspection commands remain
  anchor-aware.
- Prose orchestration is the intended multitasking path (Phase 5, see
  `docs/ARCHITECTURE_DURABILITY.md`): the session itself runs separate work
  via `codex exec` and schedules future/recurring work by writing
  `~/.codex/automations` files, which the bridge adopts into routes within
  minutes and relays back to this chat. Each prompt carries a bounded
  bridge-context digest (primary thread, other live threads, automation
  routes with health) so requests like "update my TODO thread" resolve in
  prose, without commands.
- The `codex_app.*` agent tools (create_thread, automation_update,
  read_thread, send_message_to_thread) are desktop-app-only and never
  available in bridge turns; the bridge and its instructions deliberately
  never depend on them.
- Removed in 0.9.0 (Phase 6 subtraction): the model-based dispatcher
  (`codex.dispatchModel`), the `/new <text>` forking escape hatch, the
  `/threads` command, the `codex.maxThreads` thread cap, and the
  `codex.maxConcurrentThreads` knob (concurrency is a fixed internal bound
  of 3). Old `config.json` files carrying the retired keys still load; the
  keys are ignored. v0.10.0 replaced sticky continuity and the bare reset
  correction path with deterministic Day/Night routing.
- Thread summaries feeding the bridge-context digest are maintained
  bridge-side without extra model calls: seeded from the creating batch's
  preview and refreshed with the latest completed batch's preview, so they
  describe the thread's last request rather than Codex's actual output.
- Automations are a proactive channel with at-most-once delivery: the
  watermark persists before the send, so a crash or send failure in that
  window loses that one automation message rather than ever double-texting.
  Lost runs stay readable in the Codex app.
- Automation forwarding delivers the newest completed run per automation
  per poll — there is no backfill of older missed runs. After bridge
  downtime you get the latest digest, not one message per missed day.
- Each automation route pins one registry thread (it never expires). Human
  replies to deliveries route to the receipt-time conversation task with the
  delivered text as quoted context; they never resume or rename the heartbeat
  task declared by `target_thread_id`.
- The staleness alarm warns once per episode (re-armed by the next
  successful delivery). If the warning text itself fails to send, that
  episode's warning is lost — the stale state stays visible in `/status`
  and `/codex automations` either way. The threshold is
  `automationStaleAfterMs` (36h default) in the bridge `config.json`.
- Tapbacks work only on bridge-sent messages still in the sent-message index.
  Ordinary built-in/custom reaction additions and removals become first-class
  input for the exact indexed Codex task; Codex is told to respond only when a
  reply is useful. Control gestures remain specialized: 👍/👎 on a pending
  Codex question answers yes/no, 👎 on a reply/progress message cancels that
  thread's running job (or queues a rethink when idle), and ❓ returns plain
  status. Tapbacks on closed, non-bridge, or aged-out messages are info-logged
  no-ops because their task target cannot be safely resolved.
- Steering a running thread never injects into the live Codex turn
  (Phase 2 descope: the bridge has no mid-turn steering RPC). An anchored
  text at a running thread queues as that thread's next turn and is
  acknowledged once per batch with
  `(queued — applies when the current step finishes)`.
- Replies carry a 【thread】 name tag only while more than one thread is
  live; with a single thread, replies look exactly like the pre-thread
  bridge.
- Source build is the supported public install path.
- Notarized zip packaging exists for maintainers, but binary releases are not
  the default public artifact yet.
- Setup still requires macOS privacy permissions through System Settings.
- Apple Messages must already be signed in and healthy on the Mac.
- Codex.app and its bundled CLI are required.
- Trusted senders are allowlisted locally; there is no remote pairing flow.
- Trusted senders can trigger broad local Codex automation; use the allowlist
  only for people you trust with that access.
- The standard safety profile disables permission broker auto-clicking.
- The permissive safety profile is intended for personal dogfooding on a trusted Mac.
