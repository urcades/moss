> Status: Superseded by the completed durability implementation.

# Phase 5: Durable, Codex-Led Architecture

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development or superpowers:executing-plans.

**Goal:** Make the bridge simple, durable infrastructure whose shape is dictated by Codex's own capabilities: the agent orchestrates (threads, automations, multitasking) with tools it durably has; the bridge is the trustworthy pipe between chat.db and Codex that notices — loudly — when Codex drifts underneath it.

**Governing principle (user-stated, binding for all future phases):** Codex is the deciding factor in bridge architecture. Never rebuild what Codex provides; never depend on what Codex doesn't guarantee. The bridge must not break silently when Codex updates.

**Capability audit (2026-07-05, codex-cli 0.142.5 — the evidence for this plan):**
- The app-server protocol is self-describing: `codex app-server generate-json-schema --out <dir>` emits versioned schemas (87 client methods incl. thread/start|resume|list|read|fork|name/set|goal/*, turn/start|steer|interrupt, 68 server notifications). The bridge already speaks a small subset.
- `codex_app.*` agent tools (create_thread, automation_update, read_thread, send_message_to_thread) exist ONLY inside Codex desktop app sessions — a tool_search probe from exec context returns "No tools matched". They are explicitly non-public app-internal tools. The bridge and its turns can never rely on them.
- Agents in bridge turns DO durably have: shell (`functions.exec_command`) with the `codex` CLI on disk, goals tools, request_user_input, tool_search. Shell-driven CLI + `~/.codex/automations` files are how bridge-turn agents already create automations (the morning digest was born this way).
- No automation events exist in the protocol notification surface — the bridge's hardened rollout/automation file scan remains the correct relay seam.

**Baseline:** main @ 50f756c (v0.7.1, sticky continuity). Version target: 0.8.0.
**Conventions:** as prior phase plans (custom runner; new tests per task in the named files; explicit git adds; mutateStateAndSave; injected now()).

---

### Task 1: Protocol drift alarm

The durability centerpiece: the bridge continuously verifies that the exact protocol surface it consumes still exists, and warns BEFORE something breaks silently.

**Files:** new Sources/BridgeCore/CodexSurfaceCheck.swift; BridgeService.swift (startup + tick piggyback); Doctor.swift (one section); Models.swift/Stores.swift if a state field is needed; tests in new Sources/BridgeCoreTests/TestsCodexSurface.swift (aggregator `runCodexSurfaceTests()` registered once in BridgeCoreFocusedTests.main()).

- `CodexSurfaceCheck` knows the bridge's REQUIRED method set (extract the literal method strings the bridge sends from CodexAppServerSupport.swift — grep `rpc.request(method:` and notification/callback method names — and freeze them as a constant list with a doc comment saying it must track that file).
- On helper startup (and at most once per 24h thereafter): run `codex app-server generate-json-schema --out <tmpdir>` (the same configured `codex.command`), parse ClientRequest.json's method consts + ServerRequest/ServerNotification methods, and diff against the required set. Also record `codex --version` output.
- Outcomes: all present → info log + store lastVerifiedAt/version in state (new small struct, forward-biased merge: newest lastVerifiedAt wins). Missing methods or schema generation fails in a NEW way (distinguish "subcommand absent" from transient failure) → ONE warning text to the primary recipient (`⚠️ Codex <version> no longer exposes: <methods>. The bridge may misbehave — check for a bridge update.`) + Doctor FAIL row; re-warn only when the missing set or version changes. Schema generation unavailable (older codex) → silent Doctor note, never a text.
- The check must be fully non-blocking for message flow: run detached like automation forwarding, bounded timeout on the subprocess, all failures degrade to logging.
- Doctor gains a "Codex surface" section: codex version, lastVerifiedAt, required-method count, missing list.
- Tests: fixture schema dirs (present/missing/malformed) through the parser + diff; warn-once semantics; version-change re-arms; state merge round-trip.

### Task 2: Agent orchestration instructions + bridge-context digest

Teach the session what it can durably do, instead of building bridge machinery.

**Files:** Models.swift (baseBridgeInstructions), BridgeService.swift (prompt assembly seam — find where buildPromptRequest output is wrapped with bridge instructions), tests in TestsCodexSurface.swift or TestsAggregatorService.swift as fits.

- Extend `baseBridgeInstructions` with a terse orchestration section, referencing ONLY durable surfaces:
  - "You have shell access and the `codex` CLI. To run work in a separate Codex session, use `codex exec` (non-interactive) in an appropriate directory. To schedule future or recurring work for yourself or another session, create an automation under `~/.codex/automations/<id>/automation.toml` the way existing automations there are structured; the bridge relays completed automation runs back to this chat automatically."
  - "Never assume `codex_app.*` tools exist here; they are desktop-app-only."
  - "For long multitask work, prefer one scheduled automation over busy-waiting."
- Bridge-context digest: prepend to each prompt (inside the existing instruction block, NOT per-message noise) a compact, bounded block: `Bridge context: primary thread <displayName> (<summary>). Other live threads: <name — summary, …>. Automation routes: <name (healthy|stale), …>.` Cap at ~6 lines; omit sections that are empty; build purely from existing state (liveThreads + automationRoutes). This is what lets "update my TODO thread" resolve in prose — the agent sees the name and can act (reply-anchor advice or CLI) without commands.
- Tests: digest renders from seeded state (empty, single, many — capped), instructions contain the orchestration section, prompt assembly includes digest exactly once.

### Task 3: Out-of-band automation backfill (carry-over fix)

Agent-created automations must reach the chat without a helper restart — this is the loop-closer for prose-driven orchestration.

**Files:** CodexAutomationRouting.swift / BridgeService.swift automation-forwarding seam; TestsAutomationChannel.swift.

- Before each automation scan pass, reconcile: read `~/.codex/automations/*/automation.toml` for ACTIVE automations that have no route in state (match the existing backfill logic — reuse `backfillExistingAutomationRoutes` if still present, else its successor) and create routes for them (recipient = primary/trusted sender, same as bridge-created routes). Respect the in-memory-box carry-over: the reconcile must write through the box (mutateStateAndSave) so the same-pass scan sees the new route.
- Rate-bound it (once per few minutes, not per tick) and keep it silent except an info log + a one-line text when a NEW route is adopted: `Watching new automation 【<name>】 — results will arrive here.`
- Tests: TOML-on-disk-without-route gets adopted + forwarded on the same pass; adopted-route announcement once; inactive/paused automations ignored.

### Task 4: Docs, demotions, version 0.8.0

**Files:** docs/KNOWN_LIMITATIONS.md, docs/BRIDGE_GATE_GOALS.md (Goal 11), new docs/ARCHITECTURE_DURABILITY.md, CHANGELOG/VERSION/BridgeVersion/app fallback.

- `docs/ARCHITECTURE_DURABILITY.md`: codify the four-layer policy table (CLI = preferred agent surface; protocol = consume minimally + drift-verified; ~/.codex files = defensive scan + loud drift diagnostics, citing the June heartbeat outage; codex_app.* = never). State the governing principle verbatim. List the bridge's exact consumed protocol methods (generated from Task 1's constant).
- KNOWN_LIMITATIONS: demote `/new <text>` and the dispatcher to "escape hatches" framing; describe prose orchestration (agent-driven via CLI/automations) as the intended multitasking path; note codex_app.* unavailability.
- Goal 11 gate rows: deterministic suites; drift alarm fires against a doctored schema fixture (deterministic test); live: prose-request from Messages creates an automation that the bridge adopts and relays; Doctor shows the Codex surface section healthy.
- CHANGELOG 0.8.0; version files; consistency script.

---

## Explicitly NOT built (durability decisions, recorded)
- No bridge-side adoption of `turn/steer`/`thread/fork`/`thread/name/set` etc. — they exist in the protocol, but every consumed method is drift surface; adopt only when a concrete UX need arrives, gated by the Task 1 check.
- No dependence on `codex_app.*` agent tools, ever.
- No persistent app-server event subscription for automation results — the file scan is the more durable seam and already hardened.
- No new routing machinery; sticky continuity + anchors + prose orchestration is the model.

## Gate (before merge)
Deterministic suites + version script; live: drift-alarm Doctor section healthy; a prose request ("schedule a check on X in an hour, separate thread") from Messages results in an adopted automation and a relayed result, no commands used.
