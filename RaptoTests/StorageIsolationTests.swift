import CoreGraphics
import Foundation
import Testing
@testable import Rapto

@MainActor
@Suite("Custom layout and settings backup storage")
struct StorageIsolationTests {
    private let files = FileManager.default
    private let releaseLayout = GridTemplate(name: "Release", icon: "rectangle", zones: PredefinedTemplates.quarters.zones)
    private let debugLayout = GridTemplate(name: "Debug", icon: "rectangle", zones: PredefinedTemplates.halvesVertical.zones)

    private func withStorage(_ body: (RaptoStoragePaths, RaptoStoragePaths, UserDefaults) throws -> Void) rethrows {
        let store = TestDefaults(prefix: "rapto.storage")
        let root = URL(fileURLWithPath: store.name, isDirectory: true)
        defer {
            store.remove()
            try? files.removeItem(at: root)
        }
        try body(
            RaptoStoragePaths(applicationSupport: root, build: .release),
            RaptoStoragePaths(applicationSupport: root, build: .debug),
            store.defaults
        )
    }

    @Test("The test host uses the build's own backup folder under a temporary root")
    func testHostDirectory() {
        let backups = SettingsBackupPanels.safetyCopiesDirectory
        #expect(backups.lastPathComponent == "Settings Backups")
        #if DEBUG
        #expect(backups.deletingLastPathComponent().lastPathComponent == "Rapto Debug")
        #else
        #expect(backups.deletingLastPathComponent().lastPathComponent == "Rapto")
        #endif
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL
        #expect(backups.standardizedFileURL.path.hasPrefix(temporary.path + "/"))
    }

    @Test("A test layout manager cannot save positions to the app or to another test")
    func layoutSnapshotsStayLocal() throws {
        let screens = ScreenManager(startMonitoring: false)
        let first = WindowLayoutManager(screenManager: screens)
        let second = WindowLayoutManager(screenManager: screens)
        try #require(first.storageDefaults !== UserDefaults.standard)
        try #require(second.storageDefaults !== first.storageDefaults)
        let screen = "test-display"
        let space = "default-space"
        let key = WindowLayoutManager.storageKey(forSpaceID: space, screenID: screen)
        let before = UserDefaults.standard.data(forKey: key)
        let frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        let window = WindowInfo(windowID: 901, ownerPID: 900, title: "", ownerName: "Example", frame: frame)
        let slot = Slot(id: debugLayout.zones[0].id, index: 0, frame: frame, windows: [window])
        first.setLayoutWithSlots(template: debugLayout, slots: [slot], forScreenID: screen, spaceID: space)
        first.saveLayoutInfo(forSpaceID: space, screenID: screen)
        first.saveManualLayout(forSpaceID: space, screenID: screen)
        #expect(first.storageDefaults.data(forKey: key) != nil)
        #expect(second.storageDefaults.data(forKey: key) == nil)
        #expect(first.loadManualLayout(forSpaceID: space, screenID: screen)?.templateID == debugLayout.id)
        #expect(second.loadManualLayout(forSpaceID: space, screenID: screen) == nil)
        #expect(UserDefaults.standard.data(forKey: key) == before)
    }

    #if !RAPTO_HEADLESS_TESTS
    @Test("Setting a display limit preserves the isolated default mode and layout")
    func newDesktopDefaults() throws {
        let app = AppState(startServices: false)
        try #require(app.layoutManager.storageDefaults !== UserDefaults.standard)
        let screen = app.screenManager.activeScreen()
        let screenID = app.screenManager.identifier(for: screen)
        let spaceID = app.spaceID(for: screen)
        app.isPaused = true
        app.defaultModeForNewSpaces = .manualAssignment
        app.defaultTemplateForNewSpaces = debugLayout.id
        app.setAutoTilingMaxWindows(4, forScreenID: screenID)
        #expect(app.mode(for: screen) == .manualAssignment)
        #expect(app.configuration(forSpaceID: spaceID, screenID: screenID).templateID == debugLayout.id)
    }

    @Test("Changing desktop modes in a test never replaces the working app's preferences")
    func modeChangesStayLocal() throws {
        let app = AppState(startServices: false)
        let defaults = app.layoutManager.storageDefaults
        try #require(defaults !== UserDefaults.standard)
        let before = UserDefaults.standard.data(forKey: "screenConfigurations_v1")
        let screen = app.screenManager.activeScreen()
        let screenID = app.screenManager.identifier(for: screen)
        let spaceID = app.spaceID(for: screen)
        let key = ConfigurationKey.make(spaceID: spaceID, screenID: screenID)
        app.isPaused = true
        for mode in [TilingMode.dragSnap, .manualAssignment, .autoTiling] {
            app.setMode(mode, for: screen)
            #expect(ScreenConfigurationStorage.load(from: defaults)[key]?.mode == mode)
        }
        app.setAutoTilingMaxWindows(3, forScreenID: screenID)
        app.setDragSnapTemplate(debugLayout, forSpaceKey: spaceID, screenID: screenID)
        let saved = try #require(ScreenConfigurationStorage.load(from: defaults)[key])
        #expect(saved.autoTilingMaxWindows == 3)
        #expect(saved.dragSnapTemplateID == debugLayout.id)
        let other = AppState(startServices: false)
        other.loadScreenConfigurations()
        #expect(other.screenConfigurations.isEmpty)
        #expect(UserDefaults.standard.data(forKey: "screenConfigurations_v1") == before)
    }

    @Test("An injected preferences store supplies the defaults and receives changes after setup")
    func injectedDesktopPreferences() throws {
        let fixture = TestDefaults(prefix: "rapto.desktop")
        defer { fixture.remove() }
        let app = AppState(startServices: false)
        let original = app.layoutManager.storageDefaults
        try #require(original !== UserDefaults.standard)
        let before = UserDefaults.standard.data(forKey: "screenConfigurations_v1")
        let hiddenBefore = UserDefaults.standard.stringArray(forKey: AppState.hiddenStandardTemplatesKey)
        let template = PredefinedTemplates.halvesVertical
        fixture.defaults.set(TilingMode.manualAssignment.rawValue, forKey: "defaultModeForNewSpaces")
        fixture.defaults.set(template.id.uuidString, forKey: "defaultTemplateForNewSpaces")
        app.layoutManager.storageDefaults = fixture.defaults
        let display = app.screenManager.activeScreen()
        let screen = app.screenManager.identifier(for: display)
        let desktop = app.spaceID(for: display)
        #expect(app.mode(for: display) == .manualAssignment)
        let config = app.configuration(forSpaceID: desktop, screenID: screen)
        #expect(config.mode == .manualAssignment)
        #expect(config.templateID == template.id)
        app.setDragSnapTemplate(debugLayout, forSpaceKey: desktop, screenID: screen)
        app.hideStandardTemplate(template)
        let key = ConfigurationKey.make(spaceID: desktop, screenID: screen)
        #expect(ScreenConfigurationStorage.load(from: fixture.defaults)[key]?.dragSnapTemplateID == debugLayout.id)
        #expect(fixture.defaults.stringArray(forKey: AppState.hiddenStandardTemplatesKey) == [template.id.uuidString])
        #expect(ScreenConfigurationStorage.load(from: original).isEmpty)
        #expect(UserDefaults.standard.data(forKey: "screenConfigurations_v1") == before)
        #expect(UserDefaults.standard.stringArray(forKey: AppState.hiddenStandardTemplatesKey) == hiddenBefore)
    }
    #endif

    @Test("Debug starts empty and its saves and recovery copies leave Release intact")
    func independentLayoutFiles() throws {
        try withStorage { release, debug, _ in
            #expect(release.directory.lastPathComponent == "Rapto")
            #expect(debug.directory.lastPathComponent == "Rapto Debug")
            let original = CustomTemplateStorage(paths: release)
            try original.saveTemplates([releaseLayout])
            let originalBytes = try Data(contentsOf: release.templatesFile)
            let originalBackup = release.templatesFile.appendingPathExtension("backup")
            try originalBytes.write(to: originalBackup)

            let development = CustomTemplateStorage(paths: debug)
            #expect(development.loadTemplates().isEmpty)
            try development.saveTemplates([debugLayout])
            #expect(original.loadTemplates() == [releaseLayout])
            #expect(development.loadTemplates() == [debugLayout])
            let broken = Data("invalid".utf8)
            try broken.write(to: debug.templatesFile)
            #expect(development.loadTemplates().isEmpty)
            #expect(try Data(contentsOf: debug.templatesFile.appendingPathExtension("backup")) == broken)
            #expect(try Data(contentsOf: release.templatesFile) == originalBytes)
            #expect(try Data(contentsOf: originalBackup) == originalBytes)
        }
    }

    @Test("Importing from Settings or waiting for the CLI restart blocks another import before file access")
    func importDuringRestart() throws {
        try withStorage { _, paths, defaults in
            let app = AppState(startServices: false)
            let source = paths.directory.appendingPathComponent("Settings.json")
            let request = RaptoCommand.configImport(path: source.path)
            app.settingsImportState = .importing
            let busy = RaptoCommandExecutor.execute(request, appState: app)
            #expect(!busy.ok && busy.stderr.contains("in progress"))
            app.settingsImportState = .idle
            let failed = RaptoCommandExecutor.execute(request, appState: app)
            #expect(!failed.ok && failed.stderr.contains("Could not import settings"))
            #expect(app.settingsImportState == .idle)

            try files.createDirectory(at: paths.directory, withIntermediateDirectories: true)
            defaults.set(12, forKey: "windowGap")
            try SettingsBackupPanels.exportData(from: defaults, paths: paths).write(to: source)
            defaults.set(4, forKey: "windowGap")
            var restarts = 0
            let first = RaptoCommandExecutor.executeConfigImport(path: source.path, appState: app,
                                                                defaults: defaults, paths: paths) {
                #expect(app.settingsImportState == .awaitingRestart)
                restarts += 1
            }
            try #require(first.ok && restarts == 1)
            try files.removeItem(at: source)
            let before = try files.contentsOfDirectory(atPath: paths.safetyCopiesDirectory.path)
            #expect(before.count == 1)
            for command in [request, .configExport(path: source.path)] {
                let retry = RaptoCommandExecutor.execute(command, appState: app)
                #expect(!retry.ok && retry.exitCode == 1 && retry.stderr.contains("restart"))
            }
            #expect(!files.fileExists(atPath: source.path))
            #expect(try files.contentsOfDirectory(atPath: paths.safetyCopiesDirectory.path) == before)
            #expect(defaults.integer(forKey: "windowGap") == 12)
            #expect(app.settingsImportState == .awaitingRestart)
            #expect(RaptoCommandExecutor.execute(.help, appState: app).ok)
            #expect(AppState(startServices: false).settingsImportState == .idle)
        }
    }

    @Test("A failed backup leaves settings intact and a retry can still import")
    func retryAfterBackupFailure() throws {
        try withStorage { _, paths, defaults in
            try files.createDirectory(at: paths.directory, withIntermediateDirectories: true)
            let source = paths.directory.appendingPathComponent("Settings.json")
            defaults.set(12, forKey: "windowGap")
            try SettingsBackupPanels.exportData(from: defaults, paths: paths).write(to: source)
            defaults.set(4, forKey: "windowGap")
            let blocker = Data("not a folder".utf8)
            try blocker.write(to: paths.safetyCopiesDirectory)
            let app = AppState(startServices: false)
            var restarts = 0
            @MainActor func attempt() -> RaptoControlResponse {
                RaptoCommandExecutor.executeConfigImport(path: source.path, appState: app,
                                                         defaults: defaults, paths: paths) { restarts += 1 }
            }
            #expect(!attempt().ok)
            #expect(restarts == 0 && app.settingsImportState == .idle)
            #expect(defaults.integer(forKey: "windowGap") == 4)
            #expect(try Data(contentsOf: paths.safetyCopiesDirectory) == blocker)
            try files.removeItem(at: paths.safetyCopiesDirectory)
            #expect(attempt().ok)
            #expect(restarts == 1 && app.settingsImportState == .awaitingRestart)
            #expect(defaults.integer(forKey: "windowGap") == 12)
        }
    }

    @Test("Same-second imports keep separate backups and can restore the first one")
    func rapidImports() throws {
        try withStorage { _, paths, defaults in
            try files.createDirectory(at: paths.directory, withIntermediateDirectories: true)
            let source = paths.directory.appendingPathComponent("Settings.json")
            @MainActor func archive(_ gap: Int) throws -> Data {
                defaults.set(gap, forKey: "windowGap")
                return try SettingsBackupPanels.exportData(from: defaults, paths: paths)
            }
            let first = try archive(12)
            let second = try archive(20)
            defaults.set(4, forKey: "windowGap")
            let date = Date()
            @MainActor func apply(_ url: URL) throws {
                _ = try SettingsBackupPanels.importSettingsFileSilently(from: url, defaults: defaults, paths: paths, date: date)
            }
            try first.write(to: source)
            try apply(source)
            let directory = paths.safetyCopiesDirectory
            let original = try #require(files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
            let stem = original.deletingPathExtension().lastPathComponent
            #expect(stem.hasPrefix("Before Import ") && !stem.contains("("))
            let bytes = try Data(contentsOf: original)
            try second.write(to: source)
            try apply(source)
            #expect(try Data(contentsOf: original) == bytes)
            #expect(defaults.integer(forKey: "windowGap") == 20)
            try apply(original)
            #expect(defaults.integer(forKey: "windowGap") == 4)
            #expect(try files.contentsOfDirectory(atPath: directory.path).count == 3)
            for (suffix, gap) in [("", 4), (" (2)", 12), (" (3)", 20)] {
                let file = directory.appendingPathComponent("\(stem)\(suffix).json")
                #expect(try SettingsBackup.read(Data(contentsOf: file)).settings["windowGap"] as? Int == gap)
            }
        }
    }

    @Test("Same-second numbering continues past ten when rotation has removed the original name")
    func numberedRotation() throws {
        try withStorage { _, paths, defaults in
            let directory = paths.safetyCopiesDirectory
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let source = paths.directory.appendingPathComponent("Settings.json")
            try SettingsBackupPanels.exportData(from: defaults, paths: paths).write(to: source)
            let date = Date()
            @MainActor func backup(_ gap: Int) throws {
                defaults.set(gap, forKey: "windowGap")
                _ = try SettingsBackupPanels.importSettingsFileSilently(from: source, defaults: defaults, paths: paths, date: date)
            }
            try backup(1)
            let original = try #require(files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
            let stem = original.deletingPathExtension().lastPathComponent
            let link = directory.appendingPathComponent("\(stem) (2).json")
            try files.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: original.path)
            let missing = paths.directory.appendingPathComponent("missing.json")
            try files.createSymbolicLink(at: link, withDestinationURL: missing)
            let note = directory.appendingPathComponent("\(stem) (01).json")
            let bytes = Data("keep".utf8)
            try bytes.write(to: note)
            for number in 3...12 {
                try backup(number)
                let file = directory.appendingPathComponent("\(stem) (\(number)).json")
                // Force numeric ordering to break ties in file creation times.
                try files.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: file.path)
            }
            #expect(try files.destinationOfSymbolicLink(atPath: link.path) == missing.path)
            #expect(!files.fileExists(atPath: missing.path))
            #expect(try Data(contentsOf: note) == bytes)
            #expect(try files.contentsOfDirectory(atPath: directory.path).count == 7)
            for number in 8...12 {
                let file = directory.appendingPathComponent("\(stem) (\(number)).json")
                #expect(try SettingsBackup.read(Data(contentsOf: file)).settings["windowGap"] as? Int == number)
            }
        }
    }

    @Test("Rotation ignores unrelated files, folders and symlinks and always keeps the latest write")
    func rotateOnlyBackups() throws {
        try withStorage { _, paths, defaults in
            let directory = paths.safetyCopiesDirectory
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let folder = directory.appendingPathComponent("Before Import 2000-01-01 00.00.00.json")
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            let note = directory.appendingPathComponent("Before Import 2000-01-02 00.00.00 notes.json")
            let bytes = Data("keep".utf8)
            try bytes.write(to: note)
            let link = directory.appendingPathComponent("Before Import 2000-01-03 00.00.00.json")
            try files.createSymbolicLink(at: link, withDestinationURL: note)
            for day in 1...5 {
                try bytes.write(to: directory.appendingPathComponent("Before Import 2099-01-0\(day) 00.00.00.json"))
            }
            let source = paths.directory.appendingPathComponent("Settings.json")
            try SettingsBackupPanels.exportData(from: defaults, paths: paths).write(to: source)
            defaults.set(4, forKey: "windowGap")
            _ = try SettingsBackupPanels.importSettingsFileSilently(from: source, defaults: defaults, paths: paths,
                                                                    date: Date(timeIntervalSince1970: 1_700_000_000))
            #expect(files.fileExists(atPath: folder.path))
            #expect(try Data(contentsOf: note) == bytes)
            #expect(try files.destinationOfSymbolicLink(atPath: link.path) == note.path)
            let names = try files.contentsOfDirectory(atPath: directory.path)
            #expect(names.count == 8)
            #expect(!names.contains("Before Import 2099-01-01 00.00.00.json"))
            let latest = try #require(names.first { $0.hasPrefix("Before Import 2023-") })
            let data = try Data(contentsOf: directory.appendingPathComponent(latest))
            #expect(try SettingsBackup.read(data).settings["windowGap"] as? Int == 4)
            _ = try SettingsBackupPanels.importSettingsFileSilently(from: source, defaults: defaults, paths: paths,
                                                                    date: Date(timeIntervalSince1970: 1_700_000_001))
            let remaining = try files.contentsOfDirectory(atPath: directory.path)
            #expect(remaining.count == 8)
            #expect(remaining.contains(latest))
            #expect(!remaining.contains("Before Import 2099-01-02 00.00.00.json"))
            #expect(try Data(contentsOf: directory.appendingPathComponent(latest)) == data)
        }
    }

    @Test("Import backs up the active build and rotates only its five most recent copies")
    func importAndRotation() throws {
        try withStorage { release, debug, defaults in
            let original = CustomTemplateStorage(paths: release)
            let development = CustomTemplateStorage(paths: debug)
            try original.saveTemplates([releaseLayout])
            try development.saveTemplates([debugLayout])
            let originalBytes = try Data(contentsOf: release.templatesFile)
            let names = (1...5).map { "Before Import 2000-01-0\($0) 00.00.00.json" }
            for paths in [release, debug] {
                try files.createDirectory(at: paths.safetyCopiesDirectory, withIntermediateDirectories: true)
                for name in names {
                    try Data(name.utf8).write(to: paths.safetyCopiesDirectory.appendingPathComponent(name))
                }
            }
            let source = debug.directory.appendingPathComponent("Settings.json")
            defaults.set(8, forKey: "windowGap")
            try SettingsBackupPanels.exportData(from: defaults, paths: release).write(to: source)
            defaults.set(24, forKey: "windowGap")
            _ = try SettingsBackupPanels.importSettingsFileSilently(from: source, defaults: defaults, paths: debug)
            #expect(defaults.integer(forKey: "windowGap") == 8)
            #expect(development.loadTemplates() == [releaseLayout])
            let copies = try files.contentsOfDirectory(atPath: debug.safetyCopiesDirectory.path).sorted()
            #expect(copies.count == 5)
            #expect(Array(copies.dropLast()) == Array(names.dropFirst()))
            let newest = try #require(copies.last)
            let data = try Data(contentsOf: debug.safetyCopiesDirectory.appendingPathComponent(newest))
            let saved = try SettingsBackup.read(data)
            #expect(saved.settings["windowGap"] as? Int == 24)
            let layouts = try #require(saved.customTemplates)
            #expect(try JSONDecoder().decode([GridTemplate].self, from: layouts) == [debugLayout])
            #expect(try Data(contentsOf: release.templatesFile) == originalBytes)
            #expect(try files.contentsOfDirectory(atPath: release.safetyCopiesDirectory.path).sorted() == names)
            for name in names {
                let url = release.safetyCopiesDirectory.appendingPathComponent(name)
                #expect(try Data(contentsOf: url) == Data(name.utf8))
            }
        }
    }

    @Test("Only Release migrates layouts from GridSnap")
    func releaseOwnsLegacyLayouts() throws {
        try withStorage { release, debug, _ in
            let legacy = try #require(release.legacyDirectory)
            #expect(legacy.lastPathComponent == "GridSnap")
            try CustomTemplateStorage(storageDirectory: legacy).saveTemplates([releaseLayout])
            let development = CustomTemplateStorage(paths: debug)
            #expect(development.loadTemplates().isEmpty)
            #expect(files.fileExists(atPath: legacy.path))
            #expect(!files.fileExists(atPath: release.directory.path))
            try development.saveTemplates([debugLayout])
            #expect(CustomTemplateStorage(paths: release).loadTemplates() == [releaseLayout])
            #expect(!files.fileExists(atPath: legacy.path))
            #expect(development.loadTemplates() == [debugLayout])
        }
    }

    @Test("A directory created for the Debug control socket does not block Release migration", arguments: [false, true])
    func legacyMigrationAfterDebugLaunch(socketPresent: Bool) throws {
        try withStorage { release, _, _ in
            let legacy = try #require(release.legacyDirectory)
            try CustomTemplateStorage(storageDirectory: legacy).saveTemplates([releaseLayout])
            try files.createDirectory(at: release.directory, withIntermediateDirectories: true)
            let socket = release.directory.appendingPathComponent("control-debug.sock")
            if socketPresent {
                try Data("socket".utf8).write(to: socket)
                try Data().write(to: release.directory.appendingPathComponent(".DS_Store"))
            }
            #expect(CustomTemplateStorage(paths: release).loadTemplates() == [releaseLayout])
            if socketPresent { #expect(try Data(contentsOf: socket) == Data("socket".utf8)) }
        }
    }

    @Test("Migration resumes after moving the layouts but before moving the safety copies")
    func interruptedMigration() throws {
        try withStorage { release, _, _ in
            let old = RaptoStoragePaths(directory: try #require(release.legacyDirectory))
            try files.createDirectory(at: old.safetyCopiesDirectory, withIntermediateDirectories: true)
            let copy = "Before Import 2000-01-01 00.00.00.json"
            let data = Data("previous settings".utf8)
            try data.write(to: old.safetyCopiesDirectory.appendingPathComponent(copy))
            try data.write(to: old.templatesFile.appendingPathExtension("backup"))
            try CustomTemplateStorage(storageDirectory: release.directory).saveTemplates([releaseLayout])
            #expect(CustomTemplateStorage(paths: release).loadTemplates() == [releaseLayout])
            #expect(try Data(contentsOf: release.safetyCopiesDirectory.appendingPathComponent(copy)) == data)
            #expect(try Data(contentsOf: release.templatesFile.appendingPathExtension("backup")) == data)
        }
    }

    @Test("Existing Release data takes priority over an old GridSnap folder")
    func existingReleaseWins() throws {
        try withStorage { release, _, _ in
            let old = CustomTemplateStorage(storageDirectory: try #require(release.legacyDirectory))
            try old.saveTemplates([debugLayout])
            try CustomTemplateStorage(storageDirectory: release.directory).saveTemplates([releaseLayout])
            #expect(CustomTemplateStorage(paths: release).loadTemplates() == [releaseLayout])
            #expect(old.loadTemplates() == [debugLayout])
        }
    }
}
