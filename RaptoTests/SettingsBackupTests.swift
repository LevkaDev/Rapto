//
//  SettingsBackupTests.swift
//  RaptoTests
//
//  Export and import of settings: what travels, what stays, validation, and damaged files.
//

import Testing
import Foundation
import AppKit
@testable import Rapto

@Suite("Settings Backup Tests")
struct SettingsBackupTests {

    /// A private defaults domain and folder, removed when `body` returns
    private func withStore(_ body: (UserDefaults, URL) throws -> Void) rethrows {
        let store = TestDefaults(prefix: "rapto.backup.tests")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(store.name)
        defer {
            store.remove()
            try? FileManager.default.removeItem(at: folder)
        }
        try body(store.defaults, folder.appendingPathComponent("custom_templates.json"))
    }

    @Test("Every listed setting key has an explicit validation type")
    func everySettingKeyHasExpectedKind() {
        for key in SettingsBackup.settingKeys {
            #expect(SettingsBackup.expectedValueKind(forKey: key) != nil, "Missing ValueKind for key '\(key)'")
        }
    }

    @Test("Every kind of stored value comes back unchanged, including custom layout precision")
    func roundTrip() throws {
        try withStore { source, sourceTemplates in
            // A fraction that reading and rewriting JSON would change in the last digit
            let blob = Data(#"{"zones":[0.04039062499999996,1]}"#.utf8)
            let color = Data([0x62, 0x70, 0x6C, 0x69, 0x73, 0x74, 0x00, 0xFF])
            source.set(true, forKey: "showsSpaceBar")
            source.set(false, forKey: "snapBackEnabled")
            source.set(8.5, forKey: "windowGap")
            source.set("glass", forKey: "spaceBarStyle")
            source.set(["com.apple.Terminal", "com.apple.Safari"], forKey: "ignoredApps")
            source.set(["x": 0.1, "width": 0.8], forKey: "focusModeZone")
            source.set(blob, forKey: "customHotkeyBindings")
            source.set(color, forKey: "highlightColor")

            let templateID = UUID().uuidString
            let zoneID = UUID().uuidString
            let templates = Data("""
            [{"icon":"square","id":"\(templateID)","name":"Mine","zones":[{"fillOrder":0,"id":"\(zoneID)","relativeFrame":[[0.040390624999999958,0],[0.5,1]]}]}]
            """.utf8)
            try FileManager.default.createDirectory(at: sourceTemplates.deletingLastPathComponent(), withIntermediateDirectories: true)
            try templates.write(to: sourceTemplates)

            let file = try SettingsBackup.export(from: source, templatesFile: sourceTemplates, appVersion: "5.70")
            let archive = try SettingsBackup.read(file)
            #expect(archive.appVersion == "5.70")
            #expect(archive.exportedAt != nil)

            try withStore { target, targetTemplates in
                try SettingsBackup.apply(archive, to: target, templatesFile: targetTemplates)
                #expect(target.object(forKey: "showsSpaceBar") as? Bool == true)
                #expect(target.object(forKey: "snapBackEnabled") as? Bool == false)
                #expect(target.double(forKey: "windowGap") == 8.5)
                #expect(target.string(forKey: "spaceBarStyle") == "glass")
                #expect(target.stringArray(forKey: "ignoredApps") == ["com.apple.Terminal", "com.apple.Safari"])
                #expect(target.dictionary(forKey: "focusModeZone") as? [String: Double] == ["x": 0.1, "width": 0.8])
                #expect(target.data(forKey: "customHotkeyBindings") == blob)
                #expect(target.data(forKey: "highlightColor") == color)
                #expect(try Data(contentsOf: targetTemplates) == templates)
            }
        }
    }

    @Test("Export, modify, and restore returns settings and custom layouts to their exported state")
    func exportModifyRestoreCycle() throws {
        try withStore { store, templatesFile in
            let originalTemplate = GridTemplate(
                name: "Two Columns",
                icon: "rectangle.split.2x1",
                zones: [
                    Zone(relativeFrame: CGRect(x: 0, y: 0, width: 0.4, height: 1), fillOrder: 0),
                    Zone(relativeFrame: CGRect(x: 0.4, y: 0, width: 0.6, height: 1), fillOrder: 1)
                ]
            )
            try FileManager.default.createDirectory(at: templatesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let originalTemplatesData = try JSONEncoder().encode([originalTemplate])
            try originalTemplatesData.write(to: templatesFile)
            store.set(12.0, forKey: "windowGap")
            store.set("neumorphic", forKey: "appTheme")

            let backup = try SettingsBackup.export(from: store, templatesFile: templatesFile, appVersion: "6.9")

            // Mutate settings and custom layouts
            store.set(4.0, forKey: "windowGap")
            store.set("macos", forKey: "appTheme")
            try Data("[]".utf8).write(to: templatesFile)

            // Restore from backup
            let archive = try SettingsBackup.read(backup)
            try SettingsBackup.apply(archive, to: store, templatesFile: templatesFile)
            #expect(store.double(forKey: "windowGap") == 12.0)
            #expect(store.string(forKey: "appTheme") == "neumorphic")
            let restoredTemplates = try JSONDecoder().decode([GridTemplate].self, from: Data(contentsOf: templatesFile))
            #expect(restoredTemplates == [originalTemplate])
        }
    }

    @Test("Import preserves the previous gaps only for local histories that lack them")
    func legacyLayoutGaps() throws {
        try withStore { store, file in
            let key = "savedLayoutInfo_v4_desktop_display"
            let manual = "manualLayout_v1_desktop_display"
            let arrangement = manual + "_" + UUID().uuidString
            let legacy = Data("""
            {"templateID":"\(UUID().uuidString)","visibleFrame":[[0,0],[1000,800]],"extra":"kept",
             "slots":[{"frame":[[0,0],[694,800]]},{"frame":[[706,0],[294,800]]}]}
            """.utf8)
            // This desktop last ran with a 4-point gap, before the active one switched to 12.
            let inactive = Data("""
            {"templateID":"\(UUID().uuidString)","visibleFrame":[[0,0],[1000,800]],
             "slots":[{"frame":[[0,0],[498,800]]},{"frame":[[502,0],[498,800]]}]}
            """.utf8)
            let damaged = Data("invalid".utf8)
            store.set(12.0, forKey: "windowGap")
            store.set(0.0, forKey: "screenEdgeGap")
            for name in [key, manual, arrangement] { store.set(legacy, forKey: name) }
            store.set(inactive, forKey: key + "_inactive")
            store.set(damaged, forKey: manual + "_bad")
            let initial = try SettingsBackup.export(from: store, templatesFile: file, appVersion: "6.12")
            #expect(!String(decoding: initial, as: UTF8.self).contains("templateID"))
            try SettingsBackup.apply(SettingsBackup.read(initial), to: store, templatesFile: file)
            #expect(store.data(forKey: key) == legacy)

            let imported = try SettingsBackup.read(Data(#"{"app":"Rapto","format":1,"settings":{"windowGap":4,"screenEdgeGap":0}}"#.utf8))
            // Failing to write the incoming layouts must not annotate history or replace settings.
            var broken = imported
            broken.customTemplates = Data("[]".utf8)
            let directory = file.deletingLastPathComponent().appendingPathComponent("directory")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            #expect(throws: (any Error).self) {
                try SettingsBackup.apply(broken, to: store, templatesFile: directory)
            }
            #expect(store.data(forKey: key) == legacy)
            #expect(store.double(forKey: "windowGap") == 12)

            try SettingsBackup.apply(imported, to: store, templatesFile: file)
            let previous = try #require(store.data(forKey: key))
            for name in [key, manual, arrangement] {
                let data = try #require(store.data(forKey: name))
                let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(object["extra"] as? String == "kept")
                #expect(object["gaps"] as? [String: Double] == ["windowGap": 12, "screenEdgeGap": 0])
            }
            #expect(store.data(forKey: manual + "_bad") == damaged)
            #expect(store.data(forKey: key + "_inactive") == inactive)
            try SettingsBackup.apply(SettingsBackup.read(initial), to: store, templatesFile: file)
            #expect(store.data(forKey: key) == previous)
            let exported = try SettingsBackup.export(from: store, templatesFile: file, appVersion: "6.12")
            #expect(!String(decoding: exported, as: UTF8.self).contains("gaps"))
        }
    }

    @Test("Only listed settings travel, and only they are replaced")
    func unlistedKeysStay() throws {
        try withStore { source, templates in
            source.set(true, forKey: "hasCompletedOnboarding")
            source.set(true, forKey: "hasCompletedSetupGuide")
            source.set(["com.spotify.client"], forKey: "dismissedAppSuggestions")
            source.set(["swap_hint"], forKey: "shownHints")
            source.set(["control": 3], forKey: "hintKeyUses")
            source.set(false, forKey: "showsHints")
            source.set("secret", forKey: "com.rapto.licenseKey")
            source.set("plain", forKey: "spaceBarStyle")
            let file = try SettingsBackup.export(from: source, templatesFile: templates, appVersion: "5.70")
            let text = String(decoding: file, as: UTF8.self)
            #expect(!text.contains("hasCompletedOnboarding"))
            #expect(!text.contains("hasCompletedSetupGuide"))
            #expect(!text.contains("dismissedAppSuggestions"))
            #expect(!text.contains("shownHints"))
            #expect(!text.contains("hintKeyUses"))
            #expect(!text.contains("secret"))
            #expect(text.contains("showsHints"))

            try withStore { target, targetTemplates in
                target.set("5.60", forKey: "whatsNewShownVersion")
                target.set(true, forKey: "hasCompletedSetupGuide")
                try SettingsBackup.apply(SettingsBackup.read(file), to: target, templatesFile: targetTemplates)
                #expect(target.string(forKey: "whatsNewShownVersion") == "5.60")
                #expect(target.bool(forKey: "hasCompletedSetupGuide") == true)
                #expect(target.object(forKey: "showsHints") as? Bool == false)
                #expect(target.string(forKey: "spaceBarStyle") == "plain")
            }
        }
    }

    @Test("A file from an older version: missing settings go back to default, unknown ones are ignored")
    func olderAndNewerSettings() throws {
        let file = Data(#"{"app":"Rapto","format":1,"appVersion":"5.70","settings":{"windowGap":4,"settingFromTheFuture":true}}"#.utf8)
        let archive = try SettingsBackup.read(file)
        #expect(archive.customTemplates == nil)
        try withStore { target, templates in
            target.set("glass", forKey: "spaceBarStyle")
            target.set(false, forKey: "snapBackEnabled")
            try SettingsBackup.apply(archive, to: target, templatesFile: templates)
            #expect(target.double(forKey: "windowGap") == 4)
            #expect(target.object(forKey: "spaceBarStyle") == nil)
            #expect(target.object(forKey: "snapBackEnabled") == nil)
            #expect(target.object(forKey: "settingFromTheFuture") == nil)
            // The file says nothing about custom layouts, so they are left as they were
            #expect(!FileManager.default.fileExists(atPath: templates.path))
        }
    }

    @Test("Files Rapto cannot use are refused")
    func refusedFiles() {
        #expect(throws: SettingsBackup.ImportError.newerFormat) {
            try SettingsBackup.read(Data(#"{"app":"Rapto","format":2,"settings":{}}"#.utf8))
        }
        for text in ["", "not json", "[1,2]", "{}", #"{"app":"Other","format":1,"settings":{}}"#, #"{"app":"Rapto","settings":{}}"#] {
            #expect(throws: SettingsBackup.ImportError.notASettingsFile) {
                try SettingsBackup.read(Data(text.utf8))
            }
        }
    }

    @Test("Import rejects damaged settings and invalid layouts, naming the broken field")
    func rejectsDamagedFieldsAndInvalidLayouts() throws {
        let emptyZonesTemplate = GridTemplate(name: "Broken Empty", icon: "square", zones: [])
        let emptyZonesJSON = String(decoding: try JSONEncoder().encode([emptyZonesTemplate]), as: UTF8.self)
        let escapedEmptyZones = String(decoding: try JSONEncoder().encode(emptyZonesJSON), as: UTF8.self)

        let zeroWidthZone = Zone(relativeFrame: CGRect(x: 0, y: 0, width: 0, height: 1), fillOrder: 0)
        let zeroWidthTemplate = GridTemplate(name: "Zero Width", icon: "square", zones: [zeroWidthZone])
        let zeroWidthJSON = String(decoding: try JSONEncoder().encode([zeroWidthTemplate]), as: UTF8.self)
        let escapedZeroWidth = String(decoding: try JSONEncoder().encode(zeroWidthJSON), as: UTF8.self)

        let outOfBoundsZone = Zone(relativeFrame: CGRect(x: 0.8, y: 0, width: 0.5, height: 1), fillOrder: 0)
        let outOfBoundsTemplate = GridTemplate(name: "Out of Bounds", icon: "square", zones: [outOfBoundsZone])
        let outOfBoundsJSON = String(decoding: try JSONEncoder().encode([outOfBoundsTemplate]), as: UTF8.self)
        let escapedOutOfBounds = String(decoding: try JSONEncoder().encode(outOfBoundsJSON), as: UTF8.self)

        let badArchives: [(expectedField: String, json: String)] = [
            ("customTemplates", #"{"app":"Rapto","format":1,"settings":{},"customTemplates":\#(escapedEmptyZones)}"#),
            ("customTemplates", #"{"app":"Rapto","format":1,"settings":{},"customTemplates":\#(escapedZeroWidth)}"#),
            ("customTemplates", #"{"app":"Rapto","format":1,"settings":{},"customTemplates":\#(escapedOutOfBounds)}"#),
            ("customTemplates", #"{"app":"Rapto","format":1,"settings":{},"customTemplates":"[{}]"}"#),
            ("customTemplates", #"{"app":"Rapto","format":1,"settings":{},"customTemplates":"{}"}"#),
            ("customTemplates", #"{"app":"Rapto","format":1,"settings":{},"customTemplates":123}"#),
            ("windowGap", #"{"app":"Rapto","format":1,"settings":{"windowGap":"oops"}}"#),
            ("windowGap", #"{"app":"Rapto","format":1,"settings":{"windowGap":null}}"#),
            ("windowGap", #"{"app":"Rapto","format":1,"settings":{"windowGap":-4}}"#),
            ("windowGap", #"{"app":"Rapto","format":1,"settings":{"windowGap":true}}"#),
            ("showsSpaceBar", #"{"app":"Rapto","format":1,"settings":{"showsSpaceBar":"yes"}}"#),
            ("showsSpaceBar", #"{"app":"Rapto","format":1,"settings":{"showsSpaceBar":1}}"#),
            ("snapBackEnabled", #"{"app":"Rapto","format":1,"settings":{"snapBackEnabled":"yes"}}"#),
            ("ignoredApps", #"{"app":"Rapto","format":1,"settings":{"ignoredApps":[123]}}"#),
            ("focusModeZone", #"{"app":"Rapto","format":1,"settings":{"focusModeZone":{"x":"bad"}}}"#),
            ("highlightColor", #"{"app":"Rapto","format":1,"settings":{"highlightColor":{"$data":"***"}}}"#),
            ("templateHotkeys", #"{"app":"Rapto","format":1,"settings":{"templateHotkeys":{"$json":"{broken"}}}"#)
        ]

        for entry in badArchives {
            do {
                _ = try SettingsBackup.read(Data(entry.json.utf8))
                Issue.record("Expected SettingsBackup.read to fail for field '\(entry.expectedField)'")
            } catch let error as SettingsBackup.ImportError {
                guard case .invalidField(let field, _) = error else {
                    Issue.record("Expected .invalidField for '\(entry.expectedField)', got \(error)")
                    continue
                }
                #expect(field == entry.expectedField)
            }
        }
    }

    @Test("Export distinguishes missing file, read failure, and corrupted custom layouts")
    func exportHandlesAllThreeTemplatesFileStates() throws {
        // 1. Missing file (fresh install): succeeds with "[]"
        try withStore { source, templatesFile in
            let data = try SettingsBackup.export(from: source, templatesFile: templatesFile, appVersion: "6.9")
            let archive = try SettingsBackup.read(data)
            #expect(archive.customTemplates == Data("[]".utf8))
        }

        // 2. Unreadable file (directory at custom_templates.json): throws unreadableCustomTemplates
        try withStore { source, templatesFile in
            try FileManager.default.createDirectory(at: templatesFile, withIntermediateDirectories: true)
            do {
                _ = try SettingsBackup.export(from: source, templatesFile: templatesFile, appVersion: "6.9")
                Issue.record("Expected export to fail when custom_templates.json cannot be read")
            } catch let error as SettingsBackup.ExportError {
                guard case .unreadableCustomTemplates(let path, _) = error else {
                    Issue.record("Expected .unreadableCustomTemplates, got \(error)")
                    return
                }
                #expect(path == templatesFile.path)
            }
        }

        // 3. Corrupted JSON or invalid layout array: throws invalidCustomTemplates
        for badContent in ["{broken json", "{}", "[{}]"] {
            try withStore { source, templatesFile in
                try FileManager.default.createDirectory(at: templatesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(badContent.utf8).write(to: templatesFile)
                do {
                    _ = try SettingsBackup.export(from: source, templatesFile: templatesFile, appVersion: "6.9")
                    Issue.record("Expected export to reject '\(badContent)'")
                } catch let error as SettingsBackup.ExportError {
                    guard case .invalidCustomTemplates(let path, _) = error else {
                        Issue.record("Expected .invalidCustomTemplates for '\(badContent)', got \(error)")
                        return
                    }
                    #expect(path == templatesFile.path)
                }
            }
        }
    }

    #if !RAPTO_HEADLESS_TESTS
    @Test("Applying a layout with zero zones is refused cleanly with grouping on and off")
    @MainActor
    func applyEmptyZoneTemplateDoesNotCrash() {
        let appState = AppState()
        let emptyTemplate = GridTemplate(name: "Empty", icon: "square", zones: [])
        appState.customTemplates.append(emptyTemplate)
        guard let screen = NSScreen.screens.first else { return }

        for grouping in [true, false] {
            appState.isGroupingEnabled = grouping
            appState.selectTemplate(emptyTemplate)
            #expect(appState.selectedTemplate?.id != emptyTemplate.id)

            appState.applyTemplateToScreen(template: emptyTemplate, screen: screen)
            appState.applyTemplateDirectly(templateID: emptyTemplate.id)
            appState.placeWindows([], in: emptyTemplate, on: screen, slotFrames: [])
        }
    }
    #endif
}
