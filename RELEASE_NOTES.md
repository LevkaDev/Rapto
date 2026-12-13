# Release Notes

## Version 6.10

### New
- 

### Improvements
- 

### Fixes
- With separate desktops on each display, the CLI and Workspaces now switch desktops on the intended display even when the pointer is on another screen.
- When you move a window to another display, Auto Tiling now rearranges the windows left behind.
- Auto Tiling now waits until you finish dragging a window, even when you quickly move it back to the original display.
- Windows moved to a smaller display now keep the bottom gap you chose in Auto Tiling.
- If you pause Rapto while dragging a divider, neighboring windows no longer overlap when you resume.
- A floating window now returns to its slot even when you quickly restore it from the Dock.
- The `rapto space` and `rapto move-to-space` commands now report success only after Rapto confirms the desktop change or window move.
- Floating a window now keeps it on its own display.
- The layout panel and CLI now use the display with the focused window when your displays share desktops.
- Windows near the edge of a display now keep their position when you move them to another desktop.
- The Desktops Bar now appears on your primary display even when “Displays have separate Spaces” is turned off in Mission Control.
- When you resize a slot near the edge of a display, neighboring windows now resize with it and stay on the correct display.
- After you drag a divider, you can keep resizing neighboring windows with keyboard shortcuts without getting stuck at the previous width.
- Windows no longer get stuck at their Focus Mode size when you restore them or drag them to fill a display.
- Windows in a group now keep their order when you switch desktops and come back.
- With window animations enabled, windows could resize but stay in the wrong place. Rapto now handles this when you swap windows, apply a layout, or switch desktops.
- Auto Tiling now keeps your window sizes when you switch desktops and quickly switch back.
- Installing or removing the `rapto` command in Settings now leaves any existing file, folder, or other command at that location untouched and lets you know about the conflict.
- Importing a settings file now checks layouts and settings before replacing your setup, and stops cleanly if your current custom layouts cannot be backed up safely.
- Importing settings on the same Mac now restores the Manual layout you chose for each desktop, even if you changed it after exporting.
- In Manual mode, windows now keep the gap you choose at the edge of the display when you change the spacing between windows.
- First-launch setup no longer gets stuck after you turn off macOS window tiling or Stage Manager, and reliably switches to your final chosen mode if you go back and pick a different one.
- Closing a Workspace no longer offers to close unrelated windows of the same app when its original windows were minimized or already closed, shows window names before closing, and lets you pick which windows to close for workspaces saved before a restart.
- The `rapto` command no longer sends a slow or interrupted command to another running copy of Rapto, and malformed `rapto://` links are rejected instead of acting on the active window.
- Changing window or screen edge gaps now updates Auto Tiling windows right away while keeping manually resized proportions intact.
- Dragging the edge of a grouped window now resizes the neighboring slots even if a window behind it sticks out slightly.
- Auto Tiling now keeps respecting your maximum window limit after closing a window, and deleting a custom layout automatically falls back to a built-in layout instead of leaving broken selections behind.
- Opening a Workspace now stops cleanly if you switch to another desktop, pause Rapto, change that desktop's mode, or open a different Workspace, so windows on another desktop are never rearranged.
- Switching desktops while opening a Workspace or reordering desktops no longer misses the transition or delays restoring the new desktop's layout.
- Switching to an empty Manual desktop no longer carries over windows or groups from the previous desktop, and displays set to None are no longer pulled back into a layout after launching Rapto or changing gaps.
- Minimized windows in Manual groups stay in their group when another window closes, opens, or moves onto that desktop.
- Using Focus Mode on one display no longer blocks new or moved windows from tiling and grouping on your other displays.
- Selecting multiple windows of the same app in the Manual layout overlay now moves every grouped window into its zone, keeps them open when Minimize Others is enabled, shows their zone badge, lets you click again to unselect, and clears pending groups if you switch layouts.
- Unfloating a window now checks whether its old slot, layout, desktop, or mode has changed so another window that moved into that slot is never pushed out of your layout.
- Floating windows stay floating when you switch layouts, restore layouts, change modes, or open Workspaces automatically; picking a floating window yourself in the Manual layout overlay cleanly unfloats it and places it into the chosen zone.
- Floating windows no longer steal keyboard focus from the app you just switched to when Rapto raises them in the background.
- Pausing Rapto now stops all window actions—including in-progress window moves and resizes, menus, the Desktops Bar, shortcuts, Window Flow, Focus Mode, floating windows, onboarding arrange buttons, Settings import, the `rapto` command, `rapto://` links, and AppleScript—while keeping Settings, status checks, settings export, and Resume available, and cleanly applies any gap, ignored-app, Focus Mode, or display changes once you resume.
- Cycling through groups of three or more windows—including multiple windows of the same app and Drag to Snap stacks—now steps cleanly in both forward and backward directions so switching forward and back returns to the window you started on.
- The `rapto` command and `rapto://` links now report a clear error instead of succeeding when an action cannot run, such as focusing a nonexistent or empty slot, restoring when no layout is active, or moving a window assigned to All Desktops.
- Dragging an app icon in the Desktops Bar now always moves whichever window of that app is currently in front, without causing the bar icons to jump when switching windows.
- Dragging a window straight from a Drag to Snap zone on one display into a zone on a second display now snaps to the new display's zone size instead of keeping the first display's zone.
- Drag to Snap windows on inactive desktops still adjust cleanly after a display resolution change even if Rapto restarts before you switch back to that desktop.
- Window Flow now updates window titles when you switch tabs or documents in the same window, even without Screen Recording permission.
- Window Flow keeps tracking recent window order accurately when you switch to another app through Window Flow and then switch between documents inside that app.
- Turning Focus Mode off now releases its keyboard shortcut right away, and turning it back on—even after launching Rapto with Focus Mode disabled—immediately restores your shortcut, double-click key, and custom Focus Zone without restarting.
- Multi-display shortcuts for moving windows between screens now update automatically when you connect or disconnect a display, without having to reapply your shortcut preset.
- Turning Window Grouping or Auto-group Same App on or off in Settings now takes effect immediately on active Manual layouts without restarting or reapplying the layout.
- Your single-display Snap Back preference is now saved across restarts, included in settings export and import, and automatically restored when you disconnect an external display.
- Saving a custom layout or Focus Mode zone now keeps your latest changes, even if you haven’t clicked the checkmark.
- If Rapto can’t save a custom layout, the editor stays open so you can try again without losing your work.

---

## Version 6.9

### New
- Control Rapto from Terminal, scripts, AI coding agents, Apple Shortcuts, Stream Deck, and BetterTouchTool with the built-in `rapto` command and `rapto://` links: switch desktops, move any app to another desktop or numbered slot by name, swap slots, focus apps and windows, apply layouts, open workspaces, toggle pause/float/focus mode, and export or import your settings file.
- Install or remove the `rapto` command in one click from Settings → General → Command Line Tool (Homebrew installs link it automatically).

### Fixes
- Right-clicking anywhere on the Desktops Bar now reliably opens Rapto's menu instead of being intercepted by menu bar manager apps.

---

## Version 6.8

### New
- Choose between two visual styles in Settings → Appearance: **macOS** (default, native Liquid Glass across Settings, snap zones, and floating panels) and **Neumorphic** (Rapto's sculpted matte look across the whole app).

### Improvements
- Redesigned the floating group indicator across Small, Medium, and Large sizes with smoother switching and a new **Vertical** orientation in Settings → Behavior to keep the top corners of windows clear.
- Drag to Snap, Move, and Swap previews now glide smoothly into place and keep the windows underneath crisp and readable, with clear color distinction between snapping, moving, and swapping.
- Rapto now lets you know when macOS desktop settings interfere with your layouts — if macOS automatically rearranges your desktops, or on multiple displays when "Displays have separate Spaces" is turned off — with a quick link to System Settings and an option to dismiss.

---

## Version 6.7

### Improvements
- Further polish to desktop moves: faster response and a cleaner, smoother experience overall.

---

## Version 6.6

### Improvements
- Moving windows between desktops is now faster and more reliable: Rapto remembers each app across restarts and updates, learns automatically as you move windows normally, and shows a brief hint if an unusual app needs one quick drag to learn.

### Fixes
- The active-window highlight now waits until newly opened apps settle into their slot, so it no longer lingers in the wrong place for slow-starting apps like Warp.

---

## Version 6.5

### Improvements
- Improved window moving between desktops from the Desktops Bar and by shortcut, with better reliability for Electron apps, custom title bars, and apps that start with a loading screen.
- The Desktops Bar no longer blocks app menus or menu bar icons when space gets tight: Auto-Hide now shows a desktop badge in the menu bar and reveals the full bar below when you point at the empty menu bar space, and Automatic mode switches to Auto-Hide automatically whenever the bar would touch menus or status icons.

### Fixes
- Moving a window away from an Auto-tiling desktop via the Desktops Bar no longer rearranges or resizes windows on the destination desktop.
- Slow-starting apps (such as Warp) are now placed into a Manual slot automatically once they finish launching, without needing to click them first.
- Changing display resolution now automatically adjusts layouts and snapped windows on other desktops as soon as you switch to them, without needing to run Restore Layout manually.

---

## Version 6.4

### Fixes
- Fixed a crash at launch that could happen on some display setups when the Desktops Bar was on.
- App icons in the Desktops Bar now stay in place when you switch between windows instead of shuffling or flickering, and auto-hiding bars fade out smoothly.

---

## Version 6.3

### Improvements
- Custom layouts can now be pinned to the top Drag to Snap layout bar from Settings → Behavior or by right-clicking a custom layout in the Layout Overlay.
- The custom layout editor now snaps zone edges to neighboring zones, screen edges, and 1/2, 1/3, and 1/4 guides (hold Option to place freely), lets you split any zone in half vertically or horizontally in one click, and hides the draft box once you place a zone so no extra box stays on screen (use Add Zone or click an empty spot when you want another).
- Faster, smoother window arrangements, swaps, and mode switches, with less visual flicker.
- Faster and more reliable moving of windows between desktops from the Desktops Bar or by shortcut.

### Fixes
- Changing Window Gap or Screen Edge Gap in Settings now updates snapped windows in Drag to Snap right away, and updates every connected display.
- Removed the duplicate 2+1+2 layout from the layout list. Any desktop, workspace, shortcut, or setting that used it now opens Center + Split Sides automatically.
- Switching from Auto-tiling to Manual mode now keeps your windows in place instead of reshuffling them.
- Background apps sitting idle on another desktop (such as WhatsApp) now move cleanly when dragged in the Desktops Bar.
- Switching back to an Auto-tiling desktop no longer reshuffles or swaps windows while an idle app (such as Maps) is waking up.
- Windows moved or restored onto a Manual desktop now fill empty slots first, keep a matching slot when all slots are full, and no longer steal focus to background apps.

---

## Version 6.2

### New
- Redesigned first-launch setup in the Window Flow look, with an Arrange Now preview (and one-click Put Back) and a short two-part mouse tour covering your chosen mode, the Desktops Bar, and Window Flow.
- A circular Window Flow button now sits on the left of the Desktops Bar (and Open Window Flow is available in the menu), so you can open Window Flow in one click even without a shortcut.
- Pause Rapto / Resume Rapto in the menu bar and Desktops Bar menu lets you suspend window management temporarily without losing your layouts.

### Improvements
- New installations automatically adapt window limits, single-window layouts, and layout menus to your display (tucking ultrawide layouts into an Ultrawide submenu on laptops and standard monitors), while keeping existing setups unchanged.
- New installations now show a redesigned grid icon in the menu bar by default, and MacBooks with a notch briefly point up to the hidden Desktops Bar until you reveal it.
- Short contextual tips now appear when they are useful — such as when Auto-tiling returns a window to its slot, when you add a second desktop, or when many windows are open — and step aside once you use the feature.
- Clearer descriptions for Manual mode explain fixed slots, automatic window grouping, and switching with the group indicator.

### Fixes: Manual and groups
- A window dropped onto another window now lands in that window's slot, even when the other window doesn't fill its slot.

### Fixes: Desktops and workspaces
- Moving a window to another desktop from the Desktops Bar now works for Orca, Yab and other apps where the usual spot in the title bar doesn't drag the window.

### Fixes: Shortcuts and Settings
- Apps that run Windows software through Wine, such as MetaTrader 5, can now be added to Ignored Apps and appear under Add Running App.
- Choosing Drag to Snap, Manual, or Auto-tiling during onboarding or from Settings → Guide now activates right away on a new setup without switching modes back and forth.

---

## Version 6.1

### New
- Window Flow: press ⌃⌥S to see every window of this display, from all its desktops, as a strip of live previews. Scroll or use the arrow keys, press Return or click to open a window, Esc to go back. Windows you use most come first. Press B to change the backdrop. You can change the shortcut in Settings → Shortcuts.
- Window Flow works without Screen Recording too: it then shows app icons and window titles instead of previews.

### Fixes: Shortcuts and Settings
- Resize shortcuts now move the border between windows: the windows next to it follow, nothing overlaps and nothing goes past the edge of the screen. A window at the right or bottom edge of the screen resizes from its other side.

---

## Version 6.0

### New
- Rapto is now open source. The code is on GitHub at github.com/LevkaDev/Rapto, and contributions are welcome.
- Found a bug? Report it from Settings → About, on GitHub or by email. Only your versions and display setup are filled in, and nothing is sent until you send it.

### Improvements
- 

### Fixes: Manual and groups
- Swapping windows in Manual mode now always lands both windows exactly in their slots.

### Fixes: Desktops and workspaces
- Windows on other desktops are no longer resized or pulled into the current layout when you switch desktops.

---

## Version 5.78

### New
- A new Guide tab in Settings walks you through picking a mode, setting up your apps, and learning Rapto's gestures and shortcuts.
- Right-click any app icon in the Desktops Bar (or use Quick Actions in the menu bar icon) to ignore that app or pause Rapto's shortcuts in it right away.
- While you drag a window or an app in the Desktops Bar, the highlight tells you what will happen when you let go and which key changes it.
- Short tips explain window groups, Focus Mode, slot snap-back, and choosing a layout the first few times you meet them. Turn them off anytime in Settings, or show them again.
- Press Command+F in Settings to search across every tab.
- Appearance now shows a live preview of window gaps and borders as you change them.

### Improvements
- Settings now group window behavior into a dedicated Behavior tab, and keep Ignored Apps and Passthrough Apps together under Apps.
- The custom layout editor now explains what is still needed to save, clarifies zone fill order, and can fill zones directly from your open windows.
- Pressing or releasing Control, Shift, or Option while holding a window updates the preview right away, without moving the mouse.
- Rapto now warns you right in Settings and the menu bar when Accessibility is turned off, and explains why the overlay does not open on an Auto-tiling desktop.
- New setups start with a small gap between windows and screen edges so adjacent windows are easier to tell apart. Your current gaps do not change.

---

## Version 5.77

### Improvements
- When an app stops responding, Rapto no longer freezes with it. It tells you which app it is and dims its icon in the group indicator and the Desktops Bar until the app is back.

### Fixes: Desktops and workspaces
- Dragging an app to another desktop in the Desktops Bar now also moves Antigravity and other apps that draw their own title bar.
- A window moved to a Manual desktop for the first time takes an empty slot when there is one, instead of joining the window that sits where it came from.

### Fixes: Shortcuts and Settings
- The group cycling shortcut (Control+Tab) no longer stops working after you use one of your Passthrough Apps or record a shortcut.
- A shortcut you clear in Settings is released right away and stays cleared after a restart.
- Clearing one direction of Swap or Move no longer turns off the other three.
- Control+Option+1 to 9 (Option+Shift+1 to 9 in Vim Style) can be assigned again.
- Deleting a layout frees its shortcut.
- Swap, Move and Resize shortcuts act on the right window when two windows of one app sit side by side.
- Pressing a Resize shortcut several times keeps resizing the window.

---

## Version 5.76

### New
- Rapto is now in the Raycast Store. Switch to any window on any desktop, apply a layout, change the mode or open a workspace right from Raycast.

### Improvements
- "Save Layout Snapshot" is now called "Create Layout from Windows" and is also in the Desktops Bar menu.
- The overlay now opens in None and Drag to Snap too. Picking a layout there switches the display to Manual.
- The overlay shows the windows of its own display first, and windows from your other displays below them.
- The overlay has a close button, so you can close it with the mouse as well as with Esc.
- Dragging a window to another display works the same way in every mode: drop it to move it there, or hold the swap key to swap it with the window under the cursor.

### Fixes: Multiple displays
- On a second display, windows you swap, move to another slot or resize stay where you put them.
- In Manual mode, a window you drag off its place on a second display goes back into its slot.
- On a second display, dragging a window no longer offers to swap it with a window from its own group.
- Big windows dropped on another display no longer stay stuck in their old place.
- Changing the space between windows keeps every display's windows in their own places.
- A template hotkey arranges only the windows of the display you are working on.
- A layout you pick in the overlay stays with the display you are working on.
- On a second display, "Create Layout from Windows" saves the windows where they really are.
- Drawing a custom grid or a focus zone on a second display lines up with the screen.
- When you connect a display again, its modes and layouts no longer go to another display.
- Settings mark your main display as "Primary display", not the one you clicked last.

### Fixes: Auto-tiling
- A window dragged to an Auto-tiling display gets its own place there instead of being stacked with another window, and the display it came from rearranges its windows.
- A window dragged to an Auto-tiling display while you switch desktops now joins the tiling.
- Auto-tiling on a second display keeps your window order when you switch modes.
- Auto-tiling keeps working after you unplug a display.

### Fixes: Manual and groups
- A minimized window stays in its group and comes back to it.
- When all windows of a slot are minimized, a window from another group fills it.
- Clicking a window in a group of one app brings up exactly that window.
- The cursor goes back to normal if a group badge disappears while you drag it.

### Fixes: Layouts and overlay
- Resizing a zone in the grid editor stops at the edge of the screen.
- Window groups in the layout overlay show up in a row under the zone preview.
- After you close the layout overlay, the Esc key works normally again everywhere in Rapto.
- In Drag to Snap, the panel of layouts keeps appearing on every desktop after you leave a full screen app. The same goes for the window switcher and the highlight you see when swapping windows.

### Fixes: Desktops and workspaces
- The Settings window stays with you when you switch desktops.
- Switching desktops twice in a row no longer mixes windows from both desktops.
- Mission Control closes if adding a desktop takes too long.
- Closing a workspace after you restart your Mac closes only that workspace's windows.

### Fixes: Shortcuts and Settings
- Rapto shortcuts stay off in apps you set to pass keys through, also right after Rapto starts.
- While you record a new shortcut, Rapto shortcuts stay off, so the keys you press don't run anything.
- When a shortcut is taken by another Rapto action, Settings tell you which one.
- Only one shortcut field records at a time.
- "Reset to Defaults" in Shortcuts brings back your shortcut style.
- Settings open normally after importing a settings file with an unusual window count.

### Fixes: Other
- Windows with the same name, like two terminals, no longer get mixed up.
- The highlight border stays on your window when you close another window of the same app.
- Option + double-click on a window of another app no longer hides the app you were in.

---

## Version 5.75

### Fixes
- Your layout and group indicators come back when you turn a monitor off and on, or plug it back in.
- In Drag to Snap, the blue highlight that shows where a window will land appears on every desktop.

---

## Version 5.74

### Improvements
- Smoother window resizing: neighbouring windows follow along as you drag, and the layout stays steady.
- The active window border now hides while you resize a window and comes back when you let go.

---

## Version 5.73

### Improvements
- In Auto Tiling, when a new window switches to a layout with one large slot, like one large and two small, or a large center among four, the new window takes the large slot.

### Fixes
- A window no longer shows a group badge when a small window of the same app, like a browser's new tab bar, opens over it.
- The active window border no longer stays on screen after you close a window or quit some browsers, like Dia.
- Settings windows of apps like Gemini no longer take a slot and rearrange your windows in Auto Tiling.

---

## Version 5.72

### New
- In Drag to Snap without a chosen layout, a panel with small layouts appears at the top of the screen as soon as you start dragging a window. Drop the window on any part of a layout to put it there. Screen edges work as before; hold Option to move the window freely.

### Improvements
- Focus mode is now Option + double-click and floating is Option + Command + double-click, so they no longer clash with Shift-click and Control-click in your apps. If you picked your own keys in Settings, they stay.
- Clearer choices for when the desktops bar shows: Always On, Auto-Hide (hidden on every screen until you point at the menu bar) and Notched Screens (hidden only on screens with a notch).
- In Auto Tiling, when you float a window, the other windows fill its space right away. When it comes back and no other window was opened or closed meanwhile, every window returns to where it was.
- In Auto Tiling, opening or closing a window ends focus mode and puts the focused window back in its spot. Switching desktops and coming back keeps everything as you left it.

### Fixes
- In Auto Tiling, a floating window no longer resets the window sizes you set when you come back to a desktop.
- In Auto Tiling, a window you double-click into focus mode stays there instead of going straight back to its spot.
- A floating window is no longer pulled into the layout when you come back to a desktop.

---

## Version 5.71

### New
- When you choose Auto Tiling during setup, you pick how many windows to keep on screen, with a recommendation for your display.

### Improvements
- Auto Tiling has been reworked: it's faster and more stable. Windows keep their place, take their spot right away and no longer jump around.
- Rapto now also lets you know when Stage Manager is on, and helps you turn it off.
- You can turn Go With Moved Window on or off even when the desktop bar is hidden. It also works for the shortcuts that send a window to another desktop.

### Fixes
- A window you drag and let go always goes back to its slot, even right after swapping windows.

---

## Version 5.70

### New
- Send the active window to another desktop from the keyboard: to the next or previous one, or straight to desktop 1–9. See the keys in Settings → Shortcuts → Move Window to Desktop.
- Save all your settings, shortcuts, layouts and workspaces to a file and load them back, on this Mac or another one. Find Export and Import in Settings → General → Settings File.

### Improvements
- The window switcher shows each window's own title, so windows of the same app are easy to tell apart.

---

## Version 5.69

### New
- Settings have a new look, with a light and a dark theme. Choose one in Settings → Appearance, or let it follow your Mac.
- The desktop bar comes in three styles: Dark, Glass and Plain. Glass and Plain go light or dark with the menu bar. Choose one in Settings → Appearance.

### Improvements
- App icons and numbers in the desktop bar are now as large as the icons in your menu bar.

---

## Version 5.68

### New
- Rapto now warns you when a Mac setting gets in its way, and helps you turn it off.

---

## Version 5.67

### Improvements
- The current desktop in the desktop bar is outlined in the color you chose for the active window border.

### Fixes
- An app that updates or opens while your Mac is locked goes into its slot once you unlock.
- A new document opened from an app's Open window goes into its slot right away.
- Safari's Settings window and other windows that can't be resized no longer go into slots.
- Dragging a tab out of Firefox no longer squeezes your slots.
- A window that opens while its app is still starting goes into its slot instead of staying where it appeared.

---

## Version 5.66

### New
- You can hide standard layouts you don't use: point at one in the layout picker and click Hide. Hidden layouts wait at the end of the picker, where Unhide brings them back.

### Improvements
- You can go back and resize a zone while drawing a layout.

### Fixes
- Layouts follow a change of screen resolution: windows in Manual and Drag to Snap move to their places on the new size by themselves.

---

## Version 5.65

### Improvements
- Rapto stays light and quick, even when another app hangs.
- Changing one shortcut no longer resets your other shortcuts.
- You can now turn off any shortcut you don't need.
- Windows keep their order in slots after a restart.
- General stability improvements and fixes.

### Fixes
- Group/Ungroup Windows works again, and a second press puts windows back where they were. In the Vim Style preset it is now Option-Shift-G.
- Focus mode settings are remembered after a restart.
- Shortcuts stay off in apps where you turned them off.
- Windows shown on all desktops, like Finder, fit their slot on every desktop.
- The group indicator no longer disappears after switching desktops.
- Browser tabs titled Settings or About are arranged like other windows.
- Desktop numbers match Mission Control with several displays.
- System Settings stays out of the layout in any language.
- Claude and similar apps can be moved to another desktop from the desktop bar. For apps shown on all desktops, Rapto explains how to change that.

---

## Version 5.64

### New
- Groups in Drag to Snap: drop a window into a zone where another window already is, and they become a group with an indicator, just like in Manual mode. Resize one window of the group and the others follow.
- Drag to Snap has its own layout on each desktop. Choose a layout, and a dragged window snaps into the zone under the pointer, as in Manual mode. Without a layout, the usual halves, quarters and thirds are used.
- In Drag to Snap, hold ⌥ while dragging to move a window freely without snapping.

### Improvements
- Switching a desktop from Auto-tiling back to Manual brings back your windows exactly as you arranged them. Windows you opened in the meantime join the slot they are in.
- In Manual mode each layout remembers how you arranged your windows: switch to another layout and back, and everything is where you left it.
- Resizing a window in Manual mode resizes all the windows next to it as you drag, keeps the spacing between windows, including the spacing drawn in your own layouts, and stops where a window can't get any smaller.

---

## Version 5.63

### Improvements
- A window in focus mode stays in place: dragging it no longer moves it into another slot or resizes its neighbours.
- Focus mode works on each display and each desktop on its own: you can have a window in focus on every display.

### Fixes
- Group indicators come back after you close a floating window or a window in focus mode.
- Group indicators come back when you float a window in focus mode and then return it to its slot.
- A floating window or a window in focus mode that you minimize or put in full screen goes back to its slot when it returns, and group indicators show up right away.
- A window can no longer be floating and in focus mode at the same time.
- A floating window opened by double-click goes back exactly to its place.
- Double-clicking a video player with the floating or focus key no longer sends the video to full screen.

---

## Version 5.62

### Improvements
- The welcome tour has been reworked and improved.

### Fixes
- Moving a Vivaldi window to another desktop from the desktops bar now works.

---

## Version 5.61

### New
- Apps in full screen now show up in the desktops bar next to your desktops. Click one to go to it.

### Improvements
- The window list shows windows in full screen too, marked "Full Screen".

### Fixes
- Clicking a desktop in the desktops bar takes you to the right desktop when an app is in full screen, and works from a full screen app too.

---

## Version 5.60

### New
- Rapto is ready for Raycast: the Rapto extension is coming to the Raycast Store soon. With it you can switch to any window on any desktop, apply a layout, change the mode or open a workspace right from Raycast.

### Improvements
- A workspace opens on an empty desktop if you have one, instead of adding a new desktop. You can still choose to open it in a new desktop.

### Fixes
- When you open a workspace in a new desktop, its apps no longer get left behind on the old one.

---

## Version 5.59

### New
- Drag to Snap: hold ⌥ while dragging a window to see the zones of your layout and drop the window into any of them. Choose the layout for each desktop in the desktops bar menu.
- Drag to Snap: drag a window to the bottom edge to put it in the left, center or right third of the screen.
- Drag to Snap: drag a snapped window away and it gets back its previous size.

### Improvements
- Drag to Snap: the preview shows up right away when you bring a window to the edge, and no longer pops up while you just move a window around.
- Drag to Snap: the preview grows out of the window and moves smoothly between zones.

### Fixes
- Drag to Snap now works when you drag a window that isn't active.
- Resizing a window by its edge no longer snaps it to half of the screen.
- Windows snap into place right away, without jumping or stopping short.

---

## Version 5.58

### Fixes
- Windows no longer get mixed up between slots when you open an app that is on another desktop, for example from the Dock or with ⌘Tab.
- A new window of an app that already has a slot now opens in that slot, instead of jumping into another one.
---

## Version 5.57

### Fixes
- After restarting your Mac, your desktops keep their mode and layout.
- You can now drag Zen windows to another desktop in the desktops bar.
- App icons in the desktops bar, like Arc's, no longer turn into a dark square.

---

## Version 5.56

### Fixes
- Switching to another user on your Mac and back no longer mixes up your windows. Rapto now waits until you return and keeps every window in its place.
- Restarting Rapto no longer moves windows between slots. Each window stays in the slot where it already is.

---

## Version 5.55

### New
- Workspaces: arrange the apps you use for a task, then right-click the desktop in the desktops bar and choose Workspaces → Save as Workspace…. Open it later on any desktop, or in a new one, and Rapto opens the apps that are closed and puts every window back in its place, on every display. Workspaces can be renamed and deleted from the same menu, or in Settings → Workspaces. If a desktop already has other windows, Rapto asks whether to open the workspace in a new desktop, so two workspaces don't get mixed up. With several displays it asks for each display on its own. Close Workspace closes all of its windows at once, so you can quickly move on to the next one. If a workspace was saved with a display that isn't connected now, Rapto asks whether to open those apps on the display you have or to leave them out.
- What's New in Settings shows what was added, improved and fixed in each version. It opens on its own after Rapto updates.

### Improvements
- When a new version comes out while Rapto is running, you get a notification, and the Rapto menu shows "Install Rapto…". Before, the update window could open hidden behind other windows.
- Rapto no longer installs updates silently. It always asks first, so you see what's new before you update.

### Fixes
- The desktops bar now shows every app on a desktop. Before, it showed only six and hid the rest.

---

## Version 5.54

### New
- Window Switcher: press ⌃⌥W and type the first letters of an app or window name to jump to any open window, on any desktop or display. Use the arrow keys and Return, or ⌘1–⌘9, to pick one. You can change the shortcut in Settings → Shortcuts.

### Fixes
- Recording a shortcut in Settings now works with any key, including F1–F12, keypad keys and Option combinations, and with any keyboard layout.

---

## Version 5.53

### Improvements
- Click an app icon in a group badge to switch straight to that window. Icons stay in place instead of shuffling around.
- Scrolling over a group badge now follows your scroll direction: up switches to the window on the left, down to the one on the right.
- Group badge in the way? Drag it aside to reach the buttons under it. It slides back on its own a couple of seconds after you move the pointer away.
- Further performance improvements.

---

## Version 5.52

### Fixes
- Minor bug fixes and improvements.

---

## Version 5.51

### Fixes
- Closing a desktop in Mission Control no longer shrinks your layout. Group badges stay in the corner of their slot instead of moving to the middle or disappearing.
- The active window border and group badges no longer hang over Mission Control or stay behind in the wrong place after you leave it.

---

## Version 5.50

### Fixes
- A window set to appear on all desktops now shows in the desktops bar only on the desktop you're on, not on every desktop.
- When you minimize a window to the Dock, its border disappears right away instead of lingering for a couple of seconds.
- When you bring a minimized window back, its border shows up again right away, without switching to another window first.

---

## Version 5.49

### New
- 

### Improvements
- Rapto is much lighter on your Mac while you move the mouse, select text or drag windows.

### Fixes
- The active window border now fits snugly around rounded window corners, with no gaps.

---

## Version 5.48

### New
- 

### Improvements
- Getting ready for macOS 27: the + button in the desktops bar and the check marks in the Rapto menu now follow the changes in macOS 27.

### Fixes
- The desktops bar no longer stays on screen over full-screen apps and videos. It now hides with the menu bar and slides down with it when you move the pointer to the top edge.

---

## Version 5.47

### New
- A bar in the menu bar lists your desktops and the apps open on each one. Click a number to switch to that desktop instantly, with no slide, or an app icon to open that app. Turn it off in Settings → General → Menu Bar.
- Right-click a desktop in the bar to set its mode and layout, open the overlay, restore the layout, or open Settings.
- On a MacBook with a notch, the desktops bar stays out of the way: point at the notch and it drops down below it. It also shows for a moment when you switch desktops. Choose Always, On Hover or Automatic in Settings → General → Menu Bar.
- A "+" button at the end of the bar adds a desktop. Drop an app icon on it to move that app's window to a new desktop.
- Drag an app icon in the bar onto another desktop to move that app's window there. You stay on the desktop you were on. Hold Option when you let go to go to that desktop with the window. To make going along the default, turn on "Go With Moved Window" in Settings → General → Menu Bar. Option then keeps you where you are. On a Manual desktop the window snaps into its old slot, or into a free one.

### Improvements
- While the desktops bar is on, the Rapto menu bar icon is hidden, since the bar has the same controls. You can bring the icon back in Settings → General → Menu Bar. It always comes back when the desktops bar is off.

### Fixes
- The desktops bar lists only open windows, not ones minimized to the Dock. Clicking a number switches to that desktop. Clicking an app icon opens that app there. Windows stay on their own desktop.

---

## Version 5.46

### New
- Rapto is now free. No trial, license key, or purchase is required

### Improvements
- 

### Fixes
- 

---

## Version 5.45

### New
- 

### Improvements
- 

### Fixes
- Fixed Restore Layout so it can recover mixed-up Manual layouts and put windows back into the correct slots more reliably

---

## Version 5.44

### New
- 

### Improvements
- 

### Fixes
- Fixed phantom group indicators remaining on slots where no windows exist
- Fixed group indicators incorrectly appearing on adjacent slots or other monitors

---

## Version 5.43

### Fixes
- Fixed new windows not filling empty slots in Manual mode — they opened at their old position instead

---

## Version 5.42

### Fixes
- Fixed group indicator showing closed or non-existent apps in slots where they never were

---

## Version 5.41

### New
- 

### Improvements
- 

### Fixes
- Fixed group indicator staying visible on empty slots when windows were moved to another slot or monitor

---

## Version 5.40

### New
- 

### Improvements
- 

### Fixes
- Fixed Manual layouts getting replaced by the single-window auto layout after switching Desktops

---

## Version 5.39

### New
- 

### Improvements
- 

### Fixes
- Fixed terminal windows with identical titles not tiling correctly in Manual mode

---

## Version 5.38

### New
- 

### Improvements
- 

### Fixes
- Fixed accidental window swaps triggering when you only click or select text

---

## Version 5.37

### New
- 

### Improvements
- 

### Fixes
- Fixed group indicators occasionally staying on screen after switching Spaces

---

## Version 5.35

### New
- Added "Launch at Login" option in General Settings to start Rapto automatically when you log in

### Improvements
- Improved app search in Settings: search field now auto-focuses, supports keyboard navigation (arrow keys), and shows selected result
- Added visual feedback when searching for apps to add to ignored or passthrough lists

### Fixes
- 

---

## Version 5.34

### New
- 

### Improvements
- Improved layout stability after switching Spaces or monitors

### Fixes
- Fixed snap indicator not appearing reliably in Drag-to-Snap mode
- Fixed double-tap floating activation not working correctly on multi-monitor setups
- Fixed layouts becoming unstable after long periods working on a different Space or monitor

---

## Version 5.33

### New
- 

### Improvements
- 

### Fixes
- Fixed layout selection not working in Manual mode after switching from Auto-tiling with no windows

---

## Version 5.31

### New
- New "Follow App to Monitor" setting: when enabled, new windows appear on the same monitor as existing app windows (enabled by default)

### Improvements
- 

### Fixes
- Fixed tiling mode not working when selected on empty screen — new windows are now properly tiled
- Fixed "Follow App to Monitor" placing windows at wrong position on secondary monitors
- Window resize no longer triggers the move-to-slot indicator (only actual window dragging does)
- Fixed duplicate Focus Mode hotkey registration causing "ghost" shortcut that couldn't be changed
- Fixed rare issue where windows from different apps could be incorrectly grouped together
- Fixed source monitor not re-tiling after moving a window to another monitor
- Fixed confusing "Focus Window" label in settings — now correctly shows "Toggle Focus Mode"
- Fixed critical bug where holding Ctrl during window swap could accidentally trigger floating mode

---

## Version 5.30

### Fixes
- Windows that appear while you're on another desktop are now properly detected and assigned to empty slots when you return
- Fixed issue where the same window could appear in multiple slot indicators after switching Spaces

---

## Version 5.29

### Improvements
- All keyboard shortcuts from both presets (Rapto and Vim Style) now register correctly
- Added Focus Slots 1-9 shortcuts to quickly focus windows in specific grid positions
- Added Restore Layout shortcut to settings for customization
- All shortcuts can now be customized in Settings to avoid conflicts with other apps

### Fixes
- Fixed duplicate Focus Mode entry in hotkey settings
- Fixed Vim Style preset shortcuts not using HJKL keys as expected

---

## Version 5.28

### Fixes
- Fixed windows being accidentally moved when drawing custom focus zones in the overlay

---

## Version 5.27

### Improvements
- Auto-tiling now preserves your custom window sizes when switching between Spaces
- Manually resized windows stay at their adjusted size until you add or remove windows

### Fixes
- Fixed "Snap Back" toggle in Manual mode not being respected in some scenarios
- Snap Back is now automatically enabled and hidden in settings when using multiple monitors (required for cross-screen window detection)

---

## Version 5.26

### New
- 

### Improvements
- 

### Fixes
- 

---

## Version 5.25

### Fixes
- Fixed Auto-tiling not working with Terminal.app and iTerm2 in release builds
- Fixed windows not positioning correctly when multiple windows of the same app have identical titles
- Improved window matching reliability for terminal applications

---

## Version 5.20

### Fixes
- Fixed window highlight not updating when switching between windows of the same application
- Fixed group indicators sometimes showing closed windows in Auto-tiling mode
- Fixed snap-back potentially positioning windows to wrong slots after rapid window changes
- Fixed window resize instability with multiple windows from same app (e.g., iTerm2) in Auto-tiling mode

### Improvements
- Stability improvements

---

## Version 5.19

### Fixes
- Fixed Auto-tiling mode instability — windows no longer jump back unexpectedly after swaps
- Fixed keyboard swap not working in Auto-tiling mode
- Improved window position tracking — prevents repeated snap-back attempts

---

## Version 5.18

### New
- **Group/Ungroup hotkey (Ctrl+Shift+G)** — manually group or ungroup windows of the same app
- **Move window hotkey (Opt+Shift+Arrows)** — move window to adjacent slot without swapping
- **Drag to move window** — drag window to another slot with Shift held (or without, if configured)
- Toggle Group Indicators hotkey (Ctrl+Opt+I) — hide/show group badges when they obstruct UI
- Group indicator position setting — choose left or right corner in Settings

### Improvements
- **Smart window distribution** — windows are now distributed evenly across slots regardless of app
- **Manual mode improved** — windows of the same app no longer auto-group (easier multi-Finder workflows)
- Two Finder/Terminal windows now appear side by side (easier for copy/paste workflows)
- Drag to Snap: larger activation zones at screen edges — easier to snap windows
- Added bottom half snap zone when dragging windows to the bottom edge
- Redesigned custom layout creator — modern look with animations, gradients, and visual feedback

### Fixes
- Fixed Auto-tiling not distributing windows when opening multiple windows of the same app
- Fixed Auto-tiling not resizing windows properly when closing them — remaining windows now redistribute evenly
- Fixed group indicator showing total window count instead of windows in that specific slot
- Fixed window positioning failures during redistribution after closing windows
- Fixed last remaining window going to side panel instead of center when closing other windows
- Fixed windows disappearing from management after connecting/disconnecting monitors
- Improved stability when displays are rapidly connected or disconnected
- Fixed swapping window from a group moving the entire group instead of just that window
- Fixed windows staying misaligned after being dragged and returned to their slot
- Fixed group indicator not updating after window redistribution (still showed old count)
- Fixed drag-to-move sometimes failing to resize window after moving it to another slot
- Fixed dragging one window from a group incorrectly moving the entire group
- Fixed windows not resizing after snap-back or swap operations
- Fixed drag-and-drop of windows failing when window titles are empty (common in Cursor/Electron apps)
- Fixed inability to drag windows to empty slots — now you can move windows to any unoccupied slot
- Fixed drag swap not working between windows of the same app (e.g., two Cursor windows)
- Fixed keyboard swap (Ctrl+Arrows) not working correctly with multiple windows of the same app
- Fixed window highlight sometimes jumping to wrong window when switching between windows of the same app
- Fixed keyboard swap requiring double-press to work between windows of the same app
- Fixed windows sometimes appearing in multiple slots after rapid swaps (layout corruption)

---

## Version 5.12

### Fixes
- Minor bug fixes

---

## Version 5.11.2

### Fixes
- Fixed Screen Recording permission prompt reappearing after user declined
- Window previews now correctly show app icons without Screen Recording permission

---

## Version 5.11.1

### Improvements
- Improved diagnostic logging for debugging window preview issues

---

## Version 5.11

### Improvements
- Improved first launch experience
- System permission dialogs now display correctly

### Fixes
- Windows now always appear when selecting a layout
- Fixed permission prompts reappearing

---

## Version 5.8

### Fixes
- Fixed Auto-tiling with some applications (Xcode, VS Code)

---

## Version 5.7

### Improvements
- Improved stability with multiple monitors

---
