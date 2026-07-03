# Known Limitations

- A chat can now run several named Codex threads concurrently, but every
  thread's working directory defaults to the global `codex.cwd` config value;
  there is no user-facing per-thread cwd override yet.
- Inbound routing is inline-reply anchoring only: replying inline to a
  bridge-sent message continues that thread, and anything else starts a new
  thread. The natural-language dispatcher that routes plain prompts to
  existing threads by content arrives in Phase 3.
- Tapbacks (❤️/👍 and friends) are read from Messages but ignored;
  tapback-driven approvals and steering arrive in Phase 2.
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
