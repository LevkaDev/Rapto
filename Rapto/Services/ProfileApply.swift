//
//  ProfileApply.swift
//  Rapto
//

#if DEBUG
import AppKit

extension ProfilePatch {
    static let registrationMessage = "Could not verify active shortcuts. Resume shortcuts and check Shortcuts in Settings."
    static let busyMessage = "Another profile or settings import is in progress. Try again when it finishes."

    /// The CLI never sends a path or the result of an earlier preview. Compare
    /// against live values again, including after the asynchronous backup.
    @MainActor func apply(
        in app: AppState, beforeCommit: ((URL) async -> Void)? = nil
    ) async -> RaptoControlResponse {
        func rejected(_ message: String, code: Int32 = 1) -> RaptoControlResponse {
            var response = RaptoControlResponse.failure(message, exitCode: code)
            response.profileApplyV1 = .rejected
            return response
        }
        guard !app.isPaused else { return rejected(RaptoCommandExecutor.pausedErrorMessage) }
        if let message = app.settingsRecoveryMessage { return rejected(message) }
        guard app.settingsImportState != .awaitingRestart else { return rejected(Self.restartMessage) }
        guard !app.profileApplyInProgress, app.settingsImportState == .idle else { return rejected(Self.busyMessage) }
        guard !Task.isCancelled, app.isReadyForLivePreferenceSideEffects else {
            return rejected("Profile request cancelled or Rapto is still starting.")
        }
        var changes = differences(from: currentValues(in: app)).map(\.description)
        let shortcuts: ProfileShortcutUpdate?
        if includesShortcuts {
            let storage = HotkeyPresetStorage(userDefaults: app.layoutManager.storageDefaults)
            guard let state = storage.profileState(active: app.activeHotkeyPreset) else {
                return rejected(Self.shortcutsMessage)
            }
            let layouts = app.templateHotkeys.map { HotkeyBinding(keyCode: $0.keyCode, modifiers: $0.modifiers) }
            do {
                let edit = try shortcutChanges(bindings: state.bindings, layoutKeys: layouts)
                let updated = state.replacingBindings(edit.final)
                guard updated.bindings == edit.final else { return rejected(Self.shortcutsMessage) }
                shortcuts = ProfileShortcutUpdate(old: state, new: updated, layouts: app.templateHotkeys)
                changes += edit.lines
            } catch {
                return rejected(error.message, code: 2)
            }
            guard shortcuts?.ready(in: app) == true else {
                return rejected(shortcutBlocker(in: app) ?? Self.registrationMessage)
            }
        } else {
            shortcuts = nil
        }
        guard !changes.isEmpty else {
            return RaptoControlResponse(ok: true, exitCode: 0, stdout: "No differences. Nothing was changed.\n",
                                        stderr: "", profileApplyV1: .unchanged)
        }

        let original = ProfileValues(app)
        let updated = original.updating(with: fields)
        let changesMode = updated.mode != original.mode
        guard !changesMode || app.canChangeProfileDefaultMode() else {
            return rejected("Check that each current desktop has a saved mode or omit general.defaultModeForNewSpaces.")
        }
        guard let paths = app.customTemplateStorage?.paths,
              let domain = app.layoutManager.profileDefaultsDomain else {
            return rejected("Could not locate the settings folder for this build.")
        }
        app.profileApplyInProgress = true
        defer { app.profileApplyInProgress = false }
        let defaults = app.layoutManager.storageDefaults
        let generation = app.pauseGeneration
        let templates = app.customTemplates
        let configurations = app.screenConfigurations
        let copy: ProfileSafetyCopy.Prepared
        do {
            let source = try ProfileSafetyCopy(defaults: defaults, paths: paths)
            copy = try await source.prepare()
        } catch {
            return rejected("No settings changed. Could not prepare the safety copy. \(error.localizedDescription)")
        }
        if let beforeCommit { await beforeCommit(copy.url) }
        guard app.settingsRecoveryMessage == nil, !app.isPaused, generation == app.pauseGeneration,
              app.settingsImportState == .idle, defaults === app.layoutManager.storageDefaults,
              domain == app.layoutManager.profileDefaultsDomain,
              original == ProfileValues(app), templates == app.customTemplates, configurations == app.screenConfigurations,
              shortcuts?.ready(in: app) != false, !changesMode || app.canChangeProfileDefaultMode(),
              copy.isCurrent(), !Task.isCancelled else {
            let reason = app.settingsRecoveryMessage ?? (app.isPaused ? RaptoCommandExecutor.pausedErrorMessage :
                shortcutBlocker(in: app) ?? "Request cancelled or settings changed. Preview the profile again.")
            let warning = await copy.discard()
            return rejected(reason + (warning.map { "\n" + $0 } ?? ""))
        }

        // Do not yield until both preferences and the live model have been
        // verified. Moving windows only starts once this decision is final.
        let result: RaptoControlResponse.ProfileResult
        if let shortcuts, shortcuts.new != shortcuts.old {
            let outcome = shortcuts.commit(in: app) {
                updated.commit(over: original, in: app, domain: domain, shortcuts: shortcuts.new)
            }
            if let message = outcome.rejection {
                let warning = await copy.discard()
                return rejected(message + (warning.map { "\n" + $0 } ?? ""))
            }
            result = outcome.result
        } else {
            result = updated.commit(over: original, in: app, domain: domain)
        }
        let location = "Safety copy: \(copy.url.path)\n"
        guard result == .applied else {
            app.profileRecoveryRequired = true
            let reason = shortcuts == nil
                ? "Could not verify recovery of your settings."
                : "Could not verify recovery of shortcuts or settings."
            return RaptoControlResponse(ok: false, exitCode: 1, stdout: "",
                                        stderr: "\(reason) \(Self.recoveryMessage)\n" + location,
                                        profileApplyV1: result)
        }
        updated.applyEffects(over: original, in: app)
        var warnings = ""
        if updated.gaps != original.gaps || updated.preferences != original.preferences {
            warnings = "Window positions may change. Check the result in Rapto.\n"
        }
        if let warning = await copy.prune() { warnings += warning + "\n" }
        let lines = changes.joined(separator: "\n")
        return RaptoControlResponse(ok: true, exitCode: 0, stdout: "Applied profile settings.\n\(lines)\n" + location,
                                    stderr: warnings, profileApplyV1: .applied)
    }
}

/// Keep the active preset unpublished until the whole request has succeeded.
/// An open Shortcuts tab can then reload even a Custom-to-Custom change.
@MainActor
private struct ProfileShortcutUpdate {
    let old: HotkeyPresetState
    let new: HotkeyPresetState
    let layouts: [TemplateHotkey]

    func ready(in app: AppState) -> Bool {
        let manager = app.hotkeyManager
        return !manager.isSuspended && !app.isRecordingShortcut && app.activeHotkeyPreset == old.type
            && app.templateHotkeys == layouts && manager.directional.matches(old.preset)
    }

    func commit(in app: AppState, preferences: () -> RaptoControlResponse.ProfileResult)
        -> (result: RaptoControlResponse.ProfileResult, rejection: String?) {
        let storage = HotkeyPresetStorage(userDefaults: app.layoutManager.storageDefaults)
        let manager = app.hotkeyManager
        var saved: HotkeyPresetStorage.SaveResult?
        let failure = manager.directional.replace(old.preset, with: new.preset, register: manager.registerDirection) {
            saved = storage.save(new, replacing: old) {
                storage.profileState(active: new.type) == new && preferences() == .applied
            }
            return saved == .saved
        }
        switch failure {
        case nil:
            app.activeHotkeyPreset = new.type
            return (.applied, nil)
        case .unavailable:
            return (.rejected, ProfilePatch.registrationMessage)
        case .registration(let key):
            let name = key.profileName ?? key.displayString
            return (.rejected, "Rapto could not register \(name). Choose a different shortcut. Nothing was changed.")
        case .storage where saved == .stale:
            return (.rejected, "Request cancelled or settings changed. Preview the profile again.")
        case .storage, .recovery:
            // Even before storage runs, undo can leave a newly reserved key
            // registered. The editor cannot safely replace that set again.
            app.shortcutRecoveryState = old
            return (.recoveryRequired, nil)
        }
    }
}

extension AppState {
    /// An inherited mode can change the answer to mode(for:) without changing
    /// the running service. Require a saved mode on every visible desktop.
    func canChangeProfileDefaultMode() -> Bool {
        let mapping = SpaceDisplayMapping.current
        let ids = screenManager.allScreens().map { screen in
            (id: screenManager.identifier(for: screen),
             key: mapping.desktopOwner(for: screenManager.displayIdentifier(for: screen)))
        }
        return hasSavedProfileModes(screens: ids, spaces: spaceManager.readSnapshot(allowFallback: false),
                                    cached: spaceManager.displaySpaces, separate: mapping.screensHaveSeparateSpaces)
    }

    func hasSavedProfileModes(
        screens: [(id: String, key: String)], spaces: SpaceSnapshot?, cached: [String: DisplaySpaceInfo], separate: Bool
    ) -> Bool {
        guard !screens.isEmpty, let spaces else { return false }
        return screens.allSatisfy { id, key in
            guard !id.isEmpty, !isScreenPendingResume(id),
                  let desktop = spaces.displaySpaces[key]?.currentSpaceID, !desktop.isEmpty,
                  case .success = StrictAction.resolve(displayID: id, desktopID: desktop, screens: screens,
                                                      spaces: spaces, cached: cached, separate: separate) else { return false }
            return screenConfigurations[ConfigurationKey.make(spaceID: desktop, screenID: id)] != nil
        }
    }
}

/// The writer can see a new value even after a successful synchronization
/// leaves the old one on disk. Ask macOS from a fresh process before ending
/// the synchronous rollback window. No settings go into arguments or logs.
private nonisolated final class ProfileReadback: @unchecked Sendable {
    // The expected property-list scalars are immutable. Only the worker
    // writes the result, and the caller reads it after the worker finishes.
    private let expected: [String: NSObject]
    private let reader = Process()
    private var matched = false

    init(_ expected: [String: NSObject]) {
        self.expected = expected
    }

    func confirm(domain: String) -> Bool {
        // Use the app's own domain or the absolute suite name of a test store.
        // This verifies what a new process sees. macOS controls disk durability.
        guard domain == Bundle.main.bundleIdentifier || domain.hasPrefix("/") else { return false }
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        reader.arguments = ["export", domain, "-"]
        reader.standardError = FileHandle.nullDevice
        let output = Pipe()
        reader.standardOutput = output
        // The main actor holds the transaction open. Allow a cold launch
        // of defaults but cap the entire check at one second.
        let deadline = DispatchTime.now() + 1
        let work = DispatchWorkItem { [self] in
            guard CFPreferencesAppSynchronize(domain as CFString), DispatchTime.now() < deadline else { return }
            do {
                try reader.run()
                let handle = output.fileHandleForReading
                defer { try? handle.close() }
                guard DispatchTime.now() < deadline else {
                    if reader.isRunning { reader.terminate() }
                    return
                }
                var bytes = Data()
                while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
                    // XML includes base64 and local settings omitted by the backup.
                    guard bytes.count + chunk.count <= 3 * SettingsBackup.maxFileSize else {
                        if reader.isRunning { reader.terminate() }
                        return
                    }
                    bytes.append(chunk)
                }
                reader.waitUntilExit()
                guard reader.terminationReason == .exit, reader.terminationStatus == 0,
                      let values = try PropertyListSerialization.propertyList(from: bytes, format: nil)
                        as? [String: Any] else { return }
                matched = expected.allSatisfy { key, value in
                    guard let saved = values[key], value.isEqual(saved) else { return false }
                    // NSNumber considers false and zero equal.
                    return CFGetTypeID(value) == CFGetTypeID(saved as CFTypeRef)
                }
            } catch {
                if reader.isRunning { reader.terminate() }
            }
        }
        // Never pump the main run loop during the commit or wait indefinitely
        // for the preferences service. A timeout counts as an unverified write.
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
        guard work.wait(timeout: deadline) == .success else {
            work.cancel()
            if reader.isRunning { reader.terminate() }
            return false
        }
        return matched
    }
}

/// Keep native values for omitted settings, including legacy fractional gaps,
/// custom layouts and template IDs that do not have a portable name.
@MainActor
private struct ProfileValues: Equatable {
    var mode: TilingMode
    var gap: CGFloat
    var edge: CGFloat
    var highlight: Bool
    var disableInSnap: Bool
    var preferences: AutoTilingPreferences
    var gaps: ScreenManager.GapSettings { .init(windowGap: gap, screenEdgeGap: edge) }

    init(_ app: AppState) {
        mode = app.defaultModeForNewSpaces
        gap = app.windowGap
        edge = app.screenEdgeGap
        highlight = app.highlightActiveWindow
        disableInSnap = app.disableHighlightInDragSnapMode
        preferences = app.autoTilingPreferences
    }

    func updating(with fields: [String: ProfilePatch.Value]) -> Self {
        var next = self
        if case .string(let name) = fields["general.defaultModeForNewSpaces"],
           let mode = SettingsProfile.Mode(rawValue: name) {
            next.mode = switch mode {
            case .none: .none
            case .manual: .manualAssignment
            case .autoTiling: .autoTiling
            case .dragSnap: .dragSnap
            }
        }
        if case .integer(let value) = fields["appearance.windowGap"] { next.gap = CGFloat(value) }
        if case .integer(let value) = fields["appearance.screenEdgeGap"] { next.edge = CGFloat(value) }
        if case .boolean(let value) = fields["appearance.highlightActiveWindow"] { next.highlight = value }
        if case .boolean(let value) = fields["appearance.disableHighlightInDragSnapMode"] { next.disableInSnap = value }
        if case .integer(let value) = fields["autoTiling.maxWindows"] { next.preferences.maxWindows = value }
        for count in 1...8 {
            guard case .string(let name) = fields["autoTiling.layouts.\(count)"],
                  let layout = SettingsProfile.Layout(rawValue: name),
                  preferences.templateID(for: count).flatMap(SettingsProfile.Layout.init(templateID:)) != layout else { continue }
            next.preferences.setTemplateID(layout.templateID, for: count)
        }
        return next
    }

    private func write(to app: AppState) {
        if app.defaultModeForNewSpaces != mode { app.defaultModeForNewSpaces = mode }
        app.updateGapValues(windowGap: gap == app.windowGap ? nil : gap,
                            screenEdgeGap: edge == app.screenEdgeGap ? nil : edge)
        if app.highlightActiveWindow != highlight { app.highlightActiveWindow = highlight }
        if app.disableHighlightInDragSnapMode != disableInSnap { app.disableHighlightInDragSnapMode = disableInSnap }
        if app.autoTilingPreferences != preferences { app.autoTilingPreferences = preferences }
    }

    func commit(over old: Self, in app: AppState, domain: String, shortcuts: HotkeyPresetState? = nil)
        -> RaptoControlResponse.ProfileResult {
        let store = app.layoutManager.storageDefaults
        // Only these explicit storage keys can be touched. Preserve missing
        // keys and the exact encoded bytes, even for an older preferences file.
        var expected: [String: NSObject] = [:]
        var attempted = Set<PartialKeyPath<AppState>>()
        func expect(_ field: PartialKeyPath<AppState>, _ key: String, _ value: NSObject) {
            attempted.insert(field)
            expected[key] = value
        }
        if mode != old.mode { expect(\.defaultModeForNewSpaces, "defaultModeForNewSpaces", mode.rawValue as NSString) }
        if gap != old.gap { expect(\.windowGap, "windowGap", NSNumber(value: Double(gap))) }
        if edge != old.edge { expect(\.screenEdgeGap, "screenEdgeGap", NSNumber(value: Double(edge))) }
        if highlight != old.highlight { expect(\.highlightActiveWindow, "highlightActiveWindow", NSNumber(value: highlight)) }
        if disableInSnap != old.disableInSnap {
            expect(\.disableHighlightInDragSnapMode, "disableHighlightInDragSnapMode", NSNumber(value: disableInSnap))
        }
        let autoKey = AutoTilingPreferencesStorage.key
        var keys = Array(expected.keys)
        if preferences != old.preferences {
            // The global limit and layouts are stored together.
            attempted.insert(\.autoTilingPreferences)
            keys.append(autoKey)
        }
        let previous = keys.map { ($0, store.object(forKey: $0) as? NSObject) }
        func verified() -> Bool {
            guard self == ProfileValues(app), app.screenManager.currentGaps == gaps else { return false }
            if preferences != old.preferences {
                guard let data = store.data(forKey: autoKey),
                      (try? JSONDecoder().decode(AutoTilingPreferences.self, from: data)) == preferences else { return false }
                expected[autoKey] = data as NSData
            }
            if let shortcuts {
                let storage = HotkeyPresetStorage(userDefaults: store)
                guard storage.profileState(active: shortcuts.type) == shortcuts else { return false }
                for key in HotkeyPresetStorage.settingKeys {
                    guard let value = store.object(forKey: key) as? NSObject else { return false }
                    expected[key] = value
                }
            }
            guard expected.allSatisfy({ $0.value.isEqual(store.object(forKey: $0.key)) }) else { return false }
            return ProfileReadback(expected).confirm(domain: domain)
        }

        app.isApplyingProfile = true
        write(to: app)
        guard verified() else {
            old.write(to: app)
            for (key, value) in previous {
                if let value { store.set(value, forKey: key) }
                else { store.removeObject(forKey: key) }
            }
            app.isApplyingProfile = false
            // UserDefaults can return the restored values from its cache even
            // when a full volume still holds a partial write. Keep the backup.
            app.unconfirmedProfileSettings = attempted
            return .recoveryRequired
        }
        app.isApplyingProfile = false
        return .applied
    }

    func applyEffects(over old: Self, in app: AppState) {
        if old.highlight != highlight || old.disableInSnap != disableInSnap {
            app.updateHighlightForCurrentMode()
        }
        if old.gaps != gaps || old.preferences != preferences {
            app.reapplyProfileLayout(previousGaps: old.gaps, previousPreferences: old.preferences)
        }
    }
}
#endif
