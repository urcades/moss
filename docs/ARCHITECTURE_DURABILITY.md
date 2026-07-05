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
which must track `Sources/BridgeCore/CodexAppServerSupport.swift`. The
drift alarm diffs exactly this list — 28 methods — against the generated
schema.

Client requests the bridge sends (checked against `ClientRequest.json`):

- `initialize`
- `thread/start`
- `thread/resume`
- `thread/name/set`
- `thread/read`
- `turn/start`
- `mcpServer/tool/call`
- `skills/list`
- `plugin/list`
- `app/list`
- `mcpServerStatus/list`

Server requests the bridge answers mid-turn (`ServerRequest.json`):

- `item/commandExecution/requestApproval`
- `item/fileChange/requestApproval`
- `execCommandApproval`
- `applyPatchApproval`
- `item/tool/call`
- `item/tool/requestUserInput`
- `mcpServer/elicitation/request`
- `item/permissions/requestApproval`
- `account/chatgptAuthTokens/refresh`
- `attestation/generate`

Server notifications the turn collector interprets (`ServerNotification.json`):

- `thread/started`
- `turn/started`
- `item/agentMessage/delta`
- `item/completed`
- `error`
- `turn/completed`
- `thread/status/changed`

The bridge-synthesized `bridge/serverRequest/resolved` /
`bridge/serverRequest/unsupported` names are internal diagnostics, not
protocol methods, and are excluded from the check.

## How drift is detected and reported

- **Startup + daily:** `codex app-server generate-json-schema --out <tmp>`
  runs detached from message flow with a bounded timeout; `codex --version`
  is recorded alongside.
- **All methods present:** info log; `state.codexSurfaceCheck.lastVerifiedAt`
  advances (forward-biased merge — verification never regresses).
- **Missing methods, or generation failing in a new way:** ONE warning text
  to the primary recipient per (missing set, codex version) episode, plus a
  Doctor FAIL row; a version change or a changed missing set re-arms the
  warning.
- **Schema generation unavailable (older codex):** silent Doctor note, never
  a text.
- **Transient failure (spawn/timeout):** log-only; the last verification
  stands.
- **Doctor:** the "Codex surface" section shows codex version,
  lastVerifiedAt, the required-method count, and any missing list — from
  persisted state, with no subprocess work at doctor time.

## Explicitly NOT built (durability decisions, recorded)

- No bridge-side adoption of `turn/steer`, `thread/fork`,
  `thread/name/set`-beyond-current-use, `thread/goal/*`, etc. — they exist
  in the protocol, but every consumed method is drift surface; adopt only
  when a concrete UX need arrives, gated by the surface check.
- No dependence on `codex_app.*` agent tools, ever.
- No persistent app-server event subscription for automation results — the
  file scan is the more durable seam and already hardened.
- No new routing machinery — sticky continuity + anchors + prose
  orchestration is the model; `/new <text>` and the opt-in dispatcher are
  escape hatches, not the primary path.
