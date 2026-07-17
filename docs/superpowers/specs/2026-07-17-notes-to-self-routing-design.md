# Notes to Self Routing Design

## Purpose

Provide a durable idea inbox in the Apple Messages bridge. Messages explicitly prefixed as notes should stay separate from the fixed Day/Night conversation slices and remain available for intentional review, clustering, and synthesis into later projects or lines of work.

## User Experience

- A message routes to the inbox only when its text begins with `Note to self:` or `Notes to self:`, matched case-insensitively.
- The bridge replies only `Noted.` after accepting the note.
- The complete original message is preserved in the destination transcript, including its prefix.
- Attachments arriving with a matching message remain attached to that note and route with it.
- A note is captured without analysis, expansion, categorization, or automatic conversion into a project.
- Review and synthesis happen only when the user later asks for them.

## Thread Model

The destination is one pinned bridge registry thread:

- Stable key: `notes-to-self`
- Display name: `Notes to Self`
- Working directory: the configured Moss bridge working directory
- Lifetime: pinned, with no Day/Night expiry
- Creation: lazy, on the first matching inbound note

The thread reuses its persisted Codex thread identifier after the first successful backend turn. It is excluded from normal receipt-time Day/Night routing and from expiry cleanup in the same way as other pinned threads.

## Routing Flow

1. The bridge receives and batches an inbound Apple Messages prompt normally.
2. Before selecting the current Day/Night slice, it examines the first textual message body in the batch.
3. If the body begins with either accepted prefix, the bridge atomically ensures the pinned `notes-to-self` registry record.
4. The complete prompt batch, including attachment metadata, is submitted against that pinned thread.
5. The backend is instructed to acknowledge successful capture with exactly `Noted.`
6. The resulting Codex session identifier and normal job evidence are persisted on the pinned thread.

Messages without an accepted beginning prefix continue through existing routing unchanged. A phrase appearing later in a message does not trigger note routing.

## Durability and Concurrency

Thread creation uses the bridge's serialized state mutation path. Concurrent first notes must converge on one `notes-to-self` registry record rather than creating suffixed duplicates. Existing state-store merge behavior must preserve the pin, stable key, Codex session identifier, and active-job evidence.

The Codex transcript is the sole storage system for the first version. No Markdown mirror, index, tagging scheme, or automatic summarizer is added.

## Earlier Note

After the feature is active, the earlier message `Note to self: bog pattern library, bog building blocks, bogkits, bog box` should be captured once as the initial note. This is a one-time backfill, not general historical replay.

## Failure Behavior

- If the backend turn fails, normal bridge failure reporting applies; the bridge must not reply `Noted.` as if storage succeeded.
- If state persistence fails, the existing state-store error path applies and the note must not silently fall back into the Day/Night thread.
- Duplicate inbound delivery continues to rely on the bridge's existing message deduplication behavior.

## Verification

Focused automated tests must prove:

- Both singular and plural prefixes match case-insensitively at the beginning.
- Mid-message occurrences and near-matches do not route.
- Matching batches target one pinned `notes-to-self` thread and preserve the original prompt and attachments.
- Repeated notes reuse the same persisted Codex session.
- Concurrent first notes do not create duplicate registry records.
- Successful capture returns only `Noted.` and failures do not.
- Ordinary messages still target the current deterministic Day/Night slice.

Source verification requires the focused tests, full Swift test suite, and `git diff --check`. Runtime activation requires an out-of-band helper rebuild/restart because a Messages-triggered turn must not restart its own bridge. After activation, live proof requires one new prefixed note, a pinned `Notes to Self` state record, a stable Codex thread identifier, an idle completed job, and the exact acknowledgment.

## Scope Boundaries

This feature does not add browsing UI, note editing, deletion, tags, search commands, scheduled synthesis, automatic project creation, or a second persistence format.
