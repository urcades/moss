# Comprehensive Bridge Cleanup and Optimization Program

## Global Constraints

- Preserve every user-facing bridge behavior: fixed Day/Night routing, Notes-to-Self capture and exact acknowledgment, tapbacks, callbacks, cancellation, automation delivery, attachments, recovery, and stream publishing.
- Treat this repository as the full supported consumer set and internalize BridgeCore only after a final consumer scan.
- Preserve existing CLI commands, configuration meanings, Codable keys, delivery watermarks, and legacy state migration carriers.
- Use test-driven development for behavior changes and keep tests serial until shared filesystem/global fixtures are isolated.
- Add optional compatibility modes and kill switches before changing any runtime authority.
- Activate only one runtime authority change per release window.
- Keep metrics aggregate-only: no paths, text, sender identifiers, prompt content, or attachment names.
- Do not stage, move, or edit the user-owned transcript archives in the primary checkout.
- External publishing probes remain separately approval-gated.

## Task 1: Establish Standard Tests and Deterministic Release Identity

- Convert the custom BridgeCoreTests runner and compile probe into discovered XCTest while preserving ordered serial execution.
- Keep BridgeCoreSelfTest as an executable integration smoke until its behavior has equivalent XCTest coverage.
- Remove duplicate focused-test registration and retire redundant test products only after parity.
- Add a toolchain preflight, top-level BUILD_NUMBER, deterministic version/build/revision/dirty metadata, and Doctor identity comparison.
- Limit build-app to the app, helper, and broker products, and make release packaging reject version mismatches.
- Target cleanup release identity 0.11.0 with build number 7.

## Task 2: Add Aggregate Runtime Metrics

- Add low-overhead metrics for ticks, automation rollout I/O, state save attempts/writes, subprocesses, SQLite queries, broker scans/status writes, and owned temporary files.
- Persist a separate metrics snapshot no more than every five minutes and on clean shutdown.
- Add no per-tick disk write and no sensitive content.
- Prove fixture benchmark overhead is below one percent.

## Task 3: Internalize and Simplify BridgeCore

- Remove the BridgeCore library product after a final repository/build-script consumer scan; retain BridgeCore as an internal target.
- Reduce cross-target declarations to package access and module-only declarations to internal/private.
- Remove inert stylePrompt/defaultStylePrompt, RuntimePaths.codexHomeDir, the SQL quoting alias, and the self-test-only legacy Codex stream parser.
- Preserve legacy state/config decoding, including migration-only BridgeState fields and unknown stylePrompt input.
- Consolidate attachment-path normalization, recent-image eligibility, and duplicated test support.

## Task 4: Harden Process Execution

- Make ProcessRunner always drain stdout and stderr concurrently.
- Add bounded capture, cancellation, explicit timeout, SIGTERM, a two-second grace period, and process-tree SIGKILL.
- Preserve safe streaming inspection.
- Apply timeouts: SQLite compatibility 10 seconds, text AppleScript 30 seconds, attachment AppleScript 60 seconds, and sips 20 seconds.
- Cover simultaneous large stdout/stderr, UTF-8 chunk boundaries, inspector cancellation, ignored SIGTERM, and timeout races.

## Task 5: Make Automation Scanning and State Persistence Incremental

- Add optional per-automation rollout cursors with file identity, committed byte offset, last complete turn, discovery time, and update time.
- Read only complete appended JSONL lines; invalidate safely on truncation, replacement, corruption, or missing files.
- Add legacy, shadow, and cursor modes; legacy remains authoritative until 48 hours of zero decision mismatches.
- Keep delivery watermarks as the at-most-once authority.
- Add a serialized persistence coordinator that skips unchanged saves, coalesces only noncritical progress for at most five seconds, and saves durability-critical state immediately.
- Cache configuration and reload only when file identity or modification time changes.

## Task 6: Add Native SQLite Compatibility Modes

- Add an OS-only CSQLite system-library target and a shared read-only MessagesSQLiteDatabase actor using persistent connections and prepared statements.
- Inject the database into inbound fetching and outbound evidence checks without changing SQL semantics or Full Disk Access errors.
- Add cli, shadow, and native modes; compare inbound results in shadow mode and retain CLI rollback.
- Cover text, attributed bodies, attachments, replies, tapbacks, Unicode, quoting, busy databases, invalidation, and large backlogs.

## Task 7: Make the Permission Broker Event-Driven and Bound Retention

- Add AXObserver and workspace-launch notifications, 100 ms event coalescing, process-scoped single-pass traversal, and a five-second full fallback.
- Add poll, shadow, and event modes; event authority requires a seven-day shadow miss rate below 0.1 percent.
- When disabled, perform no AX scans; write status only on semantic change or a 30-second heartbeat.
- Rotate helper and broker logs at five 5 MB generations.
- Tail recent events from the end and add report-only owned-artifact retention before enforcement.
- Restrict orphan cleanup to bridge-owned directories, unreferenced files older than eight days, with symlink and path-escape protection.

## Task 8: Finish Structural, Documentation, and Operational Cleanup

- Split oversized service, app-server, CLI, and test files by responsibility without widening access beyond what cross-file compilation requires.
- Move superseded tracked plans to docs/archive with explicit status metadata.
- Correct version, routing, automation gate, uninstall, source-versus-installed, and release documentation.
- Preserve local transcript archives outside the tracked release.
- Measure Codex app-server startup cost. Add a disabled-by-default pool of at most three sequential connections only if startup exceeds ten percent of median short-turn latency; otherwise document the rejected optimization.
- Run the full source, bundle, staged-install, live, restart, automation, retention, performance, rollback, and 24-hour soak gates.

## Final Acceptance

- swift test discovers and runs the deterministic suite.
- Zero rollout-content bytes are read while automation state is unchanged.
- Zero state writes occur across 100 idle ticks.
- Zero sqlite3 subprocesses occur in native steady state.
- Broker fallback scans are at most 12 per minute and unchanged status writes at most two per minute.
- Helper and broker average idle CPU remain below one percent; RSS growth remains below 10 MB during a 30-minute idle soak.
- Native Messages fetch p95 is below 50 ms.
- Built, user-installed, runtime-managed, and running identities agree.
- A rollback restores the prior bundles, agents, configuration, and state in under five minutes.
