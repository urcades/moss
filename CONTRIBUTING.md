# Contributing

Thanks for taking a look at Messages Codex Bridge.

## Development Setup

```sh
git clone https://github.com/urcades/moss.git
cd moss
./BuildSupport/install-local-app.zsh --safety standard
```

## Validation

Run these before opening a PR:

```sh
zsh -n BuildSupport/*.zsh
./BuildSupport/check-toolchain.zsh
swift test list
swift test
./BuildSupport/check-package-surface.zsh
./BuildSupport/build-app.zsh
swift run codexmsgctl-swift doctor
```

`./BuildSupport/release-checks.zsh` runs the automated portion of the release
checklist (toolchain and script preflight, version and package-surface checks,
discovered tests, app build, and bundle identity read-back) with a
PASS/FAIL line per step.

Doctor can report missing macOS permissions on a fresh machine. Include that
context in issues or PRs when relevant.

The QA and gate methodology behind the test suites is documented in:

- `docs/BRIDGE_HARDENING_MATRIX.md`
- `docs/BRIDGE_GATE_GOALS.md`
- `docs/BRIDGE_CONTINUOUS_GOALS.md`

## Useful Runtime Paths

```text
~/Library/Application Support/MessagesLLMBridge/
~/Library/Logs/MessagesLLMBridge/
```

## Pull Requests

Keep PRs focused. Include the commands you ran, any Doctor failures, and whether
the change affects the menu-bar app, helper, permission broker, installer, or
runtime config.
