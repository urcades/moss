# Known Limitations

- A chat can now run several named Codex threads concurrently, but every
  thread's working directory defaults to the global `codex.cwd` config value;
  there is no user-facing per-thread cwd override yet.
- Sticky continuity is the default routing: an unanchored text continues the
  sender's most-recently-active live thread — one line of conversation, the
  pre-aggregator feel — and only opens a new thread when nothing is live.
  The primary thread's idle lifetime is 12 hours (`codex.threadTtlMs`); after
  that long a quiet gap, or after `/reset`, the next message starts fresh.
  Forking is always explicit via `/new <text>` (or an inline reply to an
  older thread's message). Pinned automation threads are never sticky
  targets — replying to a digest is the only way ordinary chat reaches an
  automation's own session.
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
- `/new <text>` and the model-based dispatcher are escape hatches, not the
  primary multitasking path — explicit forking kept for when prose
  orchestration or sticky continuity picks wrong.
- The Phase 3 model-based dispatcher is OFF by default: it runs only when
  `codex.dispatchModel` is set (nil default). `mossctl configure` has no
  per-key setter for it yet, so enable it by editing the `codex.dispatchModel`
  key in the bridge `config.json` directly.
- With the dispatcher enabled, an unanchored text takes one short model call
  (dispatch model, 30s-capped timeout) that either continues an existing live
  thread or opens a new one. Any dispatcher failure — timeout, malformed
  JSON, an unknown thread key — falls back to sticky continuity and can never
  block the pipeline. Anchors, pending-question routing, and local commands
  still win before the dispatcher is consulted.
- There is no 👎-reroute for dispatcher misroutes (Phase 2 already assigned
  👎-on-reply to rethink/cancel). The correction path is the explicit
  `/new <text>` escape hatch, which skips the dispatcher and forces a fresh
  thread named from the text; bare `/new` keeps its legacy reset behavior.
- Thread summaries feeding the dispatcher digest are maintained bridge-side
  without extra model calls: seeded from the creating batch's preview and
  refreshed with the latest completed batch's preview, so they describe the
  thread's last request rather than Codex's actual output.
- Automations are a proactive channel with at-most-once delivery: the
  watermark persists before the send, so a crash or send failure in that
  window loses that one automation message rather than ever double-texting.
  Lost runs stay readable in the Codex app.
- Automation forwarding delivers the newest completed run per automation
  per poll — there is no backfill of older missed runs. After bridge
  downtime you get the latest digest, not one message per missed day.
- Each automation route pins one registry thread (it never expires and is
  never evicted by the thread cap). Replying to a digest continues the
  automation's own heartbeat Codex session when the automation declares a
  `target_thread_id`; legacy cron automations get a thread with no bound
  session until a reply creates one.
- The staleness alarm warns once per episode (re-armed by the next
  successful delivery). If the warning text itself fails to send, that
  episode's warning is lost — the stale state stays visible in `/status`
  and `/codex automations` either way. The threshold is
  `automationStaleAfterMs` (36h default) in the bridge `config.json`.
- Tapbacks act with a v1 vocabulary, and only on bridge-sent messages still
  in the sent-message index: 👍/👎 on a pending Codex question answers it
  yes/no, 👎 on a reply/progress message cancels that thread's running job
  (or queues a rethink follow-up when the thread is idle and live), and ❓ on
  any bridge message returns that thread's plain-words status. Everything
  else — ❤️/😂/‼️, tapback removals (3000-band), tapbacks on messages of
  closed threads, and tapbacks on non-bridge or aged-out messages — is an
  info-logged no-op.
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
