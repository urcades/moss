# Known Limitations

- A chat can now run several named Codex threads concurrently, but every
  thread's working directory defaults to the global `codex.cwd` config value;
  there is no user-facing per-thread cwd override yet.
- Inbound routing is inline-reply anchoring only: replying inline to a
  bridge-sent message continues that thread, and anything else starts a new
  thread. The natural-language dispatcher that routes plain prompts to
  existing threads by content arrives in Phase 3.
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
