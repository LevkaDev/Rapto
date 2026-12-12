import Foundation

/// Custom layouts and the copies made before import belong to the same build.
nonisolated struct RaptoStoragePaths: Sendable {
    enum Build {
        case release, debug
    }

    static let current: RaptoStoragePaths = {
        let files = FileManager.default
        let root: URL
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            // A test that forgets to inject a directory must not touch either installed app.
            root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        } else {
            root = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        }
        #if DEBUG
        return RaptoStoragePaths(applicationSupport: root, build: .debug)
        #else
        return RaptoStoragePaths(applicationSupport: root, build: .release)
        #endif
    }()

    let directory: URL
    let legacyDirectory: URL?

    init(applicationSupport: URL, build: Build) {
        switch build {
        case .release:
            directory = applicationSupport.appendingPathComponent("Rapto", isDirectory: true)
            legacyDirectory = applicationSupport.appendingPathComponent("GridSnap", isDirectory: true)
        case .debug:
            directory = applicationSupport.appendingPathComponent("Rapto Debug", isDirectory: true)
            legacyDirectory = nil
        }
    }

    init(directory: URL) {
        self.directory = directory
        legacyDirectory = nil
    }

    var templatesFile: URL { directory.appendingPathComponent("custom_templates.json") }
    var safetyCopiesDirectory: URL { directory.appendingPathComponent("Settings Backups", isDirectory: true) }
}
