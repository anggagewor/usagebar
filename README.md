<img src="icon.png" width="96" align="right" alt="UsageBar icon">

# UsageBar

A tiny macOS menu bar app that shows your **Claude** (Claude Code subscription) and **Kiro** usage at a glance.

The menu bar shows `C 6% · K 0%` (Claude 5-hour session · Kiro credits). Click it for a card per provider with progress bars and reset times.

<img src="preview.png" width="300" alt="UsageBar menu">

- Single Swift file, no Xcode project, no dependencies
- Refreshes every 5 minutes, or on demand with **Refresh** (⌘R)
- Bars turn orange at 70% and red at 90%
- Starts at login via a LaunchAgent

## Requirements

- macOS 13+ with the Xcode Command Line Tools (`swiftc`)
- [Claude Code](https://docs.claude.com/en/docs/claude-code), logged in with a Claude subscription
- [kiro-cli](https://kiro.dev), logged in, at `~/.local/bin/kiro-cli`

## Install

```sh
git clone git@github.com:anggagewor/usagebar.git
cd usagebar
./build.sh
open ~/Applications/UsageBar.app
```

`build.sh` does the following:
- compiles `~/Applications/UsageBar.app`
- runs the parser self-test
- generates the app icon
- installs `~/Library/LaunchAgents/local.usagebar.plist`, so the app starts at login

Re-run it after changing the code.

## How it works

| Provider | Source |
|----------|--------|
| Claude | Reads Claude Code's OAuth token from the Keychain (`Claude Code-credentials`), then calls `GET https://api.anthropic.com/api/oauth/usage`. It shows the 5-hour and weekly limits, which include claude.ai usage. |
| Kiro | Runs `kiro-cli chat --no-interactive /usage`. This is a slash command, so it uses no credits. |

Notes:
- The token is only read, never stored or refreshed. If it expires, open Claude Code once and it renews itself.
- The Claude usage endpoint is undocumented and may change. When a source fails, its card shows the error and the menu bar shows `?`.

## Development

```sh
swiftc -O UsageBar.swift -o /tmp/UsageBar
/tmp/UsageBar --selftest            # parser checks
/tmp/UsageBar --preview out.png     # render the menu panel with live data
```

## Uninstall

```sh
launchctl unload ~/Library/LaunchAgents/local.usagebar.plist
rm ~/Library/LaunchAgents/local.usagebar.plist
rm -rf ~/Applications/UsageBar.app
```

## License

[MIT](LICENSE)
