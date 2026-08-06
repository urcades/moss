# Uninstall

Messages Codex Bridge installs source-build artifacts under your home directory
and uses user LaunchAgents. It does not install system-wide files.

For Homebrew installs, stop the runtime LaunchAgents before uninstalling the
formula:

```sh
mossctl stop --remove-plist
brew uninstall moss
```

Homebrew removes only formula-managed files. Runtime config, state, logs, and
the app-support runtime app copy are preserved unless you remove the runtime
directories below.

Removing a source checkout or `.build` directory does not stop or uninstall an
installed bridge. Conversely, the default scripted uninstall removes both the
user-installed and runtime-managed app bundles but deliberately preserves the
source checkout, configuration, state, and logs.

## Scripted Uninstall

Preview the uninstall:

```sh
./BuildSupport/uninstall-local-app.zsh --dry-run
```

Remove installed apps and LaunchAgents while preserving runtime config, state,
and logs:

```sh
./BuildSupport/uninstall-local-app.zsh
```

Also remove runtime config, state, and logs:

```sh
./BuildSupport/uninstall-local-app.zsh --purge-state
```

## Manual: Stop Running Services

```sh
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.moss.MessagesCodexBridge.Helper.plist" 2>/dev/null || true
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.moss.MessagesCodexBridge.PermissionBroker.plist" 2>/dev/null || true
osascript -e 'tell application id "com.moss.MessagesCodexBridge" to quit' 2>/dev/null || true
```

## Remove Installed App And LaunchAgents

```sh
rm -rf "$HOME/Applications/MessagesCodexBridge.app"
rm -rf "$HOME/Library/Application Support/MessagesLLMBridge/Applications/MessagesCodexBridge.app"
rm -f "$HOME/Library/LaunchAgents/com.moss.MessagesCodexBridge.Helper.plist"
rm -f "$HOME/Library/LaunchAgents/com.moss.MessagesCodexBridge.PermissionBroker.plist"
```

## Optional: Remove Runtime State And Logs

This deletes trusted senders, bridge state, logs, and helper status files.

```sh
rm -rf "$HOME/Library/Application Support/MessagesLLMBridge"
rm -rf "$HOME/Library/Logs/MessagesLLMBridge"
```

## Optional: Remove Build Output

From the repository root:

```sh
rm -rf .build .swiftpm
```

macOS privacy permissions granted in System Settings remain visible to macOS
until the system prunes them or you remove them from System Settings.
