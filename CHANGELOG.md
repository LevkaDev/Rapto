# Changelog

Technical changes to Rapto, for developers. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). What changed for users is in
[RELEASE_NOTES.md](RELEASE_NOTES.md) and on [rapto.app/changelog](https://rapto.app/changelog).

This file starts with 5.77. Releases 5.77 and 5.78 came out of the closed repository; 6.0 is
the first open-source release. Earlier releases, 2.0 to 5.76, are described on
[rapto.app/changelog](https://rapto.app/changelog).

## [Unreleased]

### Changed
- Name the TOML settings file next to the JSON backup in the Command Line Tool caption in Settings.

### Fixed
- Show inline code and bold text in What's New, and inline code in the update window, instead of the Markdown marks. Escape HTML in the update window notes so that placeholders such as `<number>` stay visible.
- Keep the settings of every test in the temporary folder, so test runs leave no empty files in `~/Library/Preferences`.

## [6.13] - 2026-12-22

### Added
- Add an optional `~/.config/rapto/config.toml` that mirrors 113 settings in both directions. The stored preferences stay the source of truth, an invalid file is rejected as a whole, and edits by the app keep comments and formatting.
- Add `rapto config init`, `status`, `list`, `get`, `set` and `reset` for the settings file and for single settings, with or without a file.
- Keep TOML export, preview and apply on the matching app's socket, with no automatic fallback to another running copy.
- Add `rapto config apply <path>` for full or partial TOML profiles, including 12 directional shortcuts, with verified JSON backups, conflict checks and best-effort rollback on failure.
- Add `rapto config validate <path>` and `rapto config apply <path> --dry-run` for local TOML validation and read-only previews with local overrides and shortcut conflict checks.
- Add `rapto config dump [path]` for deterministic, read-only TOML export of portable settings and directional shortcuts.
- Add `--strict` to `mode` and `layout` with session, display and desktop checks, exact layout IDs and optional JSON results.
- Add `rapto snapshot --json` with optional `--display <id>` to read current desktop layouts, slots, window groups and gaps in one versioned response, including while paused.

### Changed
- Keep Window Flow unassigned when a shortcut edit frees its default key in an older Custom preset. Users can reassign it in Settings or reset the preset.

### Fixed
- Move and swap the focused window by window ID when a slot groups several windows of the same app, instead of the first one in the slot.
- Require active drag movement and pointer coordinates within the Desktops Bar bounds before committing an icon drag, and clear active icon drags when the current desktop changes.
- Preserve resized Manual dividers when restoring settings or changing window and screen edge gaps.
- Preserve keyboard focus by window ID when Auto Tiling rearranges multiple windows of the same app.
- Pause Auto Tiling checks, snap-back and Manual integration while macOS shows the desktop, so windows pushed aside are not taken for windows moved to another display.
- Leave duplicate directional shortcuts inactive without rewriting saved or imported presets. Mark every conflicting action in Settings.
- Show failed directional shortcut registrations in Settings, name the conflicting Rapto action or layout when known and retry only the affected shortcut.
- Detect a directional shortcut that another process has registered exclusively at launch, on resume and on Try Again. Carbon accepts a shared registration for such a key and refuses only a second exclusive one, so probe with an exclusive registration first and release it before registering the shared one.
- Release old bindings before reusing them for a different action when switching shortcut styles.
- Keep a custom layout with an assigned shortcut until the editor can safely remove both.
- Roll back partial shortcut edits and keep the previous bindings in use until restart if Settings cannot verify a save.
- Prevent pending shortcut edits from overwriting a JSON import before Rapto restarts.
- Prevent overlapping JSON imports, block settings file operations while awaiting restart and number same-second backups without replacing existing files.
- Preserve Auto Tiling slots when a window fills its display before macOS reports the full-screen desktop.
- Apply Follow App to Monitor in Auto Tiling only to windows that were not on screen at the previous check, so a window moved to another display is not sent back.
- Leave a new window or tab on its display in Auto Tiling when the app already has a window there, as in Manual, and bring minimized windows back to their own display.
- Fill newly available Auto Tiling slots from existing groups after placing new and returning windows.
- Refresh the group indicator after cycling between windows of the same app to pick up delayed changes in window order.
- Share directional slot selection across focus, move and swap. Prefer aligned slots over diagonal candidates and ignore center offsets of one point or less.
- Make the window moved by direction primary in its destination group before saving the layout, matching moves by slot number.
- Use the frontmost visible member for directional and numbered slot focus without changing the group's cycling order.
- Outline the current desktop in the Glass Desktops Bar with the Neumorphic theme, as in every other bar style.

## [6.12] - 2026-12-16

### Changed
- Distinguish no, selected-app and full window control on macOS 27.3 and later in onboarding, Settings and CLI diagnostics. Check individual app access before automatic window management.
- Explain why full window control is needed for desktop switching and tiling across apps. Show the limits of selected-app access in setup, Settings and CLI diagnostics.
- Clarify in setup why macOS mentions photos and browsing history when granting full window control.
- Confirm full access on the welcome screen and hide the completed permission step.
- Identify apps that Auto Tiling cannot control, with a shortcut to System Settings and at most one reminder per app each session.

### Fixed
- Keep Auto Tiling slots intact when a window enters full screen before macOS reports the desktop change.
- Start watching for new windows when a Manual layout is chosen or restored on an empty desktop. Keep saved slot sizes and groups until windows return.
- Release Manual slots when an app exits without sending window close notifications. Preserve the order of other windows in each group.
- Remove closed Manual group members on focus changes and before slot navigation, preserving the order of surviving windows in the saved layout.
- Check full and per-app access for the desktop drag fallback. When event preflight fails, require observed window movement before switching desktops.
- Keep onboarding above ordinary windows without reactivating Rapto after arranging windows. Yield to System Settings and permission dialogs.
- Restore keyboard focus to the same window on the other display after a fallback desktop drag with stay. Respect intervening input and desktop changes.
- Restore the existing Auto Tiling slot after a quick programmatic round trip between displays. Check the live display before automatic placements and retries.
- Keep the saved Auto Tiling layout while a window returns from full screen so adjacent windows keep their positions and sizes.
- On macOS 27.3.x, move windows by temporarily assigning the process to a desktop on one display or two displays with separate Spaces. Check the Dock assignment, desktop lists and sibling windows before and after the move. Keep per-window moves on other configurations.
- Recognize the inactive panels that Path Finder (Setapp) and Orca keep off screen. Verify their identity and position before confirming a direct move.

## [6.11] - 2026-12-14

### Changed
- Explain in the Guide why macOS may reopen windows on a different desktop after an app update or restart.
- Move windows directly between desktops from the Desktops Bar, shortcuts and automation. Verify the destination before following the window and fall back to dragging when the system leaves it on the source desktop.

### Fixed
- Preserve the cycling order of Auto Tiling groups when minimized windows return from the Dock.

## [6.10] - 2026-12-13

### Added
- Run independent Swift tests on pull requests and pushes to main without launching Rapto. The full Xcode suite still compiles in CI.

### Fixed
- Target Dock swipe events at the requested display with separate Spaces. Stop retries if another display switches desktops or the desktop list changes.
- Defer Auto Tiling updates during a second drag and retry a resize when a transferred window stays pinned to a display edge.
- Queue an Auto Tiling refresh for the source display when the destination records a transferred window before the source detects its removal.
- Retry a resize when a neighboring window sticks to a display edge. Use the measured size limit only for the current divider adjustment.
- Track a floating window by window ID and owner PID at minimization so a quick Dock restore retains its original slot.
- Wait for the requested desktop or window move before replying to the CLI. Return an error if the action fails, is cancelled, or leaves the wrong desktop active.
- Center floating windows in their physical display’s visible area and preserve their original return slot.
- Resolve the focused window’s display for commands on shared desktops and keep the layout panel on its opening display through assignment and editing.
- Restore the original position after a desktop move leaves an unchanged window slightly displaced along a display edge.
- Correct small, stable shifts past an outer display edge after a desktop move. Leave windows that overlap a neighboring display in place.
- Resolve the shared macOS "Main" display to the primary screen for the Desktops Bar and desktop navigation. Keep layouts, window moves and Window Flow tied to each physical screen.
- Measure the final frame before resizing neighboring windows, retry oversized windows before learning a minimum, and restore every affected slot when a divider cannot move.
- Retry a stalled resize at the display edge when leaving Focus Mode or snapping a window. A successful snap cancels the previous Focus Mode restore.
- Restore Manual and Auto Tiling groups in saved window order on desktop return. Keep indicator icons and Drag to Snap cycling order stable per desktop.
- Use the same animation-aware move and resize order across window placement paths. Verify slot changes by window ID, retry misplaced drops, and restore both slots after a partial swap without reordering groups.
- Cancel stale Auto Tiling redistributions and retries per display on desktop changes. Keep saved slot proportions when returning before a desktop switch finishes.
- Hardened `CLIInstaller` (`Rapto/Services/CLIInstaller.swift`) and Settings → General → Command Line Tool (`CommandLineToolSettingsSection.swift`) against overwriting or deleting existing files, directories, or foreign symlinks: `CLIInstaller.status()` scans candidate directories in `PATH` order via `lstat`, classifies regular files, directories, and non-Rapto symlinks as `.conflict` (surfaced as a warning in `rapto doctor`), requires explicit `replaceExistingRaptoLink` opt-in to update another verified Rapto symlink, and verifies target identity without pre-deletion in both writable and privileged shell paths.
- Validated imported settings value types and custom layout definitions (`Zone.hasValidRelativeFrame`, `GridTemplate.hasValidZones`) in `SettingsBackup.read(_:)` before applying, added empty-zone guards in `CustomTemplateStorage.loadTemplates()`, `applyTemplateDirectly`, `applyTemplateToScreen`, `placeWindows`, `selectTemplate`, and `applyLayout`, and distinguished missing vs unreadable/corrupted `custom_templates.json` in `SettingsBackup.export` so safety backups before UI or CLI import fail cleanly instead of silently writing `"[]"`.
- Verify Manual gap changes against the requested slot edges. Retry a missed shrink before recording a minimum size for each axis.
- Blocked live Accessibility window mutations in `AccessibilityService` (`allowsWindowControl`) while running under `XCTest` so unit tests can never move, resize, raise, minimize, or close windows on the user's desktop alongside a running Rapto instance.
- Use the frontmost resize handle in a group and follow the member whose size actually changes, including on mouse up. Preserve the group's cycling order.
- Extracted `OnboardingFlow` (`Rapto/Views/Onboarding/OnboardingView.swift`) to keep `.macTiling` in the step list while active after the last conflicting macOS switch is turned off (scoping `MacTilingStepView` and `MacTilingDemo` to mode-relevant options), track `arrangedMode` / `undoneMode` across Back, mode switches, Undo, multi-display Done, and Short Tour launches, and record `preArrangeHadActiveService` in `AppState` / `AppState+Onboarding.swift` so `undoFirstRunArrange()` preserves an already-active user mode while still disarming temporary onboarding layouts.
- Prevented `Close Workspace` (`Rapto/Services/Workspaces.swift`) from substituting unrelated windows of the same app when a workspace has recorded session window IDs (distinguishing `nil` from an empty `Set`, recording IDs on save/replace, deleting on workspace removal, and retaining IDs for windows that failed to close or stayed open after a save dialog); added a concrete window-picker dialog with resolved titles for legacy/post-restart workspaces without recorded IDs, and reused a single `switcherWindows()` snapshot with PID bundle-ID caching when building `SpaceBarMenu`'s Close Workspace submenu.
- Extracted shared Unix socket client routing and wire types into `Rapto/Services/RaptoControlClient.swift` (compiled into both `Rapto` and `RaptoCLI`) so `rapto` only falls back to a secondary socket on pre-connect errors (never after sending a request) and never falls back to Release when `RAPTO_DEBUG=1` or a Debug build is targeted; aligned client read timeout (`12s`) above `RaptoControlServer` handler timeout (`10s`) and synchronized timeout handling with a locked `ReplySlot` to eliminate the main-thread timeout data race; hardened `RaptoCommandParser.parse(url:)` (`Rapto/Services/RaptoCommand.swift`) to reject invalid/empty `window`/`app`/boolean values, duplicate/unknown query parameters, `app`+`window` conflicts, and `app`/`window` parameters on directional `move`/`swap` URLs.
- Fixed live gap updates in Auto Tiling (`ScreenManager.rescale` with `GapSettings`, `AutoTilingService.slotsGaps` / `reapplyGaps`, `WindowLayoutManager.recalculateFrames(forScreenIDs:)`, and `SnapBackService.reapplyLayout(forScreenIDs:)`) so changing `windowGap` or `screenEdgeGap` updates Auto Tiling slot frames without resetting manually resized proportions on Auto Tiling screens; centralized `maxWindows` clamping (`AutoTilingPreferences.effectiveWindowCount`) inside `AutoTilingService.selectTemplate(for:forScreenID:)` for both window addition and window removal; cleaned deleted custom layout references across `autoTilingPreferences`, `defaultTemplateForNewSpaces`, `selectedTemplate`, and `AutoTilingService` caches (`handleDeletedTemplate`) with built-in per-count fallback on stale preferences.
- Unified desktop transition handling in `SpaceManager` (`syncSpacesResult()` / `applySnapshot(_:notify:)` with sequential re-entrancy draining, `.unavailable` reporting on `nil`/empty snapshots, `parseLiveSpaceSnapshot` with canonical numeric-to-UUID fallback avoiding global `activeSpaceID` substitution on secondary displays, shared-Spaces `authoritativeSpaceID`, and injectable `SpaceSnapshot` provider) so `refresh()`, `catchUpWithDesktopChange()`, and `activeSpaceDidChangeNotification` share a single diff-and-notify path without swallowing Space switches or stranding `previousDisplaySpaceIDs`; delivered `onSpaceChanged` and `onDisplaySpaceChanged` synchronously on `@MainActor` in `AppState+Spaces.swift`; routed Workspace opening (`requestOpenWorkspaceOnDesktop`, `requestOpenWorkspace`, `openWorkspace`, and Desktops Bar menu items) through `WorkspaceOpenCoordinator`, `WorkspaceOpenGuard`, and handle-scoped `SpaceBarController` navigation (`SpaceBarNavigationHandle`, `SpaceBarNavigationTracker`, `cancelDesktopNavigation(_:)`, outcome reporting, and early settled/arrived retry disarming) with per-display preparation locking, pre-switch non-target window baselines, non-substituting per-slot window pinning across polls, shared-Spaces support, and screen- and layout-checked 1.0s post-launch settle retries.
- Cleared stale per-screen `WindowLayoutManager` state on failed Manual desktop restores (`AppState.restoreManualLayoutState` / `restoreLayoutForDisplaySpace`) without disturbing other screens, tracked `LayoutState.spaceID` (`belongsTo(spaceID:)`) across layout set/restore paths, and hardened `WindowLayoutManager.saveLayoutInfo` and `currentManualSnapshot` against cross-space overwrites or falling back to another screen's `state`; restricted startup `AppState.restoreSavedLayout()` (`manualScreensEligibleForSavedRestore`) strictly to inactive Manual screens while excluding floating windows; preserved minimized/hidden windows belonging to the current screen and desktop across Manual slot syncs (`handleWindowClosed`, `tryAutoGroupWindow`, `placeSpaceBarMovedWindows`) via `WindowLayoutManager.retainedManualSlotWindowIDs`, `WindowManager.existingWindowBounds`, and `SpaceManager.windowsNotOnCurrentDesktop`; and scoped Focus Mode suppression in `checkForNewWindows()`, `checkForWindowsNeedingIntegration()`, and `tryAutoGroupWindow()` per screen (`screensShowingFocusMode`).
- Unified Manual overlay window selection and auto-grouping under `OverlayZoneSelection` and `OverlayApplyPlan` (`AppState+Layouts.swift`, `AppState.swift`, `OverlayView.swift`, `WindowGrid.swift`) so `applyLayout()` positions, raises, tracks, and protects every primary and grouped window from `minimizeNonAssignedWindows`; exposed zone badges for grouped thumbnails in `WindowGrid`, supported clicking any grouped or primary window to unselect without duplicates or zone-ID drift, and cleared `overlaySelection` / `pendingGroups` inside `selectTemplate(_:)`.
- Hardened floating window lifecycle and isolation across Manual mode, Workspaces, and background raising (`FloatingWindowService.swift`, `AppState+FocusAndFloating.swift`, `AccessibilityService.swift`, `AppState+Hotkeys.swift`, `AppState+Modes.swift`, `AppState+Layouts.swift`, `AppState+WindowMonitoring.swift`, `AppState+Spaces.swift`, `Workspaces.swift`, `RaptoCommandExecutor.swift`, `AutoTilingService.swift`, `DragSnapService.swift`): extended `FloatingWindowOrigin` with `spaceID` and `templateID`, routed unfloating and `returnPendingWindows()` through `AppState.floatingRestoreTargetScreen` / `floatingRestoreAction` / `restoreFloatingWindow(_:origin:)` so occupied slots, changed templates, switched desktops/modes, or disconnected displays never overwrite another window's slot or pull a window onto another monitor's unrelated desktop; excluded floating and pending-return windows from all automatic Manual, renewal (`canTreatAsRenewedWindow` with `windowExists`), and Workspace candidate/restore paths via shared `AppState.manualCandidateWindows` / `excludingFloatingWindows` and `WorkspaceOpenEnvironment.isWindowFloating` while allowing explicit return (via `unfloatWindowWithoutRestoring`, synced into `AutoTilingService.markWindowKnown`, only after confirmed AX positioning) when picked in the Manual overlay (`OverlayApplyPlan.windowsToUnfloat` / `committing`, sparing unselected floating windows from `minimizeOthers`) or moved via `rapto move slot` (including AX failure reporting in `DragSnapService.snapWindow`); switched background floating raises in `FloatingWindowService.raiseAllFloatingWindows()` to silent `AccessibilityService.raiseWindowSilently(_:)` (`kAXRaiseAction` only, without setting `kAXFrontmostAttribute`) in back-to-front order so keyboard focus stays in the active app.
- Preserve the last completed layout when Pause interrupts a divider drag, even before live resizing starts. Wait for mouse release before realigning the affected display.
- Enforced Pause consistently across window-management entry points, in-flight async operations, services, menus, onboarding/tour actions, GUI Settings Import, and background timers while keeping read-only inspection, Settings changes (deferred until resume), config export, and pause/resume available (`RaptoCommand.isAllowedWhilePaused`, `RaptoCommandExecutor.execute`, `Scripting.swift`, `SettingsBackupPanels.canImportSettings`, `SpaceBarMoveLifecycle`, `DesktopMoveGrabPlanner.safeOutsideReleasePoint` / `canPressGrab`, `SpaceBarController.setPaused(_:)`, `SpaceBarNavigationTracker.cancelAll()`, `WindowMover.cancel()`, `WindowResizeService.desktopsNeedingRealignAfterAbort`, `WindowHighlightService`, `WindowCornerProbe`, `WindowFlowController.dismissIfOpen()`, `WindowSwitcherController`, `DoubleClickGuard.setPaused(_:)`, `FloatingWindowService`, `FocusModeService`, `SnapBackService`, `DragSnapService.applyPendingRescales`, `AutoTilingService`, `FloatingGroupIndicator.swift`, `Workspaces.swift`, `SpaceBarMenu.swift`, `RaptoApp.swift`, and `AppState` extensions): pausing aborts active Desktops Bar moves (blocking all unconfirmed grabs via `canPressGrab` in `press` when no safe outside release point exists, restoring cursor/hotkey state independently of mouse-up, and tracking both `pauseEpoch` and `isLatestMove` so quick follow-up moves never clash with prior delayed callbacks), cancels `WindowMover` before each AX write and before layout snapshotting (preserving `AXEnhancedUserInterface` restoration, skipping live frame capture across repeated Pauses while desktop-scoped resize realignment is pending), saves live Auto Tiling layouts before `AutoTilingService.stop()` clears them, cancels `WindowHighlightService.cornerProbeTask` and checks cancellation before `SCScreenshotManager.captureImage`, increments `AppState.pauseGeneration` across delayed callbacks, preserves `belongsTo(spaceID:)` guards on inspection paths and captures live window positions for Workspaces while paused, and coordinates resume through `AppState.planPauseResume` / `performResumeFromPause` with `isScreenPendingResume` isolation across window monitoring/grouping/gap reapply/indicators, incremental `setupManualModeGroupingObservers(forScreenID:)` + display-scoped `screensAffectedByDesktopCatchUp` / `SpaceManager.hiddenDesktopWindows` in `checkForNewWindows` + single-run global monitoring setup, continuous low-frequency Spaces retry polling, `screenIDsConnectedAtPause` disconnect/reconnect reconciliation via the shared resume path, pre-restore `knownVisibleFrames` and `pendingDragSnapVisibleAreaRescales`, `desktopsActiveAtPause` per-desktop deferred gaps across Auto Tiling (`AutoTilingService.setPendingSavedGaps`), Manual (`pendingManualGapsByDesktop`), and Drag to Snap (`pendingDragSnapGapsByDesktop`), synchronous Focus Mode `pendingReturns` (protected during slot snapshots, deferred on pending displays during `stop()`, cleared in `forgetWindow`, and retained on AX failure) + `updateSlotFrame` across resolution/gap changes, global `excludedPendingReturnScreenIDs` wiring for Floating/Focus pending returns, and per-desktop Manual-only one-shot `deferredIgnoredBundleIDsForSavedDesktops` / `handledDeferredIgnoredByDesktop` group promotion.
- Fixed bidirectional window group cycling across Manual, Auto Tiling, and Drag to Snap (`WindowLayoutManager.cycleWindowsSkippingMinimized`, `AppState+Hotkeys.swift`, `DragSnapService.nextWindowInSnapGroup`, `AccessibilityService.raiseWindowByZOrder` / `selectAXWindowIndexForZOrder`): rotated visible windows circularly in both `.forward` and `.backward` directions while preserving minimized windows and rapid-press continuity (`pendingSlotCycles`), replaced hardcoded `.backward` and `raiseNonFrontmostWindowAtPosition(..., skipCount: 1)` calls with direction-aware cycling and exact `_AXUIElementGetWindow` / `_AXWindowID` + minimized-safe z-order raising for same-app siblings, and tracked a stable per-zone ring order in `DragSnapService` so 3+ snapped windows advance cleanly in both directions; propagated honest `RaptoActionResult` / `Result<String, RaptoCommandError>` outcomes across `RaptoCommandExecutor`, `AppState` window actions, `FocusModeService`, `WindowFlowController`, `SpaceBarController` (`switchDesktopResult`, `focusWindowResult`, `moveFrontWindowResult`, `moveWindow`, and `move` refusing All-Desktops windows and missing Accessibility), and `Scripting.focusWindow(id:)` so impossible or blocked CLI commands and `rapto://` links return clear error messages and non-zero exit codes instead of reporting success.
- Resolved the live frontmost window on Desktops Bar glyph drags (`SpaceBarController.preferredGlyphDragWindow`, `move(_:from:to:displayID:follow:)`, `moveToNewDesktop`) without altering `snapshotFingerprint` stability or explicit CLI `--window` moves; updated `DragSnapService` (`SnapZone: Equatable`, `shouldUpdateCurrentSnapZone`, `applyDetectedSnapZone`) to compare display ID, edge, and relative coordinates so dragging directly from Zone 1 on one display to a differently sized Zone 1 on another updates `currentSnapZone` cleanly; persisted `pendingRescale: Bool?` in `DragSnapService.SavedSnappedWindow` (`serializedSnappedWindows` / `restorePersistedSnappedWindows`) so deferred resolution rescales on inactive Drag to Snap desktops survive app restarts before returning to that desktop.
- Fixed stale Window Flow window titles (`WindowFlowTitleResolution` in `Rapto/Services/WindowFlow.swift`) by prioritizing fresh `SCWindow.title` over `titleCache`, updating `titleCache` with fresh ScreenCaptureKit titles, refreshing all `lacksListedTitle` windows via Accessibility on every open (matching `WindowSwitcher`), and guarding async title application on `openGeneration` and active `stripView`; fixed `WindowUsageTracker` (`Rapto/Services/WindowUsageTracker.swift`) to re-attach its `kAXFocusedWindowChangedNotification` observer (`syncFocusedWindowObserverToFrontmostApp`) to the currently active application as soon as `isSuppressed` clears after closing Window Flow.
- Fixed live Settings and global hotkey lifecycle across Focus Mode, multi-display movement, window grouping, and Snap Back (`AppState.swift`, `AppState+FocusAndFloating.swift`, `AppState+Hotkeys.swift`, `AppState+Screens.swift`, `AppState+WindowMonitoring.swift`, `AppState+Modes.swift`, `HotkeyManager.swift`, `ScreenManager.swift`, `FloatingGroupIndicator.swift`, `SettingsBackup.swift`, `BehaviorSettingsView.swift`): moved `setupFocusMode()` after `loadSavedSettings()` with idempotent `bindFocusModeServiceIfNeeded()` and `syncFocusModeServiceState()` so toggling `focusModeEnabled` (or resuming from Pause) registers/unregisters `.toggleFullscreen` via `updateFocusModeHotkey()` and initializes `doubleTapModifier`, `customZone`, `onWindowExpanded`, and `$focusedWindows` observation even after a cold start with Focus Mode disabled; added `updateMultiMonitorHotkeys()` so connecting/disconnecting displays (`handleScreensChanged`) or resuming updates only `.moveToScreenLeft`/`.moveToScreenRight`; wired `isGroupingEnabled` and `autoGroupSameApp` `didSet` handlers and Pause/Resume reconciliation to `updateGroupCyclingHotkey()`, `syncGroupingObservers()`, and `groupIndicatorManager?.updateIndicators()` (also guarding `cycleActiveWindowGroup`, `toggleGroupForFrontmostWindow`, and `FloatingGroupIndicatorManager` when grouping is disabled); persisted the user's single-display Snap Back choice (`snapBackEnabled`) separately from the multi-monitor auto-lock (`snapBackUserPreference` / `syncSnapBackForMonitorCount()`), restored it on 2→1 display unplugs and Resume, included `snapBackEnabled` in `SettingsBackup` export/import validation, and kept the Snap Back row visible (disabled with explanatory copy) in Settings → Behavior on multi-display setups.
- Save Layout and Save Zone now commit the active zone’s live frame using the same conversion as the checkmark. Custom layout changes are published only after the atomic write succeeds, with the draft preserved on failure.
- Validate two- and three-part versions before publishing, align the bundled notes before archiving, and prepare the next minor version in advance. Dry runs leave the notes untouched and retries reuse the exact version block.
- Restore the imported Manual layout per desktop and display. Reuse local window positions only for matching layout IDs, including legacy snapshots, and keep named arrangements for explicit layout switches.
- Isolate custom layouts and pre-import backups by build, use temporary storage for tests, and reserve migration from GridSnap for the release build.
- Give each test layout manager a temporary preferences domain so mode changes, slot assignments and saved layouts cannot overwrite the app's settings.
- Use window IDs in macOS unified logs and omit lists of Accessibility window titles. Optional file logging is unchanged.
- Correct the AppleScript `apply layout` description for Drag to Snap. Holding Option while dragging lets a window move freely.
- Resolve missing window titles for AppleScript and both `rapto windows` formats with a shared, time-limited Accessibility lookup off the main thread. Keep the existing JSON fields and fall back to the app name.

## [6.9] - 2026-12-11

### Added
- Added a standalone Foundation/Darwin `RaptoCLI` target (`Rapto/CLI/main.swift`, embedded into `Rapto.app/Contents/Helpers/rapto` and codesigned in `build.sh`), an owner-only (`0600`) local Unix domain socket server (`Rapto/Services/RaptoControlServer.swift`, separating Release `control.sock` and Debug `control-debug.sock` with a `/tmp` fallback when `$HOME` exceeds `sun_path`), a shared command model/parser (`Rapto/Services/RaptoCommand.swift`), and a main-actor executor (`Rapto/Services/RaptoCommandExecutor.swift`) covering `status`, `doctor`, `windows`, `slots`, `layouts`, `workspaces`, `mode`, `layout`, `workspace`, `space`, `move-to-space` (frontmost window or `--app <name>` / `--window <id>` across desktops with `--follow` / `--stay`), `focus` (window ID, direction, slot, or `--app <name>`), `swap` (direction, numbered slot with optional `--app`/`--window`, or two slots directly via shared `AppState.swapSlots`), `move` (direction or numbered slot across Manual, Auto Tiling, and Drag to Snap via `DragSnapService.snapWindow`), `group`, `float`, `focus-mode`, `flow`, `overlay`, `indicators`, `pause` / `resume`, and `config export` / `import` over `SettingsBackup`.
- Registered the `rapto://` URL scheme (`CFBundleURLTypes` in `Rapto/Info.plist`, routed through `RaptoAppDelegate.application(_:open:)` with early-launch buffering) mapped onto the same `RaptoCommandParser` / `RaptoCommandExecutor` pipeline while rejecting `rapto://config/*` URLs for safety.
- Added `CLIInstaller` (`Rapto/Services/CLIInstaller.swift`) and the **Command Line Tool** section in Settings → General (`Rapto/Views/Settings/CommandLineToolSettingsSection.swift`, indexed in `SettingsSearch` as `general.cli`) to link or unlink `Contents/Helpers/rapto` into `/opt/homebrew/bin/rapto` or `/usr/local/bin/rapto`.

### Fixed
- Exposed `SpaceBarHostingView` with Accessibility role `.toolbar` (`AXToolbar`) and resolved generic `AXGroup` / `AXWindow` hits on `SpaceBarPanel` and `SpaceBarHostingView` back to the toolbar (`SpaceBarAccessibility.resolvedHit`) while preserving leaf control roles (`AXButton`, `AXImage`, `AXStaticText`), preventing menu bar managers such as Dimble from mistaking Desktops Bar padding or gaps for empty menu bar space and intercepting right-clicks; also added `.isButton` traits to the Desktops Bar Add Desktop button and Auto-Hide compact indicator.

## [6.8] - 2026-12-07

### Added
- Added `MacOSAutoRearrangeSpaces`, `MacOSAutoRearrangeSpacesDetector`, `MacOSSeparateSpaces`, and `MacOSSeparateSpacesNoticePolicy` (`Rapto/Services/MacOSSpacesSettings.swift`), a shared theme-aware `MacOSSpacesNotice` floating card, and dismissible `AutoRearrangeSpacesWarning` and `SeparateSpacesWarning` banners in Settings → General and Guide: detects silent macOS MRU desktop reordering (`com.apple.dock` `mru-spaces`, ignoring Mission Control manual reordering and space add/remove) and multi-display sessions with "Displays have separate Spaces" turned off (`NSScreen.screens.count >= 2 && !NSScreen.screensHaveSeparateSpaces`), deep-links to System Settings → Desktop & Dock, and persists dismissal flags (`dismissedAutoRearrangeSpacesWarning`, `dismissedSeparateSpacesWarning`) in `SettingsBackup`.
- Added an extensible `ThemeManager` (`Rapto/Models/RaptoTheme.swift`, persisted under `appTheme` and included in `SettingsBackup` and `SettingsSearch`) with two built-in visual styles in Settings → Appearance: `macOS` (default, native macOS 26 Liquid Glass across Settings, overlays, and desktop chrome) and `Neumorphic` (sculpted matte surfaces with Rapto's light indigo / dark electric-lime palette).
- Added Homebrew installation via `LevkaDev/homebrew-tap` (`brew install --cask levkadev/tap/rapto`), public GitHub Releases on `LevkaDev/Rapto`, and `./release.sh --publish-public` to automate publishing the source-repo DMG release and updating the Homebrew cask `version` and `sha256` after tagging a release.

### Changed
- Refined `FloatingGroupIndicator` across `Small`, `Medium`, and `Large` (`32 / 42 / 54 pt` capsules), replaced nested `ScrollWheelView` and view recreation with a persistent `GroupIndicatorModel` and `ScrollWheelHostingView` for spring `matchedGeometryEffect` switching and per-icon hover response, and added `groupIndicatorOrientation` (`Horizontal` / `Vertical`, persisted in `AppState`, `SettingsBackup`, and `SettingsSearch`, and reflected in `BehaviorSettingsView` and `AppearanceSettingsView` live preview).
- Redesigned `DragSnapPreviewWindow`, `SwapPreviewWindow`, `DragSnapZonesWindow`, and `DragSnapLayoutPicker` with spring-interpolated geometry (`DragSnapSpring`), crystal-clear non-blurring preview lenses (neutral glass in macOS Drag to Snap, teal for Move, orange for Swap, and accented lenses in Neumorphic), and theme-aware centered hint capsules (`LiquidGlassHintPillView`), removing legacy `HintLabel`.
- Unified `WindowSwitcher`, `SpaceBarView` (`Glass` style and auto-hide indicator), `SpaceBarHint`, `FloatingGroupIndicator`, `GroupTabIndicator`, `OverlayView`, `GridTemplatePicker`, `GridTemplatePreview`, `ZoneIndicator`, `WindowThumbnail`, and `ZoneCreatorView` onto `ThemeManager` and `RaptoSurfaceModifier` (`raptoGlass`), honoring Reduce Transparency and Reduce Motion.

### Fixed
- Resolved Neumorphic palette tokens (`ThemePalette.resolvedBaseColor`, `resolvedAccentColor`, `resolvedSecondaryTextColor`, `resolvedShadowDarkColor`, `resolvedShadowLightColor`) directly from SwiftUI `colorScheme` in `SpaceBarView`, `RaptoSurfaceModifier`, `NeuSurface`, `NeuButtonStyle`, and dark Layout Overlay views, and applied the Neumorphic active-desktop accent consistently across `Glass`, `Dark`, and `Plain` Desktops Bar styles so dark bars/overlays over Light Mode macOS never fall back to light-mode colors.

## [6.7] - 2026-12-02

### Improved
- Pre-woke the dragged app once off the main thread as soon as a Desktops Bar glyph drag begins (`SpaceBarView` → `SpaceBarController.updateGlyphDrag` gated by `DesktopMoveGrabPlanner.shouldPreWakeDraggedApp`, skipping invalid, own, and unresponsive PIDs), giving App-Napped apps — including windows buried in a slot group on the current desktop — the full bar-drag duration to wake before drop.
- Masked synthetic pointer movement during desktop moves with `DesktopMoveCursorMask`: loads SkyLight's `CGSSetConnectionProperty` (`SetsCursorInBackground`) dynamically via `dlsym` (degrading gracefully if unavailable), pairs balanced `CGDisplayHideCursor` / `CGDisplayShowCursor` transitions (`DesktopMoveCursorMaskState`) with a click-through `.cursorWindow`-level decoy `SpaceBarPanel` aligned to `NSEvent.mouseLocation` via `DesktopMoveGrabPlanner.decoyCursorPanelFrame` (honoring Accessibility `mouseDriverCursorSize`), re-asserts the hidden cursor with a balanced show+hide pair if WindowServer reclaims cursor ownership during a Space switch, and guarantees restoration on release, abort, deinit, and a 15 s safety watchdog.

### Fixed
- Prevented unnecessary fallback title-bar probing when moving an already-cached app that wakes slowly from App Nap (such as Spotify): `DesktopMoveGrabPlanner.followStageOffsets` / `followStageDelays` / `nextFollowStage` adds a third 0.24 s return nudge (`8 pt`, a 6 pt delta from the 14 pt stage 1 within the 18 pt `isProbeShift` restore cap) so apps that register their WindowServer drag after 0.12 s still receive drag motion during `waitForFollow`, and `DesktopMoveGrabPlanner.actionAfterGrabMiss` now returns `.carryCachedSpot` after the wake retry so `SpaceBarController.waitForFollow` attempts `carry` directly from the proven cached anchor instead of invalidating it and visibly probing 8 fallback spots (with `rememberFailedCarry` still invalidating and rejecting the anchor if the carry fails).

## [6.6] - 2026-11-29

### Improved
- Persisted `DesktopMoveGrabMemory` proven per-app title-bar grab anchors (and frame-relative fallbacks, excluding transient carry rejections) to `UserDefaults` (`desktopMoveGrabMemory_v1`, capped at 200 apps) so desktop moves grab familiar apps on the first try across Rapto restarts, updates, and Mac reboots instead of re-probing across the title bar; also retries a proven cached anchor once after a short 0.15 s wake pause (`DesktopMoveGrabPlanner.actionAfterGrabMiss`) before invalidating it when an app is still waking from sleep / App Nap, and passively learns grab anchors for uncached apps when the user drags a window normally (verified off the main thread via Accessibility so controls such as single-tab drags, resizes, and modifier drags are excluded and existing anchors are never overwritten).
- Added a non-modal `SpaceBarHint` prompt when a desktop move cannot grab a responsive uncached app (`Couldn't move <App>` / `Drag its window a little once — Rapto will remember it from then on`), temporarily allowing the user's drag to override prior carry rejections (`rememberIfMissing(..., allowOverridingRejections: true)`) and showing a brief `<App> is ready` confirmation once learned.

### Fixed
- Prevented phantom active-window borders when slow-starting apps (such as Warp) launch and move into a Manual or Auto-tiling slot: `WindowHighlightService` now checks `shouldHighlightWindow` (`shouldAllowHighlight`) to keep the border hidden until a newly opened window in Manual (with auto-placement and a grid) or Auto-tiling is assigned to a slot and finishes placement, `AppState.positionWindowInZone` brackets slot moves with `beginLayoutTransition()` / `endLayoutTransition()` and tracks `pendingSlotPlacementWindowIDs` across retries, `AutoTilingService` notifies `onLayoutSettled` when no physical move was needed, and `WindowHighlightService.verifyWindowStillExists` now detects frame drift (`frameMovedSignificantly`) when a window moves without emitting an Accessibility notification.

## [6.5] - 2026-11-29

### Fixed
- Desktop moves from the Desktops Bar or by shortcut no longer grab custom web-drawn tabs in Electron/Chromium apps such as TradingView: `GrabHitTier` now ranks native non-web containers (`.container`, matching `-webkit-app-region: drag`) ahead of `AXWebArea` content (`.webContent`), `buildProbeCandidates` no longer promotes a `.webContent` next-to-buttons spot above higher-tier drag zones, `classifyHitNodes` rejects web elements with DOM class `"tab"` inside `AXWebArea` as controls, and `DesktopMoveGrabMemory` remembers carry-failed spots so retries move on to another title-bar region.
- Desktop moves now work for GPU/custom-rendered apps such as Warp that expose their entire full-size window as a single `AXTextArea`: `DesktopMoveGrabPlanner.classifyHitNodes` allows a full-window `AXTextArea` outside `AXWebArea` as a lowest-priority `.fallback` probe strictly within the vertical band of the window's native traffic-light buttons, and `SpaceBarController.topStripObstacles` no longer treats that full-window canvas as blocking title-bar gaps.
- Desktops Bar no longer keeps stale window IDs after an app replaces its splash screen with its main window (such as Discord or GGPoker): `SpaceBarController.snapshotFingerprint` now includes sorted per-glyph window IDs (preserving zero redraws on focus changes while detecting replaced window IDs), and `move`, `focus`, and `moveToNewDesktop` resolve a live fallback window on the desktop if the cached window ID closed between refreshes.
- Moving a window away from an Auto-tiling desktop via the Desktops Bar can no longer rearrange or resize windows on the destination desktop: `AppState.handleModeChange` now calls `spaceManager.catchUpWithDesktopChange()` after the 0.6 s settle delay and aborts (`shouldRunDelayedAutoTilingRedistribute`) if the desktop changed, the mode is no longer `.autoTiling`, or `SpaceBarController.isDrivingMouse` is active, and `AutoTilingService.redistributeWindows` and `snapBackWindows` stand down while `SpaceBarController.isDrivingMouse` is true.
- Manual mode no longer permanently skips slow-launching apps (such as Warp) whose Accessibility API briefly times out right as their window appears: `AppState.checkForNewWindows` keeps windows deferred for `.axUnavailable` (or a busy layout) out of `lastKnownWindowIDs` (`shouldDeferNewWindow`, with a bounded retry cap for responsive non-AX helpers), and `WindowClassifier` clears only cached `.axUnavailable` entries for the recovering app/window so `AppResponsiveness.onRespondingAgain` or a short retry places them into a slot right away.
- Prevented the Desktops Bar from blocking app menus or menu bar status icons on laptop, Retina, and icon-heavy displays: `Auto-Hide` (`onHover`) and crowded `Automatic` displays now embed a scaled current-desktop badge (`SpaceBarIndicatorView`) in the free space of the menu bar (shifted clear of status icons, falling back below only if the menu bar is packed edge-to-edge), accept hover anywhere across the measured empty stretch between app menus and status icons, and reveal the full dark Desktops Bar directly below; `Automatic` (`automatic`, renamed from `"Notched Screens"` while keeping the stored rawValue) measures actual left app-menu (`AXMenuBar`) and right status-icon (`AXExtrasMenuBar`) spans off the main thread and switches automatically with 32 pt hysteresis.
- Changing display resolution now automatically adjusts layouts and snapped windows on inactive desktops as soon as you switch to them (instead of only rescaling the currently active desktop): `AppState` tracks per-screen visible-area generations (catching round-trip changes like 3840 -> 2560 -> 3840 as well as saved-layout visible-frame mismatches), `WindowLayoutManager.restoreLayout` falls back to saved app/group identity when macOS shifts hidden windows off their rescaled slots, Manual and Auto-tiling space returns batch-reposition windows into the rescaled slots and update the saved snapshot, and `DragSnapService` persists snapped windows across restarts (`dragSnapSnappedWindows_v1`), recomputes zone frames from `relativeFrame` when available, and defers off-space snapped window moves (`pendingRescaleWindowIDs`) until you return to their desktop (`applyPendingRescales`).

## [6.4] - 2026-11-27

### Fixed
- Stabilized Desktops Bar rendering in `SpaceBarController`: preserved per-desktop app icon order across window focus changes (`stableAppOrder`), replaced `.integral` framing with exact integral bounds (`panelFrame`), disabled implicit resize animations and invalidated the panel shadow on size changes, and prevented periodic refreshes from cutting hover fade-out animations short (`panelAlphaAction`).
- Rapto no longer aborts at launch in `AG::Graph::value_set` when the Desktops Bar is on: `SpaceBarController.start(enabled:)` builds and sizes its panels on the next turn of the main loop instead of inside `AppState.init`, which SwiftUI runs during scene resolution. Reported on a MacBook Pro with the lid closed and two external displays. Thanks to @fschaal for the report and the crash details (#7).
- Unit tests calling `AppState()` no longer start live window watchers, SpaceManager observers, or register real global hotkeys, and `FileLogger` now refuses to write to `~/Library/Logs/Rapto/debug.log` while running under `XCTest`.
- `HotkeyManager.deinit` now unregisters every Carbon hotkey registered by the manager (not only the main overlay shortcut), and `registerHotkeyInternal` logs installation and registration failures when resuming hotkeys.

## [6.3] - 2026-11-27

### Fixed
- Changing `windowGap` or `screenEdgeGap` now updates visible snapped windows in Drag to Snap
  right away (`DragSnapService.reapplyGaps`, recording each snapped window's `relativeFrame` until
  manually resized) and reapplies gaps across every connected display instead of only the active
  screen's mode (`AppState.reapplyLayoutWithNewGaps`).
- Removed the duplicate `2+1+2` built-in layout (`PredefinedTemplates.twoOneTow`), which had
  identical zones and fill order to `Center + Split Sides`. Saved preferences, screen/space
  configurations, saved layouts, workspaces, layout shortcuts, and AppleScript calls targeting its
  retired UUID (`00000001-0000-0000-0000-00000000000E`) now resolve automatically to
  `Center + Split Sides` via `PredefinedTemplates.canonicalID(for:)`.
- Switching back to an Auto-tiling desktop while an App-Napped Mac Catalyst app (such as Apple Maps)
  was waking up could cause Auto-tiling to drop that window as temporarily unresponsive, collapse
  the grid from 3 slots to 2, and treat the window as new once it answered — swapping it into the
  largest slot. `AutoTilingService`, `AppState+Modes`, and `AppState+Spaces` now preserve visible
  windows that match the current or saved layout while their app is temporarily unresponsive, and
  `AppState.returnWindowsToSlots(ofApp:)` also returns Auto-tiling windows if they drifted off
  their slot before waking.
- Moving a cold App-Napped Mac Catalyst window (such as WhatsApp) from another desktop via the
  Desktops Bar could still fail on the first attempt because `SettingsWindowDetector` and
  `WindowUsageTracker` synchronously ran 1 s Accessibility calls on `didActivateApplicationNotification`
  while the app was mid-wake, starving the raise deadline. `SettingsWindowDetector`,
  `WindowUsageTracker`, `AutoTilingService`, `FloatingWindowService`, and unassigned-window restore
  now stand down while `SpaceBarController.isDrivingMouse` is active, and `SpaceBarController`
  coordinates waking apps off the main thread (`DesktopMoveGrabPlanner.classifyQuickAXProbe`,
  3 s wake budget with periodic WindowServer nudges, 0 ms extra delay for awake apps).
- Moving a window to a Manual desktop where every slot is occupied no longer lets a stale slot
  memory entry from an earlier session yank the window out of the slot whose size and position it
  already matches (`AppState.slotForRememberedWindow` now preserves `current` when the old stored
  slot is occupied and no empty slot is available; same-session returns still take their prior slot).
- Moving an App-Napped background window (such as WhatsApp) from another desktop via the Desktops
  Bar could abort with a beep after hitting the 1 s Accessibility timeout before the app woke up.
  `SpaceBarController` now pings the target process off the main thread during the desktop switch,
  marks the move active before waking/raising the window via `NSRunningApplication.activate()` +
  WindowServer, uses a short `0.15 s` per-element Accessibility timeout (avoiding false
  `AppResponsiveness` bans), and falls back immediately to Core Graphics frame bounds and
  frame-relative grab memory if Accessibility is still waking up. `WindowHighlightService` also
  stands down while `SpaceBarController.isDrivingMouse` is active so `WindowClassifier` never
  stalls the main thread for 1 s on a waking app mid-move.
- Restoring a Manual layout (such as switching back from Auto-tiling to Manual) could stack an
  unassigned window into an occupied slot by frame overlap while leaving another slot empty.
  `AppState.processUnassignedWindowsAfterRestore` now excludes all windows already restored into
  any slot group (not only each slot's front window), skips floating/non-tilable windows, and
  uses a two-pass `unassignedRestoreSlots(containingSlots:initialWindowCounts:)` pass so windows
  already over an empty slot keep it and remaining unassigned windows fill empty slots before
  joining occupied ones.

### Changed
- **Custom layouts in the Drag to Snap top bar** (`DragSnapLayoutPicker`, `DragSnapService`,
  `AppState+Layouts`, `BehaviorSettingsView`, `GridTemplatePicker`, `SettingsBackup`): users can
  now opt individual custom layouts into the top Drag to Snap layout picker (`dragSnapPickerTemplateIDs`)
  from Settings → Behavior or the Layout Overlay context menu; the picker separates custom layouts
  with a divider and wraps onto additional rows when needed so it stays inside the screen.
- **Magnetic snapping, one-click split, and clean draft completion in the custom layout editor** (`ZoneCreatorView`,
  `ZoneEditorGeometry`, `OverlayView`, `AppState+Layouts`): moving or resizing a zone now snaps
  within `12 pt` to screen edges, neighboring zone edges/centers, and `1/4`, `1/3`, `1/2`, `2/3`,
  `3/4` guides with visual guide lines (bypassed while holding Option), and adds one-click vertical
  and horizontal split buttons centered with the zone controls with a hover cut-line preview.
  Confirming a draft zone now places it and closes the draft cleanly (use `+ Add Zone` or click an
  empty area to add another zone, or `×` to dismiss an unwanted draft).
- **Simultaneous parallel window swaps** (`WindowSwapService`, `AppState+Hotkeys`): mouse
  drag-drop swaps and keyboard slot swaps now move both windows concurrently via
  `AccessibilityService.batchSetWindowFrames` with a calm highlight border fade-in instead of
  repositioning one window after the other.
- **Calmer, single-beat window transitions without focus theft** (`AccessibilityService`,
  `WindowHighlightService`, `AppState+Modes`, `AutoTilingService`, `AppState+Layouts`):
  - Switching from Auto-tiling to Manual now inherits the live Auto-tiling grid in place (zero
    window moves) and discards stale Manual snapshots instead of yanking windows back to an older
    Manual layout; returning from None or Drag-to-Snap still restores the kept Manual snapshot.
  - Added `AccessibilityService.batchSetWindowFrames(_:onWillMove:)`, which skips windows already
    within `1.5 pt` of their target frame, dispatches distinct app PIDs concurrently while keeping
    same-app order, and shares a single `20 ms` verification/retry cycle instead of serial domino
    repositioning across `AutoTilingService`, `putWindowsBack`, `applyManualModeTemplate`, and
    `restoreLayoutToOriginal`.
  - Replaced activating `raiseWindow(_:)` loops during batch restores and redistributions with
    silent `AXRaiseAction` (`raiseWindow(axWindow:)`) on grouped slots (`2+` windows) only,
    preventing menu-bar flashing and background apps from stealing keyboard focus.
  - Added `WindowHighlightService.beginLayoutTransition()` / `endLayoutTransition()` so the active
    window highlight and group indicators step aside during multi-window moves and fade smoothly
    back in (`0.14 s`, or `0.08 s` under Reduce Motion) once frames settle.
- **More reliable and faster desktop window move grabbing** (`DesktopMoveGrabPlanner`,
  `DesktopMoveGrabMemory`, `SpaceBarController`):
  - Computes widest empty horizontal gaps between top-strip Accessibility controls (and checks
    `AXTitleUIElement`) instead of relying only on fixed pixel offsets.
  - Scans up to three title-bar rows (primary, top hairline strip, lower toolbar) with
    width-adaptive X coverage and supports windows without standard traffic-light buttons.
  - Rejects any element whose Accessibility ancestor chain or subrole belongs to an interactive
    control (`AXGroup < AXButton`, `AXTabButton`, etc.) and prioritizes native chrome before web
    and container fallbacks.
  - Escalates drags from `5 pt` to `14 pt` inward without releasing the mouse button (handling
    Catalyst/Electron drag thresholds), verifies movement via both Core Graphics and Accessibility,
    recovers late followers on release, builds fallback candidates lazily instead of eagerly, and
    replaces the synchronous 250 ms main-thread sleep with an async retry.
  - Caches proven per-app relative grab anchors in session memory (invalidating automatically if
    a cached spot stops dragging or a move fails).
  - Filters system overlay layers (`layer < 0` or `layer >= 20`, including Dock's full-screen
    layer-20 container on macOS 26 and Window Server) out of `windowsFrontToBack` so system
    overlays no longer cause `windowIsOnTop` to reject every title-bar spot.

## [6.2] - 2026-11-26

### Added
- **Redesigned Window Flow–styled onboarding and two-part interactive tour**
  (`WindowFlowOnboardingStyle`, `OnboardingView`, `OnboardingStepViews`, `InteractiveTourView`,
  `InteractiveTourController`, `TourSandboxWindows`): shortened first-launch setup (Accessibility
  only up front, auto-tune display summary, equal mode cards without a Recommended bias,
  `Arrange Now` with one-click `Put Back` Undo, and `Launch at Login`) followed by a floating
  mouse-first tour covering the chosen mode (Part 1) and the Desktops Bar + Window Flow (Part 2,
  with dynamic second-desktop creation and temporary sandbox windows when the screen has fewer
  than two windows).
- **Window Flow button on the Desktops Bar and quick menus** (`SpaceBarView`,
  `SpaceBarController`, `WindowFlowController.toggle(onDisplayID:)`, `RaptoApp`, `SpaceBarMenu`):
  circular Flow button on the left of each display's bar matching the `+` button on the right,
  opening Window Flow on the clicked display, plus `Open Window Flow` entries in both menus.
- **Pause Rapto / Resume Rapto** (`AppState.isPaused`, `handlePauseStateChanged`,
  `MenuBarIconPaused`): temporarily suspends tiling services, watchers and global shortcuts
  without changing saved desktop modes or layouts.
- **Display profile auto-tuning** (`DisplayProfile`, `AutoTilingPreferencesStorage.settleUnsaved`,
  `PredefinedTemplates.standard` / `.ultrawide`): tunes single-window Auto-tiling layout
  (`Full` vs `Center Focus`), `maxWindows` (2–5, with per-screen overrides for multi-display
  laptops), starter Manual layout, and tucks ultrawide layouts into an `Ultrawide` submenu on
  non-ultrawide screens while keeping existing users' saved preferences unchanged.
- **Progressive discovery and notch hints** (`OneTimeHints`, `ProgressiveDiscoveryPolicy`,
  `SpaceBarHint`): upward-pointing notch hint for the hidden Desktops Bar on notched MacBooks
  (retires immediately on reveal), Auto-tiling snap-back tip, and 2-display capped progressive
  tips for multi-desktop switching, Window Flow at 4+ windows, and Workspaces after 48 hours.

### Changed
- New installations default `showsMenuBarIcon` to `true` via
  `AppState.settleUnsavedMenuBarIcon(in:)` with a redesigned monochrome grid icon (`MenuBarIcon`),
  while existing installs keep their prior setting.
- Clarified Manual mode copy across onboarding, `TilingMode`, and `Settings → Guide` to describe
  fixed slots, automatic grouping, and group-indicator switching; hid the terminal/VM scanner
  notice in Guide when none are installed.
- Aligned `SpaceBarHint` HUD glass and accent palette with Window Flow.

### Fixed
- Fresh installations (and newly unconfigured desktops) failed to start Drag to Snap, Manual, or
  Auto-tiling when selected in onboarding or `Settings → Guide → Starter Profiles`: writing
  `defaultModeForNewSpaces` first caused `AppState.mode(for:)` to report the new mode via
  `ScreenConfiguration.userDefault`, so `setMode` was skipped and no service started until the
  user manually toggled modes. `AppState.ensureModeActive(_:on:)` (`needsModeActivation`) now
  checks both explicit desktop configuration and live service state and activates screens before
  updating `defaultModeForNewSpaces`.
- Moving a window to another desktop failed for Yab: the middle of its top strip answers as a
  plain group of the window, was taken as a confirmed drag area, and the desktop switched without
  the window. A confirmed spot that does not move the window within the wait is now let go and up
  to five other spots are probed (`SpaceBarController.tryFallbacks`, `fallbackSpots`,
  `fallbackOrder(after:candidates:limit:)`); if none drags, the move goes on from the confirmed
  spot as before. The spots are also looked for only once the window is in front: before, they
  were answered by the window still covering it.
- An app whose windows come from a process without a bundle identifier (MetaTrader 5 and other
  apps run through Wine: the windows belong to a `wine` helper inside the app bundle) could not
  be ignored: `Ignored Apps` matches by bundle identifier, the helper has none, and the app was
  missing from `Add Running App`. Such a process now counts as the app whose bundle its
  executable lies in (`AppBundleLookup`), for the window list, Drag to Snap, the Desktops Bar
  and the Settings list. Limits: a Wine outside every app bundle still has no identifier, and
  the programs of one launcher (CrossOver) count as that launcher. The Ignored Apps text in
  Settings says so.
- A window dropped on another window (a move, not a swap) was given the target window's own
  frame. When that window did not sit in its slot (an app that refuses the slot's size), the
  dragged window left the layout with it. `WindowSwapService.performMove` now uses the target's
  slot (`moveTargetFrame`), as the swap already does, and skips the move when the target is in
  no slot, so snap-back returns the dragged window.
- Moving a window to another desktop failed for apps that draw their title bar as a page and
  have controls right after the window buttons (Orca): the spot next to the buttons answers as
  a group inside web content, was taken as a confirmed drag area and pressed without checking,
  and the window stayed behind. `SpaceBarController.grabPlan` now treats a spot that counts as a
  drag area only because web content was let through as a guess and probes it, followed by the
  guessed spots along the title bar (`probeOrder(first:then:)`).

## [6.1] - 2026-11-25

### Added
- **Window Flow** (`WindowFlowController`, `WindowFlowBackdropArt`, `WindowUsageTracker`): visual
  3D window strip across all desktops of the active display, bound to `⌃⌥S` in the Rapto preset
  (`⌥S` in Vim Style) and customizable in `Settings → Shortcuts → Window Focus`
  (`HotkeyAction.openWindowFlow`). Includes 4 persistent backdrop themes (`Sky · Azure`,
  `Sky · Dusk`, `Sky · Night`, `Glass` cycled via `B`), frecency window ordering (current window
  at slot 0, previous genuine window at slot 1, 2.5-hour half-life decay with noise filtering and
  capped active dwell at slots 2+), bounded thumbnail cache, seamless cross-desktop handoff using
  per-space `SLSCopyWindowsWithOptionsAndTags` z-order, and an app-icon overlay fallback with a
  Settings shortcut banner when Screen Recording permission is off. Cached previews are kept at
  side-card size. Keys are read through a session event tap while browsing; under Secure Input the
  panel takes the keyboard as a key window instead. A user whose own shortcut already uses the
  Window Flow default keeps it, and Window Flow stays unbound
  (`HotkeyPresetStorage.customBindings`).

### Fixed
- Resize shortcuts (`Shrink / Grow Width / Height`) changed only the size of the focused slot's
  windows, anchored at the top left: neighbours did not follow, a slot could grow over its
  neighbour or past the screen, and the rightmost and bottom slots could not be resized
  toward their neighbours. `WindowResizeService.resizeSlot` now moves the border the slot
  shares with a neighbour (right or bottom first, otherwise left or top;
  `steppedFrame(ofSlot:direction:step:slotFrames:)`) through the same divider code as a drag,
  so gaps, groups and minimum window sizes behave the same. A press that can't move anything
  beeps.

### Security
- Sparkle 2.8.1 → 2.10.1 (`Package.resolved`; the project now asks for 2.10.1 or later).
  Versions up to 2.9.1 have two medium-severity advisories, GHSA-hg88-v3cw-3qrh (symlinks in
  delta updates) and GHSA-g3hp-f6mg-559v (unvalidated connection to the installer); both
  are fixed in 2.9.2.

## [6.0] - 2026-11-23

The first open-source release.

### Added
- `Settings → About → Troubleshooting → Report a Problem` opens the repository's bug form or a
  mail to support with the Rapto and macOS versions, displays, desktops and modes filled in
  (`ProblemReport`). The app sends nothing itself.
- `Settings → Guide`: when the default mode for new desktops is Manual or Drag to Snap, the
  step also offers the layout for new desktops (the same `defaultTemplateForNewSpaces` as
  `General → New Space Defaults`).
- `Settings → About` has an Open Source section with buttons that open the repository on
  GitHub, and Settings search finds it.
- The app bundle carries `THIRD_PARTY_NOTICES.md` and `LICENSE`. `Settings → About →
  Acknowledgements` shows them in a sheet (`AcknowledgementsView`, parsed by
  `Acknowledgements.blocks(fromMarkdown:)`).

### Fixed
- Windows of other desktops are no longer taken for newly opened ones. While macOS animates
  between desktops the on-screen window list holds the windows of every desktop;
  `checkForNewWindows` now leaves out the ones `SpaceManager.windowsOnHiddenDesktops` reports,
  so they are not moved into the slots of the current desktop or raised.
- `DoubleClickGuard` removes its click tap when it goes away, and the tap callback holds a
  context that points to the guard weakly. The callback used to hold a plain pointer, so a click
  after an `AppState` made in a test was dropped crashed the test host.
- `AutoTilingModeTests.overlappingSpaceChanges` uses wider time margins; it failed on a busy
  machine.
- A swap in Manual mode puts both windows on their slots' frames, as in Auto Tiling. It used
  the dragged window's frame from the window list, which already showed the window moved when
  the press landed on an inactive app's window, so the other window ended up off its slot.
  The lookup is `AppState.swapSlotFrame(holding:on:)`.

### Changed
- `Settings → Appearance`: the highlight option for Drag to Snap is a switch like the other
  rows ("Hide in Drag to Snap"), not a checkbox. The stored setting is the same.
- The app and the tests build without compiler warnings. Plain data types (`GridTemplate`,
  `Zone`, `PredefinedTemplates`, `HotkeyBinding`, `LayoutOperationMode`) are no longer tied to
  the main actor, method references passed as closures are written out as closures, and the
  completion handlers of the preview and picker fade-outs state that they run on the main
  thread.
- Comments that restated the code, described its history or pointed to internal documents are
  removed; the code itself is unchanged.
- Rapto is open source under the GNU General Public License v3.0 or later.
- The development team is read from `Config/Signing.local.xcconfig` instead of the Xcode
  project; `build.sh` and `release.sh` read signing identifiers and local paths from
  `release.local.env`.
- `build.sh` builds a release only from committed code.
- The project, targets, scheme and folders are named Rapto instead of GridSnap.
- `AppState.swift` is split into `AppState.swift` (state and initializer) and ten
  `AppState+*.swift` extensions; the code is unchanged apart from access levels.

### Removed
- About 2,800 lines of unused code and 46 debug log lines that fired many times per second.

## [5.78] - 2026-11-23

Released from the closed repository, before the first open-source release. The code is the
same as here.

### Added
- Inline guidance in the Custom Layout editor (`OverlayView`, `ZoneCreatorView`): status pill
  next to `Save Layout` explaining missing zones or layout name (focusing and highlighting the
  name field on click), a first-zone `+` prompt inside the draft frame, a `1 → 2 → 3` fill-order
  note in the bottom bar, and a `Use Open Windows` button to populate zones from the current
  display's open windows.
- `OneTimeHints` (`manualNeedsLayout`, `snapBack`, `groupBadge`, `focusMode`) shown immediately
  up to ten times per Mac (`shownHintCounts`), click-to-dismiss and custom placements on
  `SpaceBarHint`, immediate group-indicator refresh after slot drops, plus a live Desktops Bar
  drag hint ("Move to Desktop N · Hold ⌥ …") that updates on `⌥` press/release and retires
  modifier prompts after ten uses.
- Live `hasAccessibilityPermission` monitoring (app activation, menu/Settings/overlay checks
  and a 3 s recovery poll while off) with warnings in Settings, the Desktops Bar and the menu
  bar icon, plus a `SpaceBarHint` notice when pressing the overlay shortcut on an Auto-tiling
  desktop (`AppState.overlayToggleDecision`).
- `DragHint`, `HintKeyStore` and `HintLabel`: slot and snap-zone highlights in Manual,
  Auto-tiling and Drag to Snap now state what dropping a window will do ("Move here", "Swap",
  "Snap here", "Groups with …") and which modifier flips the action (plus a first-time caption
  above `DragSnapLayoutPicker`), hiding modifier prompts once used ten times.
- Per-app `<App Name>` submenu (`Always Ignore` and `Pause Shortcuts`) when right-clicking an
  app icon in the Desktops Bar (`SpaceBarMenu`, `SpaceBarGlyphFramesKey`) and in the menu bar
  icon's Quick Actions (`RaptoApp`), with immediate slot eviction and hotkey pause updates
  (`AppState+Apps`).
- `Guide` as the first tab in Settings (`GuideSettingsView`, opened from the final step of
  onboarding via "Open Setup Guide"), with one-click starter profiles, a four-step setup
  checklist, `AppSuggestionScanner` for installed terminals/VMs and optional untiled apps,
  live gesture & shortcut cards (`GuideGestureCopy`), and the `showsHints` setting.
- `SettingsSearch` and a `⌘F` search box in the Settings sidebar, matching setting titles,
  sections and common synonyms.
- `Behavior` tab in Settings (`BehaviorSettingsView`), with a single three-option `DragModifierMode`
  selector over `swapRequiresOption` / `moveRequiresShift` and zone miniatures in Auto-tiling rows.
- Live miniature preview of window gaps, screen-edge gaps and the active-window border in
  `AppearanceSettingsView`.

### Changed
- Pressing or releasing `⌃` or `⇧` while holding a window in `WindowSwapService` now switches
  the pending swap/move action, highlight color and hint immediately without moving the mouse.
- Settings tabs are split into `Views/Settings/`: `Focus Mode` and `Floating Windows` move from
  `Appearance` to `Behavior`, `Window Gaps` move from `General` to `Appearance`, and
  `Passthrough Apps` move from `Shortcuts` to `Apps` alongside an explanation of `WindowClassifier`.
- Manual mode is named "Manual" instead of "Manual (Hotkey)" in menus and pickers, and onboarding
  describes all three modes accurately and notes the Desktops Bar when the menu bar icon is hidden.
- Default `windowGap` and `screenEdgeGap` in `AppState` are 4 px instead of 0 px; an explicit 0 px
  saved in `UserDefaults` is preserved on launch (`AppState.loadedGap`). An install that finished
  onboarding before this default existed keeps 0 px (`AppState.settleUnsavedGap`).

## [5.77] - 2026-11-22

Released from the closed repository, before the first open-source release. The code is the
same as here.

### Added
- `AppResponsiveness`: an app whose Accessibility request waits out the whole 1 s messaging
  timeout is skipped until it answers a probe sent once a second from a background thread.
  After two missed probes the user is told once, and the group indicator and the Desktops Bar
  dim the app's icon.

### Changed
- Hints under the Desktops Bar are drawn in the bar's own look (Dark, Glass or Plain, light or
  dark with the menu bar) and are a little larger.

### Fixed
- `HotkeyManager.resumeHotkeys()` registered the group cycling hotkey again without its
  dispatch entry, so after the first suspend the key was taken from every app and did nothing.
- `applyHotkeyPreset` releases the overlay, float, group cycling, swap, move and move-to-display
  hotkeys when the preset no longer binds them; before, a cleared shortcut stayed registered
  until the next launch, and Control+Tab came back at every launch.
- Swap and move-to-slot hotkeys are registered per direction (`HotkeyPreset.directionBindings`);
  clearing one direction no longer drops all four.
- The presets no longer bind `applyTemplate1`…`9`, which nothing registers and no Settings row
  shows; the bindings only blocked those shortcuts in the conflict check.
- Deleting a custom layout removes its hotkey, and hotkeys of layouts that no longer exist are
  dropped at launch.
- `LayoutState.findSlotIndex(forPID:windowOrigin:)` picks the nearest slot, so the swap, move and
  resize hotkeys find the right slot when two windows of one app sit side by side.
- The resize hotkeys start from the slot frame and write the new frame back, so repeated
  presses add up and the size is saved with the layout.
- A hung app froze Rapto on its desktop: every Accessibility request to it waited 1 s on the
  main thread (two or three per click on the group indicator, six per switch to a Manual
  desktop). Requests to an app that is not answering are no longer sent.
- When an app answers again, its windows are put into their slots if the layout changed
  while it did not answer (a swap, new gaps, a resized slot): `returnWindowsToSlots(ofApp:)`.
- A swap with a window of an app that is not answering moved the dragged window and left
  the layout unchanged. It now counts as a swap; the other window follows when its app
  answers.
- A cached window element is kept when the app does not answer instead of being dropped as
  stale.
- A window moved from the Desktops Bar to a Manual desktop it has no remembered slot on kept
  the slot the layout restore gave it by frame overlap, sharing it with the window already
  there while another slot was empty. It now takes the first empty slot
  (`AppState.emptySlotInsteadOfShared`).
- A slot remembered for an app from an earlier run of Rapto put the window back among other
  windows while another slot was empty. Such a stored slot is now taken only while it is
  free; a window that left its slot in this session still returns to it
  (`AppState.slotForRememberedWindow`).
- The slot a window leaves was not remembered when the move started from another desktop:
  the window was grabbed before the layout of its desktop was back in place. The slot is now
  also looked up in the layout saved for that desktop (`AppState.savedSlotIndex`).
- `checkForWindowsNeedingIntegration` runs 0.5 s after a window moved and could fire between
  a desktop switch and its handling: every window of the new desktop was then put into the
  layout of the desktop just left, and that layout was saved for the new one. It now stands
  down during a Desktops Bar move and while a desktop change is unhandled, like
  `checkForNewWindows` does.
- A slot's saved frame drifted after desktop moves: `updateSlotFramesFromWindows` took the
  frame of the window the Desktops Bar was holding, which the real mouse still drags while the
  desktop switches. That window is skipped (`SpaceBarController.movingWindowID`).
- Simplenote could not be moved to another desktop: its title bar answers `AXSplitGroup`,
  which was no spot to grab. Any spot that is not a control is now a guess to probe.
- A window that starts following the mouse late (Hark) was sometimes left behind by a desktop
  move: the desktop switched before the drag had begun. After the press the move now drags
  the window a few points and waits, up to 0.45 s, until it has moved.
- Moving a window to another desktop from the Desktops Bar failed for apps whose title bar
  answers `AXWebArea` everywhere (Antigravity): the one guessed grab spot did not drag the
  window. Guessed spots, now also `AXGroup` hits, are probed one by one (press, drag 5 pt, then
  7 pt, check that the window moved from where it was just before the press). A spot that
  does not drag is released outside the window, and a window shifted by that is put back.
- While the Desktops Bar moves a window with synthetic mouse events, the drag watchers
  (`WindowSwapService`, `DragSnapService`, `SnapBackService`, `WindowResizeService`) and
  `checkForNewWindows` stand down (`SpaceBarController.isDrivingMouse`). A release during a
  move scheduled a new-window check that ran mid-switch and filed the incoming desktop's
  windows into the layout of the desktop being left.
