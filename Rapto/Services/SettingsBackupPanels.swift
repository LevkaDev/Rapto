//
//  SettingsBackupPanels.swift
//  Rapto
//
//  The Export and Import buttons in Settings: file panels, the safety copy made
//  before an import, and the restart that loads the imported settings.
//

import AppKit
import Darwin
import UniformTypeIdentifiers

@MainActor
enum SettingsBackupPanels {

    private static let keptSafetyCopies = 5

    static var safetyCopiesDirectory: URL {
        RaptoStoragePaths.current.safetyCopiesDirectory
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    static func exportData(from defaults: UserDefaults = .standard, paths: RaptoStoragePaths = .current) throws -> Data {
        try SettingsBackup.export(from: defaults, templatesFile: paths.templatesFile, appVersion: appVersion)
    }

    /// Validates, backs up current settings, and applies an archive from disk without modal dialogs.
    /// Callers must call `relaunchApp()` right after replying to the user.
    static func importSettingsFileSilently(
        from url: URL, defaults: UserDefaults = .standard, paths: RaptoStoragePaths = .current, date: Date = Date()
    ) throws -> Int {
        let archive = try SettingsBackup.read(Data(contentsOf: url))
        try applyWithSafetyCopy(archive, defaults: defaults, paths: paths, date: date)
        debugLog("SettingsBackup", "Imported \(archive.settings.count) settings via CLI from Rapto \(archive.appVersion)")
        defaults.synchronize()
        return archive.settings.count
    }

    static func relaunchApp() -> Never {
        relaunch()
    }

    // MARK: - Export

    static func exportSettings(canExport: () -> Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Rapto Settings \(dayStamp()).json"
        panel.message = "Saves your settings, shortcuts, layouts and workspaces to one file"
        // A CLI import may have completed while the save panel was open.
        guard panel.runModal() == .OK, let url = panel.url, canExport() else { return }
        do {
            try exportData().write(to: url, options: .atomic)
            debugLog("SettingsBackup", "Exported settings to \(url.lastPathComponent)")
            // The save panel closes without a word, so show the file where it landed
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch let error as SettingsBackup.ExportError {
            showExportErrorAlert(title: "Could Not Save the File", error: error)
        } catch {
            showAlert(title: "Could Not Save the File", message: error.localizedDescription)
        }
    }

    // MARK: - Import

    nonisolated static func canImportSettings(isPaused: Bool) -> Bool {
        !isPaused
    }

    static func importSettings(isPaused: (() -> Bool)? = nil, canImport: () -> Bool = { true }) {
        guard canImportSettings(isPaused: isPaused?() ?? false) else {
            showAlert(title: "Rapto Is Paused", message: "Resume Rapto before importing settings.")
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a settings file exported from Rapto"
        guard panel.runModal() == .OK, let url = panel.url, canImport() else { return }
        guard canImportSettings(isPaused: isPaused?() ?? false) else {
            showAlert(title: "Rapto Is Paused", message: "Resume Rapto before importing settings.")
            return
        }

        let archive: SettingsBackup.Archive
        do {
            archive = try SettingsBackup.read(Data(contentsOf: url))
        } catch {
            showAlert(title: "Could Not Import Settings", message: error.localizedDescription)
            return
        }
        guard confirmImport(of: archive), canImport() else { return }
        guard canImportSettings(isPaused: isPaused?() ?? false) else {
            showAlert(title: "Rapto Is Paused", message: "Resume Rapto before importing settings.")
            return
        }

        do {
            // Nothing else runs between here and the restart, so the running app
            // cannot write its own values over the imported ones
            try applyWithSafetyCopy(archive, defaults: .standard, paths: .current)
        } catch let error as SettingsBackup.ExportError {
            showExportErrorAlert(title: "Could Not Back Up Current Settings", error: error)
            return
        } catch {
            showAlert(title: "Could Not Import Settings", message: error.localizedDescription)
            return
        }
        debugLog("SettingsBackup", "Imported \(archive.settings.count) settings from Rapto \(archive.appVersion), restarting")
        UserDefaults.standard.synchronize()
        relaunch()
    }

    private static func confirmImport(of archive: SettingsBackup.Archive) -> Bool {
        var source = archive.appVersion.isEmpty ? "" : "Saved by Rapto \(archive.appVersion)"
        if let date = archive.exportedAt {
            let when = date.formatted(date: .abbreviated, time: .shortened)
            source = source.isEmpty ? "Saved \(when)" : "\(source), \(when)"
        }
        let alert = NSAlert()
        alert.messageText = "Replace Your Settings?"
        alert.informativeText = [
            source,
            "Your settings, shortcuts, layouts and workspaces will be replaced with the ones in this file. "
                + "Rapto keeps a copy of the current ones and restarts.",
            "Window positions stay on this Mac. Rapto reuses them when the saved and imported Manual layouts match.",
            "If this file comes from another Mac, choose a layout for each desktop after the restart."
        ].filter { !$0.isEmpty }.joined(separator: "\n\n")
        alert.addButton(withTitle: "Import and Restart")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Settings and the CLI must back up the same store they are about to replace.
    private static func applyWithSafetyCopy(
        _ archive: SettingsBackup.Archive, defaults: UserDefaults, paths: RaptoStoragePaths, date: Date = Date()
    ) throws {
        let directory = paths.safetyCopiesDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = try safetyCopies(in: directory)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stamp = formatter.string(from: date)
        // Rotation can leave numbered copies after the unnumbered one is gone.
        let last = previous.filter { $0.stamp == stamp }.map(\.number).max() ?? 0
        try writeSafetyCopy(exportData(from: defaults, paths: paths), in: directory, stamp: stamp, after: last)
        try SettingsBackup.apply(archive, to: defaults, templatesFile: paths.templatesFile)

        // Never prune the copy we just made, even if the clock moved back.
        for old in previous.dropLast(keptSafetyCopies - 1) {
            unlink(old.url.path)
        }
    }

    private struct SafetyCopy {
        let url: URL
        let created: Date
        let stamp: String
        let number: Int
    }

    private static func safetyCopies(in directory: URL) throws -> [SafetyCopy] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .creationDateKey]
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        let filename = #/([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}\.[0-9]{2}\.[0-9]{2})(?: \(([1-9][0-9]*)\))?\.json/#
        let copies = entries.compactMap { url -> SafetyCopy? in
            let name = url.lastPathComponent
            guard name.hasPrefix(safetyCopyPrefix),
                  let match = name.dropFirst(safetyCopyPrefix.count).wholeMatch(of: filename),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink == false,
                  let created = values.creationDate else { return nil }
            let number: Int
            if let suffix = match.2 {
                guard let index = Int(suffix), index > 1 else { return nil }
                number = index
            } else {
                number = 1
            }
            return SafetyCopy(url: url, created: created, stamp: String(match.1), number: number)
        }
        // The local time in a filename can repeat or go backwards at the end of daylight saving time.
        return copies.sorted {
            ($0.created, $0.stamp, $0.number) < ($1.created, $1.stamp, $1.number)
        }
    }

    // Publish only a complete file. An existing name, including a dangling
    // symlink, must never be replaced even if it appeared during the write.
    private static func writeSafetyCopy(_ data: Data, in directory: URL, stamp: String, after last: Int) throws {
        let temporary = directory.appendingPathComponent(".rapto-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: data)
            try file.close()
            var number = last
            while number < Int.max {
                number += 1
                let suffix = number == 1 ? "" : " (\(number))"
                let destination = directory.appendingPathComponent("\(safetyCopyPrefix)\(stamp)\(suffix).json")
                if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
                guard errno == EEXIST else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            throw POSIXError(.EOVERFLOW)
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    private static let safetyCopyPrefix = "Before Import "

    /// Whether an import has left a copy of earlier settings to go back to
    static var hasSafetyCopies: Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: safetyCopiesDirectory.path)) ?? []
        return names.contains { $0.hasPrefix(safetyCopyPrefix) }
    }

    static func showSafetyCopies() {
        NSWorkspace.shared.open(safetyCopiesDirectory)
    }

    // MARK: - Restart

    /// Starts Rapto again once this copy is gone. Leaving without the usual quit keeps
    /// the running app from saving anything on the way out.
    private static func relaunch() -> Never {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Right after an app exits, `open` can fail with -600 while macOS still lists it as running
        let script = "sleep 0.5; for i in 1 2 3 4 5 6 7 8; do /usr/bin/open \"$0\" && exit 0; sleep 0.5; done"
        task.arguments = ["-c", script, Bundle.main.bundlePath]
        try? task.run()
        exit(0)
    }

    private static func dayStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private static func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private static func showExportErrorAlert(title: String, error: SettingsBackup.ExportError) {
        let templatesFile = RaptoStoragePaths.current.templatesFile
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        if FileManager.default.fileExists(atPath: templatesFile.path) {
            alert.addButton(withTitle: "Show File in Finder")
        }
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([templatesFile])
        }
    }
}
