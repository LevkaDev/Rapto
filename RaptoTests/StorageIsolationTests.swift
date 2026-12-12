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
