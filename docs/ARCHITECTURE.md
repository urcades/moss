# Architecture

Messages Codex Bridge is a small native macOS app plus background helpers.

## Menu-Bar App

`MessagesCodexBridge.app` owns the visible menu-bar UI. It lets users run
Doctor, manage trusted senders, open permission settings, inspect logs, and
start helper services from the currently running app bundle.

## Helper

`MessagesCodexBridgeHelper.app` runs as a user LaunchAgent. It polls the local
Messages database, filters inbound messages by trusted sender, batches nearby
messages, sends prompts to Codex, and replies through Messages.

## Permission Broker

`MessagesCodexPermissionBroker.app` is a separate user LaunchAgent. In the
standard safety profile it is disabled for auto-clicking. In permissive mode it
can handle trusted macOS permission prompts for bridge-triggered automation.

## Codex Backend

The bridge uses the Codex app-server protocol through:

```sh
/Applications/ChatGPT.app/Contents/Resources/codex app-server --listen stdio://
```

It starts or resumes Codex threads, sends turns, gives new conversation tasks
their fixed slice title, reads thread history for `/codex history`, and reports
app-server capabilities through Doctor and `/status`.

Bridge-started Codex turns use approval prompts disabled and broad local sandbox
access. The trusted sender allowlist is therefore the main remote-trigger trust
boundary.

## Moss Conversation Tasks

Before ordinary slice selection, the bridge checks the first non-empty textual
message in a batch for an anchored, case-insensitive `Note to self:` or
`Notes to self:` prefix. A match routes the complete batch to the reserved
pinned registry key `notes-to-self`, displayed as `Notes to Self`, with the
configured Codex working directory and no expiry. Creation is lazy and queue
canonicalization serializes concurrent first notes onto that one destination.
The Codex turn records the original message and attachments; after a successful
turn the bridge sends exactly `Noted.` without a thread tag. Failures use normal
error reporting and never acknowledge successful capture.

Ordinary trusted Apple Messages are routed into fixed receipt-time slices in
`America/New_York`:

- Day: 6:00 AM (inclusive) through 6:00 PM (exclusive), titled exactly
  `MMMM d (Day)`, for example `July 12 (Day)`.
- Night: 6:00 PM (inclusive) through 6:00 AM (exclusive), titled for the date
  on which the evening boundary begins, for example `July 12 (Night)` covers
  July 12 at 6:00 PM through July 13 just before 6:00 AM.

A Codex task is created lazily when the first ordinary message arrives for a
slice; empty slices create nothing. The message's persisted `receivedAt`, not
the helper's processing time, selects the slice. A delayed historical message
therefore returns to its historical slice and may lazily create that older task.
If the receipt timestamp is missing or invalid, the bridge falls back to
processing time and writes a helper-log warning rather than dropping the prompt.
Slice resolution occurs before batching, so messages received on opposite sides
of a 6:00 boundary cannot be combined into one prompt.

The Codex working directory is portable runtime configuration, set explicitly
with an absolute path to an existing directory:

```sh
mossctl configure --preserve-safety --codex-cwd /Users/moss/Developer/Moss
```

This deployment uses `/Users/moss/Developer/Moss`, so Codex groups its slice
tasks under the Moss project while the bridge source remains in its own
checkout; the path is not a hardcoded application default.
The bridge persists the exact Codex thread id returned by `thread/start` against
the deterministic local slice identity, such as `slice-2026-07-12-night`. The
slice's civil end is persisted as its fixed expiry and is never extended by a
successful turn. The bridge never discovers task identity with `thread/list`,
and the stable-English human-readable title is display metadata rather than a
routing key. The title is enforced on create and resume and retried after the
first completed turn. Naming failure is non-fatal and is retried on the next
invocation.

Boundary overlap is intentional. Work already running in the previous slice may
finish there while the first post-boundary message starts the new slice task.
`/new` and `/reset` do not create Codex tasks or override the receipt-time
destination. They return guidance to request separate work naturally; fixed
slice routing remains authoritative.

Automation execution sessions keep their own lifecycle and target thread ids.
Automation deliveries still appear in Messages, but a human reply to one is
routed into the appropriate Day/Night conversation slice, with the replied-to
content carried as prompt context rather than resuming the automation execution
session.

Tapbacks, interactive callbacks, cancellation, and inspection commands retain
their anchor-aware routing. Ordinary built-in/custom tapback additions and
removals are represented as conversational input in the exact indexed task;
the specialized 👍/👎 question, 👎 cancel/rethink, and ❓ status gestures keep
their existing bridge-side behavior. On upgraded startup, cutover closes only open,
non-pinned conversation records whose saved cwd differs from the configured cwd.
Existing Codex tasks, pinned automations, automation execution sessions, and
Codex-owned databases and indexes remain untouched.

## Runtime State

Runtime config and state live outside the repository:

```text
~/Library/Application Support/MessagesLLMBridge/
~/Library/Logs/MessagesLLMBridge/
```

Important files:

- `config.json`: trusted senders, Codex command/cwd, safety profile, broker config.
- `state/state.json`: processed Messages cursor, slice registry, pending batches,
  active Codex jobs, automation routes, and persisted Codex thread ids.
- `swift-helper.log`: bounded helper log.
- `permission-broker.log`: bounded broker log.
- `state/permission-broker/`: permission broker status and event log.

## Install Shape

The source-build installer copies the app to:

```text
~/Applications/MessagesCodexBridge.app
```

On launch, the app copies the running bundle into the runtime app-support
directory and registers LaunchAgents that point at that stable runtime copy.
The source checkout and `.build/app` bundle are not runtime authority. Doctor
compares built, user-installed, runtime-managed, launchd-configured, and
running identities before a release is considered deployed.
