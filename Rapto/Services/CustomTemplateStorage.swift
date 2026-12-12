//
//  CustomTemplateStorage.swift
//  Rapto
//
//  Handles persistence of custom grid templates.
//

import Foundation
import os.log

private let logger = Logger(subsystem: "app.rapto.mac", category: "CustomTemplateStorage")

class CustomTemplateStorage {
    private let paths: RaptoStoragePaths
    private var storageDirectory: URL { paths.directory }

    init(paths: RaptoStoragePaths = .current) {
        self.paths = paths
        if let legacyDirectory = paths.legacyDirectory {
            moveLegacyDirectoryIfNeeded(from: legacyDirectory)
        }
        createStorageDirectoryIfNeeded()
    }
    
    init(storageDirectory: URL) {
        paths = RaptoStoragePaths(directory: storageDirectory)
    }

    // MARK: - Public Methods
    
    /// Templates that fail to decode are skipped. When any are, or the file can't be read at all,
    /// it is copied to `.backup`, since the next save drops what could not be read.
    func loadTemplates() -> [GridTemplate] {
        let fileURL = paths.templatesFile
        
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            logger.info("No custom templates file found")
            return []
        }
        
        do {
            let data = try Data(contentsOf: fileURL)
            let entries = try JSONDecoder().decode([LossyDecodable<GridTemplate>].self, from: data)
            let templates = entries.compactMap(\.value).filter(\.hasValidZones)
            if templates.count < entries.count {
                // The next save drops the entries that failed; keep the file as it was
                try? data.write(to: fileURL.appendingPathExtension("backup"))
                logger.error("Skipped \(entries.count - templates.count) custom templates that could not be read or had invalid zones")
            }
            logger.info("Loaded \(templates.count) custom templates")
            return templates
        } catch {
            logger.error("Failed to load custom templates: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: fileURL.appendingPathExtension("backup"))
            try? FileManager.default.copyItem(at: fileURL, to: fileURL.appendingPathExtension("backup"))
            return []
        }
    }
    
    func saveTemplates(_ templates: [GridTemplate]) throws {
        let data = try JSONEncoder().encode(templates)
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        try data.write(to: paths.templatesFile, options: .atomic)
        logger.info("Saved \(templates.count) custom templates")
    }

    // MARK: - Private Methods
    
    /// Templates used to live in a folder named after the app's old name
    private func moveLegacyDirectoryIfNeeded(from legacyDirectory: URL) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: legacyDirectory.path) else { return }
        
        do {
            if fileManager.fileExists(atPath: storageDirectory.path) {
                // The Debug CLI socket can create this directory before Release runs.
                // Resume an interrupted move, but never combine conflicting histories.
                let targets = [paths.templatesFile, paths.templatesFile.appendingPathExtension("backup"), paths.safetyCopiesDirectory]
                let remaining = targets.filter {
                    fileManager.fileExists(atPath: legacyDirectory.appendingPathComponent($0.lastPathComponent).path)
                }
                guard !remaining.isEmpty, !remaining.contains(where: { fileManager.fileExists(atPath: $0.path) }) else { return }
                for target in remaining {
                    try fileManager.moveItem(at: legacyDirectory.appendingPathComponent(target.lastPathComponent), to: target)
                }
            } else {
                try fileManager.moveItem(at: legacyDirectory, to: storageDirectory)
            }
            logger.info("Moved custom templates to \(self.storageDirectory.path)")
        } catch {
            logger.error("Failed to move custom templates: \(error.localizedDescription)")
        }
    }
    
    private func createStorageDirectoryIfNeeded() {
        guard !FileManager.default.fileExists(atPath: storageDirectory.path) else { return }
        
        do {
            try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            logger.info("Created storage directory at \(self.storageDirectory.path)")
        } catch {
            logger.error("Failed to create storage directory: \(error.localizedDescription)")
        }
    }
}
