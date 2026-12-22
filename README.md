<p align="center">
  <img src="Rapto/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="96" alt="Rapto icon">
</p>

<h1 align="center">Rapto</h1>

<p align="center">
  A tiling window manager for macOS: ready-made and custom layouts, automatic tiling,<br>
  keyboard shortcuts, window groups and a bar that shows every desktop.
</p>

<p align="center">
  <a href="https://rapto.app">Website</a> ·
  <a href="https://rapto.app/download">Download</a> ·
  <a href="https://rapto.app/docs">Documentation</a> ·
  <a href="https://rapto.app/changelog">Changelog</a>
</p>

<p align="center">
  <img src=".github/readme-hero.webp" width="820" alt="Window Flow 3D switcher showing live window previews across macOS desktops">
</p>

Rapto is free and open source, with no trial, subscription or license key. Most people should simply
[download the app](https://rapto.app/download) or install it with Homebrew; this repository is for
those who want to read the code, build it themselves or contribute.

## Install

- **Direct download:** [rapto.app/download](https://rapto.app/download) or [GitHub Releases](https://github.com/LevkaDev/Rapto/releases/latest).
- **Homebrew:**

```bash
brew install --cask levkadev/tap/rapto
```

## Features

- **Four modes, chosen per display and per desktop.**
  - *Drag to Snap*: snap dragged windows to the screen edges, the top bar or a layout. Drop
    several in one zone to group them.
  - *Manual*: pick a layout for the desktop, and Rapto keeps current and new windows in its
    slots.
  - *Auto Tiling*: Rapto switches layouts on its own as windows open and close, and groups
    any extras.
  - *None*: Rapto stays out of the way on that desktop.
- **Layouts.** A set of standard layouts, plus an editor for drawing your own right on the
  screen.
- **Window groups.** Several windows share one slot and you cycle through them.
- **Desktops Bar.** See every desktop and what is open on it, switch with a click and drag
  apps between desktops.
- **Workspaces.** Save the apps you use for a task and where each window goes, then bring
  them all back or close them all at once.
- **Keyboard shortcuts** for layouts, moving and swapping windows, focusing a slot and
  switching desktops, with a Vim-style preset.
- **Window Flow & Window Switcher**, resizing neighbours together, swapping by drag, floating
  windows and a focus mode.
- **Multiple displays** with independent settings.
- **CLI, `rapto://` links and AppleScript.** Control desktops, windows, layouts, workspaces,
  and settings export/import from Terminal, scripts, AI agents, Apple Shortcuts, Stream Deck,
  BetterTouchTool, or Raycast (`rapto --help`; install from Settings → General → Command Line
  Tool, or automatically via Homebrew).

### Read the current layout from Terminal

```sh
rapto snapshot --json
rapto snapshot --display "$displayID" --json
```

Use an exact `displays[].id` from the first command or from `rapto status --json`.
The snapshot reports Rapto's view of each display's current desktop, including while
paused. Frames are `[x, y, width, height]` in points from the top left of the primary
display. Slot numbers start at 1. Each slot's `windowIDs` keeps the group's cycling
order. Drag to Snap zones describe possible positions, without inferring membership
from window positions.

Check `schemaVersion` (currently 1) and `unknown` before using the data. Paths in
`unknown` use zero-based array indices and identify unavailable values or partial
window lists. The snapshot omits titles and does not scan windows for keyboard
focus, so `focusedWindowID` is `null`. A slot's primary window can differ from the
window on top.

`sessionID` changes when Rapto restarts. Within a session, `revision` starts at 1
and increases when a query observes a change across any display, even with a filter.
Changes that reverse between queries can go unseen. On failure, check the nonzero
exit status and read the JSON error from standard error.

### Change a mode or layout on a specific desktop

Use `sessionID`, `displays[].id` and the same display's `desktopID` from
`rapto snapshot --json`. Use a layout UUID from `rapto layouts --json`.
Put all options before the command.

```sh
rapto --strict --json --if-session "$sessionID" --display "$displayID" --if-desktop "$desktopID" mode manual
```

Read a new snapshot and confirm the same session, display and desktop are
still active and the mode is `manualAssignment` before applying the layout.

```sh
rapto --strict --json --if-session "$sessionID" --display "$displayID" --if-desktop "$desktopID" layout "$layoutID"
```

Strict actions target the current desktop on the specified display. They stop
if Rapto has restarted, the desktop has changed or the target is ambiguous.
They never switch desktops. Choose `manual`, `auto`, `snap` or `off`. In Manual,
selecting a layout arranges windows. In Drag to Snap, it sets the zones for
future drags. Auto Tiling and None reject layout changes.

With `--json`, success returns one object on stdout with `schemaVersion` 1 and
a `status` of `unchanged`, `completed` or `accepted`. An accepted change can
still be moving windows. Check the result before continuing. Errors return
one object on stderr with `code` and `message`. The exit code is 0 for success,
2 for invalid arguments and 1 for other errors. After `timeout` or
`outcomeUnknown`, read a fresh snapshot before deciding what to do. Never
retry automatically or drop the guards to talk to an older app.

### Keep your settings in a TOML file

Settings, a TOML file and the command line change the same settings, so use
whichever you like. The file is optional. Create it in Settings → General →
Settings File, or in Terminal:

```bash
rapto config init
```

Rapto writes your current settings to `~/.config/rapto/config.toml`. Save an edit
and Rapto applies it. Change something in Settings and Rapto updates that line,
leaving your comments and formatting as they are. If both change, the last save
wins. The file can be a link into your dotfiles folder.

A file with a mistake is not applied at all: your settings stay as they were, and
Settings and `rapto config status` say what to fix. Remove a line to manage that
setting only in Rapto. If you turn the file off or delete it, your settings stay.

Custom layouts, layout shortcuts, workspaces and the modes of your desktops are not
in the file. `rapto config export` saves all of them to a JSON file. On another Mac,
import it with `rapto config import` before using a settings file that names a custom
layout. The modes and layouts of your desktops do not carry over, so choose them there.

Single settings work with or without the file:

```bash
rapto config list
rapto config get appearance.windowGap
rapto config set appearance.windowGap 8
rapto config set apps.ignored com.example.one com.example.two
rapto config reset appearance.windowGap
```

### Share selected settings with a TOML profile

Use the command line tool from the same version of Rapto. Start Rapto to
export, preview or apply a profile. While paused you can export and preview.
If you have set `RAPTO_SOCKET`, unset it before following these examples.
Profile commands never fall back to another running copy.

```sh
rapto config dump
rapto config dump "$HOME/Rapto profile.toml"
rapto config validate "$HOME/Rapto profile.toml"
rapto config apply "$HOME/Rapto profile.toml" --dry-run
```

A profile is optional. Rapto keeps your settings in the app. It reads a
profile only when you ask it to. After editing a file, run `config apply`
again. To share changes made in Settings, export a new file.

The profile includes the default mode for new desktops, gaps, highlight
settings, the global Auto Tiling limit, built-in layout choices and the
12 directional focus, swap and move shortcuts. Key names use physical US
keyboard positions. `alt` means Option and `disabled` marks a cleared shortcut.

`dump` lists skipped settings on standard error, including custom layouts,
unsupported keys or gaps, and the reserved shortcuts `cmd-tab`, `cmd-q` and
`cmd-w`. If several of the 12 actions share a shortcut, Rapto skips and
lists all of them. Actions set to `"disabled"` stay in the file.

Rapto validates the generated TOML before writing it. The file leaves out
apps, displays and individual desktops.
Pass a file path directly to protect existing files and symbolic links.
Shell redirection can overwrite an existing file before Rapto runs.

You can keep just the settings you want to compare. For example, save this
as `gaps.toml` to preview a different gap while keeping all other settings.

```toml
schema = 1

[appearance]
windowGap = 12
```

`validate` checks the file locally, even with Rapto closed. Use a UTF-8 TOML
1.1 file up to 64 KiB with `schema = 1` and at least one setting. Names are
case-sensitive. Unknown fields, duplicate keys and invalid values reject
the whole profile. Gaps are integers from 0 to 24 in steps of 4. The Auto
Tiling limit is 2 to 8. Write modifiers in `ctrl-alt-shift-cmd` order.

`apply <path> --dry-run` shows differences, local overrides and known
shortcut conflicts. Other apps may still be using a proposed shortcut.
The preview leaves settings and windows unchanged.

To try the gap above, preview the file first. The second command can move
or resize windows.

```sh
rapto config apply gaps.toml --dry-run
rapto config apply gaps.toml
```

Rapto reads the file again and changes only the settings you included.
Saved desktop modes and local Auto Tiling limits stay in place. To change
the default mode, each display must have a current desktop with a saved
mode. If Rapto cannot confirm that, omit `general.defaultModeForNewSpaces`.
Applying matching values again skips the backup and leaves windows alone.

#### Transfer shortcuts

You can copy the `[shortcuts]` section from a dump or list just the actions
you want to change. Rapto keeps your base preset and all omitted shortcuts.
For example, save this as `focus.toml` to exchange the left and right focus
shortcuts in the Rapto preset.

```toml
schema = 1

[shortcuts]
focus_left = "ctrl-alt-right"
focus_right = "ctrl-alt-left"
```

```sh
rapto config apply focus.toml --dry-run
rapto config apply focus.toml
```

Rapto checks the final assignments together, including shortcuts for other
commands and layouts. In Vim Style, those two combinations already move a
window between displays. A conflict blocks the whole profile, including
any gap or layout changes. Choose different keys or omit the conflicting
lines. Use `"disabled"` to clear an assignment.

An exchange reuses both registered keys. When you apply a profile with new
combinations, Rapto asks macOS to register them. If macOS refuses a
combination, Rapto rejects the profile. Finish recording shortcuts in
Settings first. If Rapto pauses shortcuts for your terminal, run the
command from a terminal where shortcuts are active.

If a shortcut fails to come back after a pause, `--dry-run` names the
action and its current shortcut. If another app is using the combination,
free it there. Then click **Try Again** in Settings → Shortcuts. If Rapto
asks you to restart, do that first. To apply other settings while a
shortcut is unavailable, leave out the `[shortcuts]` section.

#### Undo changes

Before making changes, Rapto saves and checks a full JSON backup, then
prints its path with the result. It keeps the five most recent profile
backups in `Rapto/Settings Backups/Profiles` under Application Support.
Keep them private. They may include app lists and other personal settings.
If a write fails, Rapto tries to restore the previous values and keeps
the backup. The values shown in Settings may differ from what was saved.
If Rapto cannot confirm recovery, it shows a warning at the top of every
Settings tab. Until you restart Rapto, you can't edit the affected
settings, preview or apply profiles, or import or export settings.
If the disk is full, free up space first. After restarting, check your
settings and shortcuts before deciding whether to restore the backup.
Local validation still works.

To undo just the exchange above, swap the two values in `focus.toml`
and apply it again. Keep both lines in the same file.
For other changes, use Settings or apply a profile with the old values.
For a full restore, substitute the printed path in the command below.
**Import replaces other settings too, including newer changes, and
restarts Rapto.** Window positions may differ after restoring.

```sh
env -u RAPTO_SOCKET rapto config import "/path/to/your backup.json"
```

Warnings and errors go to standard error. The exit code is 0 for success,
2 for invalid input or conflicts within Rapto and 1 for other failures,
including an unsuccessful registration with macOS. If you lose the
reply, run the preview again before retrying.

## Requirements

- macOS 26 or later, Apple Silicon or Intel.
- **Window control** permission, to move and resize windows. On macOS 27.3 and later, open
  System Settings → Privacy & Security → System & App Protection Override. For full
  functionality, add Rapto and select “Override System Protections”. This gives Rapto
  full control of your Mac. With access to selected apps, Rapto can arrange windows
  only in those apps and can’t switch desktops. On earlier versions, allow Rapto in
  Accessibility.
- **Screen Recording** permission, optional: it lets Rapto show live previews of your windows
  in Window Flow and the layout overlay, and match the highlight border to each window's corners.
  Without it, Window Flow still works as an app-icon overlay. The images stay in memory and are
  never saved or uploaded.

## Privacy

Rapto works entirely on your Mac. It has no servers, accounts, analytics or crash
reporting. The only network request is the update check ([Sparkle](https://sparkle-project.org)
downloads a small feed file from GitHub). The full policy is at
[rapto.app/privacy](https://rapto.app/privacy).

## Private macOS APIs

macOS has no public API for desktops (Spaces), so Rapto, like other window managers, calls a
small set of undocumented system functions. They are declared at the top of the files that
use them, mainly `SpaceBarController.swift`, `SpaceManager.swift`, `DockSpaceSwipe.swift` and
`WindowTitleResolver.swift`, with direct desktop moves in `DirectDesktopMove.swift` and
`SingleWindowDesktopMove.swift`.

| Functions | Used for |
| --- | --- |
| `CGSMainConnectionID`, `CGSCopyManagedDisplaySpaces`, `CGSGetActiveSpace`, `CGSCopySpacesForWindows` | Listing desktops, finding the current one and the desktop a window is on |
| Synthetic Dock swipe events | Switching desktops |
| `SLSBridgedMoveWindowsToManagedSpaceOperation` | Moving one window between ordinary desktops without switching desktops. Rapto checks the window's destination and keeps the drag method for systems that cannot move it directly. |
| `SLSProcessAssignToSpace` | On macOS 27.3.x, temporarily assigning a process to a desktop on the same display. Available with one display or two displays with separate Spaces. Other document windows of the same process must already be on the destination desktop. Rapto skips apps with a Dock assignment. |
| `CGSGetSymbolicHotKeyValue`, `CGSIsSymbolicHotKeyEnabled`, `CGSSetSymbolicHotKeyEnabled` | Reading and toggling the system desktop shortcuts |
| `_AXUIElementGetWindow`, `_AXUIElementCreateWithRemoteToken` | Matching an Accessibility window to its window number, and reaching windows on other desktops to read their titles |
| `GetProcessForPID`, `_SLPSSetFrontProcessWithOptions` | Bringing one window of an app to the front without its other windows |
| `SLSMainConnectionID`, `SLSWindowIsOrderedIn`, `SLSCopyWindowsWithOptionsAndTags` | Checking whether a window is shown on the current desktop and reading true per-desktop window stacking order for Window Flow |
| The `CGSSessionScreenIsLocked` key of the session dictionary | Screen lock state |

These functions can change in any macOS release. Places where Rapto works around system
behaviour are marked in the code with `// MARK: - Workaround:` and a short explanation.
Because of these calls and because it controls other apps' windows, Rapto is not sandboxed
and cannot be distributed through the Mac App Store.

## Building from source

You need Xcode 26 or later (checked with Xcode 26.6 and 27.2).

```bash
git clone https://github.com/LevkaDev/Rapto.git
cd Rapto
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig   # then put your team ID in it
open Rapto.xcodeproj
```

Select the `Rapto` scheme and run. The Debug configuration builds **Rapto Debug**
(bundle ID `app.rapto.mac.debug`), which has its own settings and permissions and can be
installed next to the released app. Rapto Debug keeps custom layouts and settings backups
in `~/Library/Application Support/Rapto Debug/`. Existing layouts and backups stay with
the released app in `~/Library/Application Support/Rapto/`.

- **Signing.** Your Apple Developer Team ID goes in `Config/Signing.local.xcconfig`, which
  git ignores; the project file itself holds no team, so do not set one in Xcode's
  *Signing & Capabilities*. A free Apple ID is enough. macOS ties the Accessibility and
  Screen Recording permissions to the app's signature, so sign with your team; the example
  file also shows ad-hoc signing, with which macOS asks for the permissions again after
  every build. All of this is for the Debug configuration. Release is signed with a
  Developer ID certificate; without one, build it unsigned by adding
  `CODE_SIGNING_ALLOWED=NO` to the `xcodebuild` command.
- **Dependencies.** Swift Package Manager fetches Sparkle and
  [swift-toml](https://github.com/mattt/swift-toml) on the first build.
  Only the command line tool links the TOML library.
- **Tests.** Run `scripts/test-headless.sh` for the same independent tests that GitHub
  Actions runs on each pull request. They use a temporary Swift package and do not
  launch Rapto or need a logged-in desktop. For the full suite, quit Rapto Debug
  first, then run the `RaptoTests` target (`⌘U`) in Xcode.
- **Logs.** `~/Library/Logs/Rapto/debug.log` when file logging is turned on in Settings, or
  `log stream --predicate 'subsystem == "app.rapto.mac"'`.

`build.sh` and `release.sh` produce the signed, notarized release and publish it. They are
only useful to maintainers; see `release.local.env.example`.
Run `scripts/test-release-notes.sh` to test version bumps and release notes on temporary
files using Bash and Python 3. It needs no signing credentials or network access.

## Contributing

Bug reports and pull requests are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md)
first, and run `git config core.hooksPath .githooks` once in your clone: the hooks keep
build output, local settings and personal data out of commits. If you work with an AI
coding agent, its rules are in [AGENTS.md](AGENTS.md). To report a security problem, see [SECURITY.md](SECURITY.md).

## Acknowledgements

- Instant desktop switching is based on
  [InstantSpaceSwitcher](https://github.com/jurplel/InstantSpaceSwitcher) by jurplel (MIT).
  Thank you. Its license notice is in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- Updates are delivered with [Sparkle](https://sparkle-project.org).
- Inspired by [Amethyst](https://github.com/ianyh/Amethyst) and
  [Raycast](https://www.raycast.com) (carrying a window to another desktop by holding its
  title bar) and by [Hammerspoon](https://www.hammerspoon.org) (adding a desktop through
  Mission Control).

## License

Rapto is free software: you can redistribute it and modify it under the terms of the
[GNU General Public License](LICENSE) as published by the Free Software Foundation, either
version 3 of the License or, at your option, any later version (`GPL-3.0-or-later`). It
comes with no warranty.

The name "Rapto" and the Rapto icon are trademarks of the author and are not covered by
that license. If you distribute a modified version, please give it a different name and
icon.
