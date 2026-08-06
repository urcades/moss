# Release Checklist

Manual validation for the current source-build release.

## Automated Checks

Run from the repository root:

```sh
./BuildSupport/release-checks.zsh
```

The script runs the automatable checks sequentially with a PASS/FAIL line per
step and stops at the first failure: `zsh -n` syntax checks for every
`BuildSupport/*.zsh` script, toolchain and BuildSupport behavior preflights,
`./BuildSupport/check-version-consistency.zsh`, the deterministic package
surface check, `swift test list`, the authoritative `swift test` suite,
optimized metrics-overhead and native SQLite p95 performance gates,
`./BuildSupport/build-app.zsh`, and PlistBuddy read-back of version, build,
Git revision, and dirty metadata across the app, helper, and broker bundles.
Release metadata overrides must match `VERSION` and `BUILD_NUMBER`; scripts
reject mismatches instead of creating a misleading artifact identity.

Then run the remaining checks that need a configured machine:

```sh
swift run codexmsgctl-swift configure --help
swift run codexmsgctl-swift doctor
```

Confirm the configure help includes `--codex-cwd PATH`. All commands should
complete successfully. Doctor may report missing macOS
permissions on a fresh machine; grant the requested permissions and rerun Doctor
before cutting a release.

For the Homebrew tap, validate the matching formula in `urcades/homebrew-moss`:

```sh
brew audit --strict --online urcades/moss/moss
brew reinstall --build-from-source urcades/moss/moss
brew test urcades/moss/moss
```

## App Smoke Test

1. Open the built app:

```sh
./BuildSupport/install-local-app.zsh --safety standard
```

2. Confirm the menubar process runs from `~/Applications/MessagesCodexBridge.app`.
3. Confirm the menu header shows the release version.
4. Open `Trusted Senders...`.
5. Add a test sender.
6. Remove the test sender, or replace it with the real trusted sender.
7. Close the Trusted Senders window and confirm the menu-bar app stays alive.
8. Configure the portable Codex working-directory setting for this deployment
   while preserving its selected safety profile:

```sh
swift run codexmsgctl-swift configure --preserve-safety --codex-cwd /Users/moss/Developer/Moss
```

The installed/Homebrew equivalent is `mossctl configure`. Confirm the status
output reports that exact Codex cwd. For `standard`, outgoing attachments should
remain `restricted` and permission broker auto-clicking should remain `off`.

9. Confirm status reports the trusted sender list:

```sh
swift run codexmsgctl-swift status
```

10. Send `/status` from a trusted sender and confirm the bridge replies.
11. Send a normal prompt and confirm Codex replies from a task under the Moss
    project (`cwd=/Users/moss/Developer/Moss`). Confirm its title is exactly the
    current `America/New_York` slice: `MMMM d (Day)` from 6:00 AM through
    5:59:59 PM, or `MMMM d (Night)` from 6:00 PM through 5:59:59 AM using the
    date on which the Night slice began.
12. Send a second normal prompt in the same slice and confirm it resumes the
    same task instead of creating another one.
13. Send `/new` and `/reset`; confirm each returns guidance to request separate
    work naturally, neither creates or closes a Codex task, and the next
    ordinary prompt still routes to the current receipt-time slice.
14. Reply to an automation delivery. Confirm the human reply runs in the
    current Day/Night task with the delivery available as context, while the
    automation's execution session and title remain unchanged.
15. Rely on the deterministic test suite for delayed historical receipt-time
    routing, invalid-timestamp processing-time fallback plus helper-log warning,
    and 6:00 AM/6:00 PM overlap; a release smoke should not require waiting at a
    wall-clock boundary or injecting malformed Messages data.
16. Quit and reopen the menu-bar app.
17. Run Doctor again and confirm the bridge is still healthy.
    Confirm built, user-installed, runtime-managed, launchd-configured, and
    running version/build/revision/hash identities agree.
18. Confirm helper and broker LaunchAgents remain loaded:

```sh
launchctl print "gui/$(id -u)/com.moss.MessagesCodexBridge.Helper"
launchctl print "gui/$(id -u)/com.moss.MessagesCodexBridge.PermissionBroker"
```

19. After a logout/login or restart, confirm the helper is still loaded and
    `/status` still works.
20. Confirm uninstall instructions in `docs/UNINSTALL.md` match the installed
    files and LaunchAgent labels.
21. Confirm the app bundle contains `MessagesCodexBridge.icns` and Info.plist
    includes `CFBundleIconFile`.
22. Keep `automationScanMode=legacy`, `messagesDatabaseMode=cli`, and
    `permissionBrokerMode=poll` for the 0.11.0 package-internalization release.
    Change only one authority per later release window and record its required
    shadow/soak evidence before activation.

## Release Steps

After the automated checks and smoke test are green:

1. Ensure `main` is up to date and clean.
2. Push `main`.
3. Confirm the GitHub repo description and topics are set.
4. Create the annotated tag:

```sh
git tag -a vX.Y.Z -m "Messages Codex Bridge vX.Y.Z"
git push origin vX.Y.Z
```

5. Create a source-build GitHub release from `vX.Y.Z` without binary artifacts
   unless a notarized zip has been produced separately.
6. Update and push `urcades/homebrew-moss` for the new release tag.

## Deferred Work

- Signed and notarized zipped app distribution.
