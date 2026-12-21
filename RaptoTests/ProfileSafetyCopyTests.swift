//
//  ProfileSafetyCopyTests.swift
//  RaptoTests
//

#if DEBUG
import Foundation
import Testing
@testable import Rapto

@Suite("Profile safety copies")
struct ProfileSafetyCopyTests {
    private let files = FileManager.default

    private func withStore(_ body: (UserDefaults, RaptoStoragePaths) async throws -> Void) async throws {
        let store = TestDefaults(prefix: "rapto.profile.copy")
        let root = URL(fileURLWithPath: store.name, isDirectory: true)
        defer {
            store.remove()
            try? files.removeItem(at: root)
        }
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try await body(store.defaults, RaptoStoragePaths(directory: root))
    }

    @Test("The full original archive can be imported, including binary settings and custom layouts")
    func roundTrip() async throws {
        try await withStore { defaults, paths in
            let binary = Data([0, 0xff, 0x80])
            let json = Data(#"{"number":0.040390624999999958}"#.utf8)
            let layouts = try JSONEncoder().encode([PredefinedTemplates.quarters])
            try layouts.write(to: paths.templatesFile)
            defaults.set(6.0, forKey: "windowGap")
            defaults.set(true, forKey: "highlightActiveWindow")
            defaults.set(binary, forKey: "highlightColor")
            defaults.set(json, forKey: "workspaces.v1")
            defaults.set(["x": 0.1, "width": 1.0], forKey: "focusModeZone")
            defaults.set(["com.example.Test"], forKey: "ignoredApps")

            let source = try ProfileSafetyCopy(defaults: defaults, paths: paths, appVersion: "test")
            let copy = try await source.prepare()
            #expect(copy.isCurrent())
            #expect(copy.url.deletingLastPathComponent().path == paths.safetyCopiesDirectory.appendingPathComponent("Profiles").path)
            let attributes = try files.attributesOfItem(atPath: copy.url.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            let data = try Data(contentsOf: copy.url)
            let archive = try SettingsBackup.read(data)
            #expect(archive.appVersion == "test")
            #expect(archive.customTemplates == layouts)
            #expect(archive.settings["highlightColor"] as? Data == binary)
            #expect(archive.settings["workspaces.v1"] as? Data == json)

            defaults.set(12.0, forKey: "windowGap")
            try Data("[]".utf8).write(to: paths.templatesFile)
            _ = try await SettingsBackupPanels.importSettingsFileSilently(from: copy.url, defaults: defaults, paths: paths)
            #expect(defaults.double(forKey: "windowGap") == 6)
            #expect(defaults.data(forKey: "highlightColor") == binary)
            #expect(defaults.data(forKey: "workspaces.v1") == json)
            #expect(try Data(contentsOf: paths.templatesFile) == layouts)
            #expect(try Data(contentsOf: copy.url) == data)
        }
    }

    @Test("Changes before export or after verification invalidate the snapshot")
    func staleSettings() async throws {
        try await withStore { defaults, paths in
            let original = Data([0xff, 1, 2])
            defaults.set(original, forKey: "highlightColor")
            defaults.set(true, forKey: "showsHints")
            let source = try ProfileSafetyCopy(defaults: defaults, paths: paths)
            defaults.set(0, forKey: "windowGap")
            await #expect(throws: (any Error).self) { try await source.prepare() }
            #expect(!files.fileExists(atPath: paths.safetyCopiesDirectory.path))

            defaults.removeObject(forKey: "windowGap")
            let copy = try await source.prepare()
            #expect(copy.isCurrent())
            defaults.set(false, forKey: "highlightActiveWindow")
            #expect(!copy.isCurrent())
            defaults.removeObject(forKey: "highlightActiveWindow")
            #expect(copy.isCurrent())
            // UserDefaults can coalesce a direct replacement of true with 1.
            defaults.removeObject(forKey: "showsHints")
            defaults.set(1, forKey: "showsHints")
            #expect(!copy.isCurrent())
            defaults.removeObject(forKey: "showsHints")
            defaults.set(true, forKey: "showsHints")
            defaults.set(Data([0xff, 2, 1]), forKey: "highlightColor")
            #expect(!copy.isCurrent())
            defaults.set(original, forKey: "highlightColor")
            #expect(copy.isCurrent())
            try Data("[]".utf8).write(to: paths.templatesFile)
            #expect(!copy.isCurrent())
            #expect(await copy.discard() == nil)
            #expect(!files.fileExists(atPath: copy.url.path))

            let second = try await ProfileSafetyCopy(defaults: defaults, paths: paths).prepare()
            try Data("[]".utf8).write(to: paths.templatesFile, options: .atomic)
            #expect(!second.isCurrent())
        }
    }

    @Test("A damaged, incomplete or oversized export leaves no backup")
    func unusableExport() async throws {
        try await withStore { defaults, paths in
            let broken = Data("[{}]".utf8)
            try broken.write(to: paths.templatesFile)
            await #expect(throws: SettingsBackup.ExportError.self) {
                try await ProfileSafetyCopy(defaults: defaults, paths: paths).prepare()
            }
            #expect(try Data(contentsOf: paths.templatesFile) == broken)
            try Data("[]".utf8).write(to: paths.templatesFile)
            defaults.set(Date(), forKey: "appTheme")
            await #expect(throws: (any Error).self) {
                try await ProfileSafetyCopy(defaults: defaults, paths: paths).prepare()
            }
            defaults.removeObject(forKey: "appTheme")
            // The layouts alone fit. The full archive with JSON headers exceeds the import limit.
            let large = Data("[]".utf8) + Data(repeating: 32, count: SettingsBackup.maxFileSize - 2)
            try large.write(to: paths.templatesFile)
            await #expect(throws: SettingsBackup.ImportError.notASettingsFile) {
                try await ProfileSafetyCopy(defaults: defaults, paths: paths).prepare()
            }
            #expect(!files.fileExists(atPath: paths.safetyCopiesDirectory.path))
            #expect(try Data(contentsOf: paths.templatesFile) == large)
        }
    }

    @Test("A near-limit archive survives a full readback")
    func largeArchive() async throws {
        try await withStore { defaults, paths in
            let layouts = Data("[]".utf8) + Data(repeating: 32, count: 9 * 1024 * 1024)
            try layouts.write(to: paths.templatesFile)
            let copy = try await ProfileSafetyCopy(defaults: defaults, paths: paths).prepare()
            let data = try Data(contentsOf: copy.url)
            #expect(try SettingsBackup.read(data).customTemplates == layouts)
            #expect(copy.isCurrent())
        }
    }

    @Test("Only five completed profile copies rotate, even when timestamps match")
    func retention() async throws {
        try await withStore { defaults, paths in
            let folder = paths.safetyCopiesDirectory.appendingPathComponent("Profiles", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let manual = folder.appendingPathComponent("Before Profile 2000-01-01 00.00.00.000 \(UUID().uuidString).json")
            let link = folder.appendingPathComponent("Before Profile 2000-01-02 00.00.00.000 \(UUID().uuidString).json")
            let nested = folder.appendingPathComponent("Before Profile 2000-01-03 00.00.00.000 \(UUID().uuidString).json")
            let old = paths.safetyCopiesDirectory.appendingPathComponent("Before Import 2000-01-01 00.00.00.json")
            let data = try SettingsBackup.export(from: defaults, templatesFile: paths.templatesFile, appVersion: "test")
            try data.write(to: old)
            try data.write(to: manual)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manual.path)
            try files.createSymbolicLink(at: link, withDestinationURL: old)
            try files.createDirectory(at: nested, withIntermediateDirectories: false)
            let child = nested.appendingPathComponent("keep")
            try data.write(to: child)

            let source = try ProfileSafetyCopy(defaults: defaults, paths: paths)
            // A user copy can inherit the original file's extended attributes.
            let duplicate = try await source.prepare()
            let outside = paths.directory.appendingPathComponent("moved.json")
            try files.moveItem(at: duplicate.url, to: outside)
            try files.copyItem(at: outside, to: duplicate.url)
            var urls: [URL] = []
            for _ in 0..<6 {
                let copy = try await source.prepare()
                urls.append(copy.url)
                #expect(await copy.prune() == nil)
                #expect(files.fileExists(atPath: copy.url.path))
            }
            #expect(Set(urls).count == 6)
            #expect(Set(urls.map { $0.lastPathComponent.split(separator: " ").dropLast().joined(separator: " ") }).count == 1)
            #expect(!files.fileExists(atPath: urls[0].path))
            for url in urls.dropFirst() {
                #expect(files.fileExists(atPath: url.path))
            }
            let cancelled = try await source.prepare()
            #expect(await cancelled.discard() == nil)
            #expect(try files.contentsOfDirectory(atPath: folder.path).count == 9)
            #expect(try Data(contentsOf: duplicate.url) == Data(contentsOf: outside))
            #expect(try files.destinationOfSymbolicLink(atPath: link.path) == old.path)
            for url in [manual, old, child] { #expect(try Data(contentsOf: url) == data) }
        }
    }

    @Test("A redirected backup directory or layouts file cannot redirect the operation")
    func symlinks() async throws {
        try await withStore { defaults, paths in
            let other = paths.directory.appendingPathComponent("elsewhere")
            try files.createDirectory(at: other, withIntermediateDirectories: false)
            try files.createSymbolicLink(at: paths.safetyCopiesDirectory, withDestinationURL: other)
            await #expect(throws: (any Error).self) {
                try await ProfileSafetyCopy(defaults: defaults, paths: paths).prepare()
            }
            try files.removeItem(at: paths.safetyCopiesDirectory)
            try files.createDirectory(at: paths.safetyCopiesDirectory, withIntermediateDirectories: false)
            let folder = paths.safetyCopiesDirectory.appendingPathComponent("Profiles")
            try files.createSymbolicLink(at: folder, withDestinationURL: other)
            await #expect(throws: (any Error).self) {
                try await ProfileSafetyCopy(defaults: defaults, paths: paths).prepare()
            }
            #expect(try files.contentsOfDirectory(atPath: other.path).isEmpty)
            try files.removeItem(at: folder)
            let target = other.appendingPathComponent("layouts")
            try Data("[]".utf8).write(to: target)
            try files.createSymbolicLink(at: paths.templatesFile, withDestinationURL: target)
            #expect(throws: (any Error).self) {
                try ProfileSafetyCopy(defaults: defaults, paths: paths)
            }
        }
    }

    @Test("Cancellation stops preparation and a replaced copy is never discarded")
    func cancellation() async throws {
        try await withStore { defaults, paths in
            let source = try ProfileSafetyCopy(defaults: defaults, paths: paths)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await source.prepare()
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(!files.fileExists(atPath: paths.safetyCopiesDirectory.path))
            let copy = try await source.prepare()
            let replacement = Data("keep".utf8)
            try replacement.write(to: copy.url, options: .atomic)
            #expect(!copy.isCurrent())
            #expect(await copy.discard() != nil)
            #expect(await copy.prune() != nil)
            #expect(try Data(contentsOf: copy.url) == replacement)
        }
    }
}
#endif
