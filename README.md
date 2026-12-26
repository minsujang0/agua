<p align="center">
  <img src="docs/images/logo.png" width="128" alt="Agua icon">
</p>

<h1 align="center">Agua</h1>

<p align="center">
  A taskbar for macOS — per-window app bar, AI-grouped notification inbox, start menu, and agent session chips.
</p>

<p align="center">
  <b>English</b> · <a href="README.ko.md">한국어</a>
</p>

<p align="center">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-000?logo=apple">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-SwiftUI-F05138?logo=swift&logoColor=white">
  <img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-blue">
</p>

![Agua bar](docs/images/bar.png)

Agua replaces the Dock with a bar along the bottom of the screen. It is a single Swift/SwiftUI app built with `swiftc` — no Xcode project.

> [!NOTE]
> The UI strings are Korean for now (e.g. 주의 = "needs you", 모두 읽음 = "mark all read"). The screenshots use made-up data.

## Features

### App bar
- Running and pinned apps, with dots under each icon for its open windows (the frontmost app is highlighted).
- Hover an icon to see window thumbnails; pick one to raise just that window.
- One bar per display. When space runs out, the media widget in the tray collapses first.
- Pin the notification inbox as its own window in the bottom-right corner, with a thin one-line-per-channel mode.
- **Media box**: a button next to the music and clock pill. Click to open a grid above the bar with the apps you tucked away (drag an app onto it, or right-click → media box).
- **Fold-away section**: the `‹` handle at the right end of the app row. Click to unfold rarely used apps in place; it folds back after the pointer leaves (drag an app onto the handle, or right-click).
- ⌥Tab window switcher and now-playing controls. Click the battery for health, cycle count and power draw; click the clock for a month calendar and today's events.

### Agent sessions
![Agent chip](docs/images/agent-chip.png)

- Shows which Claude Code / Codex sessions are working and which are waiting on you, as a badge on the app that owns them.
- A chip next to the start button cycles through sessions that just finished. ⌥Esc opens the next waiting one.
- Scripts can push their own chips: a progress chip (`aguactl status`) or a question with buttons (`aguactl ask`) that returns the answer.

### Notification inbox
![Notification inbox](docs/images/notifications.png)

Agua reads the macOS notification history and groups it by conversation (Slack channel, chat, issue, mail thread).

- Each group gets a one-line summary and a "needs you" count from your local [Codex CLI](https://github.com/openai/codex) (optional).
- Clicking a card presses the original notification in Notification Center, so the app opens exactly where it meant to. If that fails, Agua falls back to the deep link inside the notification.
- Swipe a card to dismiss it. Right-click to mute an app or a channel for an hour, for today, or for good.
- It learns from what you do — open, expand, dismiss, mute — how likely you are to open each channel, and uses that to order the panel and adjust the "needs you" count.
- If you read the conversation in its own app (judged by the front window's title), Agua marks it read too.

### Start menu
![Start menu](docs/images/start-menu.png)

- Pinned apps (with window dots), suggestions (recent apps and agent sessions), repos, recent files, today's events with a join button.
- Search apps, repos, files and System Settings panes; a calculator; hand the query to Claude, the web or Linear. Brightness, Do Not Disturb and volume.

## Install

Requires macOS 14+ on Apple Silicon and Xcode or the Command Line Tools (`swiftc`).

```bash
git clone https://github.com/minsujang0/agua.git
cd agua
./build.sh
open ~/Applications/Agua.app
```

`build.sh` builds `~/Applications/Agua.app` and links `aguactl` into `~/.local/bin`. It quits a running Agua before installing and does not relaunch it.

The bundle ID defaults to `local.agua.Agua`. To use your own, create `build.local` in the repo root with `BUNDLE_ID=...` (it is git-ignored). Changing the bundle ID means granting the permissions below again.

### Permissions

| Permission | Used for |
|---|---|
| Accessibility | Listing and raising windows, pressing Notification Center items |
| Screen Recording | Window thumbnails |
| Full Disk Access | Reading notification history (`~/Library/Group Containers/group.com.apple.usernoted`) |
| Calendars | Today's events in the start menu |

If your keychain has a code-signing certificate, the build uses it. Ad-hoc signatures change on every build, so macOS drops the permissions each time.

## Settings and CLI

Change settings in the app's settings window or with `aguactl`. Every key is listed in [docs/SETTINGS.md](docs/SETTINGS.md).

```bash
aguactl list                    # all settings
aguactl set barScale 1.1        # change one
aguactl notifs                  # notification groups, summaries, learned scores (JSON)
aguactl start                   # toggle the start menu
aguactl status "Running tests" --progress 0.4
aguactl ask "Deploy now?" --options "Yes,No" --wait
```

## Privacy

- Notifications are read on this Mac only. With summaries on, unread notification text goes through your local `codex exec` to whatever model that CLI uses. Turn it off with `aguactl set notifSummarize false`.
- Read state and learned scores stay in `UserDefaults` and `~/Library/Application Support/AppBar/`.

## Caveats

- Uses private APIs: `_AXUIElementGetWindow` (AX window → window ID), SkyLight window ordering, MediaRemote (now playing). A macOS update can break them.
- The notification database layout and Notification Center's accessibility tree are undocumented; tested on macOS 27.

## License

MIT
