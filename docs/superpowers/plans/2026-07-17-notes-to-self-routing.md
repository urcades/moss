# Notes to Self Routing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Route explicitly prefixed Apple Messages into one durable pinned `Notes to Self` Codex thread and acknowledge successful capture with exactly `Noted.`

**Architecture:** Add a small pure prefix classifier beside the existing prompt-batch helpers, then make the bridge's destination resolver ensure a stable pinned registry record before Day/Night slice selection. Notes still run through the normal Codex backend so their full text and attachments are durable in the thread transcript, while the request constrains the model response and the outbound bridge path enforces the exact acknowledgment after a successful turn.

**Tech Stack:** Swift Package Manager, Foundation, BridgeCore state registry, existing focused async test harness.

## Global Constraints

- Match `Note to self:` and `Notes to self:` case-insensitively only at the beginning of the first textual message body.
- Preserve the complete original prompt and attachments.
- Use stable key `notes-to-self`, display name `Notes to Self`, configured Moss working directory, `pinned = true`, and no Day/Night expiry.
- Reply exactly `Noted.` only after successful backend capture; use normal failure reporting on failure.
- Do not add tags, indexing, scheduled synthesis, project creation, editing, deletion, or a Markdown mirror.
- Do not restart or replace the running Messages helper from a Messages-triggered turn.

---

### Task 1: Prefix Classification

**Files:**
- Modify: `Sources/BridgeCore/PromptBatch.swift`
- Modify: `Sources/BridgeCoreTests/TestsSharedFoundations.swift`

**Interfaces:**
- Produces: `public func isNotesToSelfBatch(_ batch: PendingBatch) -> Bool`
- Consumes: `PendingBatch.items` and `MessageItem.text`

- [ ] **Step 1: Add the failing classifier tests**

Add `testNotesToSelfPrefixClassification()` to `TestsSharedFoundations.swift` and call it from `runSharedFoundationsTests()`. Construct batches containing singular, plural, mixed-case, leading-whitespace, mid-message, near-match, and empty first items. Assert that only text whose trimmed beginning is `Note to self:` or `Notes to self:` matches; retain the complete original text unchanged in the fixture.

- [ ] **Step 2: Run the focused tests and verify RED**

Run: `swift test --filter BridgeCoreFocusedTests`

Expected: compilation fails because `isNotesToSelfBatch` does not exist.

- [ ] **Step 3: Implement the minimal pure classifier**

In `PromptBatch.swift`, inspect the first batch item whose trimmed text is non-empty and match this anchored regular expression:

```swift
public func isNotesToSelfBatch(_ batch: PendingBatch) -> Bool {
    guard let text = batch.items.lazy.map(\.text).first(where: {
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }) else { return false }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    let pattern = #"(?i)^\s*notes?\s+to\s+self\s*:"#
    return (try? NSRegularExpression(pattern: pattern).firstMatch(in: text, range: range)) != nil
}
```

- [ ] **Step 4: Run the focused tests and verify GREEN**

Run: `swift test --filter BridgeCoreFocusedTests`

Expected: all focused tests pass.

- [ ] **Step 5: Commit the classifier**

Run:

```text
git add Sources/BridgeCore/PromptBatch.swift Sources/BridgeCoreTests/TestsSharedFoundations.swift
git commit -m "feat: classify notes-to-self messages"
```

### Task 2: Stable Pinned-Thread Routing

**Files:**
- Modify: `Sources/BridgeCore/BridgeService.swift`
- Modify: `Sources/BridgeCoreTests/TestsAggregatorService.swift`

**Interfaces:**
- Consumes: `isNotesToSelfBatch(_:)`
- Produces: `notesToSelfThreadKey`, `notesToSelfDisplayName`, and routing through `resolveOrCreateThread(for:state:config:now:)`

- [ ] **Step 1: Add failing end-to-end routing tests**

Add `testNotesToSelfRoutesToStablePinnedThread()` and call it from `runAggregatorServiceTests()`. Use two staged matching messages and an `AggregatorRecordingCodexBackend`. Assert after completion that:

```swift
let notes = final.thread(forKey: "notes-to-self")
try expect(notes?.displayName == "Notes to Self", "notes use the durable display name")
try expect(notes?.pinned == true, "notes thread is pinned")
try expect(notes?.timeSliceId == nil, "notes never become a Day/Night slice")
try expect(notes?.expiresAt == nil, "notes thread has no expiry")
try expect(notes?.cwd == config.codex.cwd, "notes use the configured Moss cwd")
try expect(final.threads?.filter { $0.key == "notes-to-self" }.count == 1, "repeated notes converge on one registry record")
try expect(backend.invocationsSnapshot().last?.sessionId == "sess-notes", "later notes resume the exact notes UUID")
```

Also assert that a normal message in the same test creates the expected deterministic Day/Night slice instead of entering the notes thread, and that the backend request still contains the exact prefixed text and attachment path.

- [ ] **Step 2: Run the focused tests and verify RED**

Run: `swift test --filter BridgeCoreFocusedTests`

Expected: the matching message creates a Day/Night slice and no `notes-to-self` record exists.

- [ ] **Step 3: Implement minimal routing and creation**

In `BridgeService.swift`, define:

```swift
private let notesToSelfThreadKey = "notes-to-self"
private let notesToSelfDisplayName = "Notes to Self"
```

At the beginning of `resolveOrCreateThread(for:state:config:now:)`, before receipt-time slice resolution, branch on `isNotesToSelfBatch(batch)`. Reuse the existing `notes-to-self` record when present, reopening it and restoring its stable metadata. Otherwise create exactly one `BridgeThread` with the required key, display name, recipient, service, cwd, `pinned: true`, no `timeSliceId`, and no `expiresAt`, then upsert it. Do not call `threadKeySlug` for this reserved destination.

Update `canonicalDestinationThreadKey(for:state:config:)` to return `notes-to-self` for matching batches so concurrent queue gating serializes first-note jobs before state creation. This prevents two initial notes from running concurrently against the same reserved destination.

- [ ] **Step 4: Run the focused tests and verify GREEN**

Run: `swift test --filter BridgeCoreFocusedTests`

Expected: all routing assertions pass and existing slice-routing tests remain green.

- [ ] **Step 5: Commit the routing behavior**

Run:

```text
git add Sources/BridgeCore/BridgeService.swift Sources/BridgeCoreTests/TestsAggregatorService.swift
git commit -m "feat: route notes to a pinned thread"
```

### Task 3: Exact Successful Acknowledgment and Failure Safety

**Files:**
- Modify: `Sources/BridgeCore/BridgeService.swift`
- Modify: `Sources/BridgeCoreTests/TestsAggregatorService.swift`

**Interfaces:**
- Consumes: resolved thread key `notes-to-self`
- Produces: successful outbound body exactly `Noted.` while retaining normal failure text

- [ ] **Step 1: Add failing acknowledgment tests**

Extend the notes routing test so the recording backend returns verbose text, then assert the reply sink captured exactly `Noted.` and no `【Notes to Self】` prefix. Add a failing-backend test asserting the sink receives existing failure reporting and never receives `Noted.`.

- [ ] **Step 2: Run the focused tests and verify RED**

Run: `swift test --filter BridgeCoreFocusedTests`

Expected: the success case exposes the backend's verbose response or a pinned-thread tag instead of exact `Noted.`.

- [ ] **Step 3: Constrain the transcript response and enforce the outbound body**

When the resolved key is `notes-to-self`, prepend a bounded bridge instruction to `request.promptText` directing the Codex turn to preserve the note and answer only `Noted.`. In `runActiveCodexJob`, only after `invokeCodexWithRecovery` returns successfully, pass `Noted.` to `sendOutgoingReply` for the notes thread instead of the backend response. Bypass `taggedText` for this one acknowledgment so the Apple Messages body is exact. Keep both catch blocks unchanged so unsuccessful capture uses normal error reporting and can never acknowledge success.

- [ ] **Step 4: Run focused and full tests**

Run:

```text
swift test --filter BridgeCoreFocusedTests
swift test
git diff --check
```

Expected: both test commands pass and `git diff --check` prints nothing.

- [ ] **Step 5: Commit acknowledgment behavior**

Run:

```text
git add Sources/BridgeCore/BridgeService.swift Sources/BridgeCoreTests/TestsAggregatorService.swift
git commit -m "feat: acknowledge durable note capture"
```

### Task 4: Documentation, Source Verification, and Activation Handoff

**Files:**
- Modify: `README.md`
- Modify: `docs/ARCHITECTURE.md`
- Modify: `CHANGELOG.md`

**Interfaces:**
- Produces: documented prefix behavior, durability boundary, and activation instructions

- [ ] **Step 1: Document the user-facing behavior**

Add concise documentation covering accepted prefixes, exact `Noted.` reply, pinned transcript storage, intentional later synthesis, and the fact that phrases mid-message do not trigger capture. Add the reserved pinned-thread route to the architecture's routing order before Day/Night selection.

- [ ] **Step 2: Verify the source tree**

Run:

```text
swift test --filter BridgeCoreFocusedTests
swift test
git diff --check
git status --short
```

Expected: tests pass, diff check is silent, and status shows only intended feature/docs changes plus the user's pre-existing unrelated changes.

- [ ] **Step 3: Commit documentation**

Run:

```text
git add README.md docs/ARCHITECTURE.md CHANGELOG.md
git commit -m "docs: explain the notes-to-self inbox"
```

- [ ] **Step 4: Report the activation boundary**

Do not restart the helper inside the Messages-triggered session. Report that source verification is complete and an out-of-band rebuild/restart is required before live testing.

- [ ] **Step 5: Perform live proof after out-of-band activation**

After the user activates the helper manually, send one new accepted-prefix note through Apple Messages and verify in live state: one pinned `notes-to-self` record, display name `Notes to Self`, configured Moss cwd, stable `codexThreadId`, no expiry, completed idle job, and outbound body exactly `Noted.`

- [ ] **Step 6: Backfill the approved earlier note once**

After live proof, submit `Note to self: bog pattern library, bog building blocks, bogkits, bog box` once through the same route with explicit user authorization already recorded in the approved design. Confirm that it resumes the live notes UUID and receives exactly `Noted.`. Do not replay any other historical message.
