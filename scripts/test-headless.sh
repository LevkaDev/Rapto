#!/bin/bash
# Run Swift Testing without launching Rapto or requiring a logged-in desktop.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Give SwiftPM its own build directory and link the exact sources Xcode uses.
cp "$root/scripts/headless/Package.swift" "$work/Package.swift"
ln -s "$root/Rapto" "$work/Rapto"
mkdir "$work/RaptoTests" "$work/tmp"

# Only link reviewed test files. Xcode still runs the complete suite.
for file in TestDefaults AppBundleLookupTests AutomationWindowTitleTests DesktopShownTests DirectionalHotkeyTests DragHintTests \
    ConfigSettingsTests FollowAppToMonitorTests HiddenDesktopWindowsTests HotkeyPresetStateTests TOMLTextEditTests \
    OnboardingModeCopyTests ProblemReportTests ProfileApplyTests ProfilePreviewTests ProfileSafetyCopyTests \
    ProfileShortcutTests RaptoCommandTests RaptoSnapshotTests StrictActionTests SettingsBackupTests SettingsProfileTests \
    SharedSpacesTests SlotTests SpaceBarGlyphDragTests SpaceSyncAndWorkspaceOpenTests StorageIsolationTests WindowLogPrivacyTests \
    WindowAccessTests WindowAccessCandidateTests SpaceBarAccessTests WindowSwitcherMatcherTests WorkspaceSessionTests; do
    if [[ ! -f "$root/RaptoTests/$file.swift" ]]; then
        echo "Missing test source: $file.swift" >&2
        exit 1
    fi
    ln -s "$root/RaptoTests/$file.swift" "$work/RaptoTests/"
done

# Rapto checks for the presence of this key to isolate storage, disable file
# logging and block window control. Swift Testing needs no XCTest configuration.
TMPDIR="$work/tmp/" XCTestConfigurationFilePath='' swift test --package-path "$work" --disable-xctest
