//
//  CLIInstaller.swift
//  Rapto
//
//  Installs or removes a symlink to Rapto's bundled `rapto` command-line binary
//  for users who installed via DMG or Sparkle (Homebrew Cask links it automatically).
//

import AppKit
import Foundation

nonisolated enum CLIInstallState: Equatable, Sendable {
    case installed(linkPath: String)
    case pointsElsewhere(linkPath: String, destination: String)
    case notInstalled(suggestedPath: String)
    case binaryMissing

    var isInstalledForCurrentApp: Bool {
        if case .installed = self { return true }
        return false
    }

    var summary: String {
        switch self {
        case .installed(let path):
            return "CLI installed at \(path)"
        case .pointsElsewhere(let path, let destination):
            return "CLI link at \(path) points to \(destination)"
        case .notInstalled(let path):
            return "CLI not linked yet (can install at \(path))"
        case .binaryMissing:
            return "Bundled CLI binary not present in this build"
        }
    }
}

nonisolated enum CLIInstaller {

    static let defaultCandidateDirectories: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin"
    ]

    static var bundledBinaryURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/rapto")
    }

    static func status(
        bundledBinary: URL = bundledBinaryURL,
        candidateDirectories: [String] = defaultCandidateDirectories,
        fileManager: FileManager = .default
    ) -> CLIInstallState {
        let binaryPath = bundledBinary.standardizedFileURL.path
        guard fileManager.isExecutableFile(atPath: binaryPath) else {
            return .binaryMissing
        }

        // Check if any standard bin directory already links to this app's binary.
        for dir in candidateDirectories {
            let linkPath = (dir as NSString).appendingPathComponent("rapto")
            if let destination = resolvedSymlinkTarget(atPath: linkPath, fileManager: fileManager),
               destination == binaryPath {
                return .installed(linkPath: linkPath)
            }
        }

        // Next check if a link exists pointing to another copy (for example Debug vs Release).
        for dir in candidateDirectories {
            let linkPath = (dir as NSString).appendingPathComponent("rapto")
            if let destination = resolvedSymlinkTarget(atPath: linkPath, fileManager: fileManager) {
                return .pointsElsewhere(linkPath: linkPath, destination: destination)
            }
        }

        let targetDir = preferredInstallDirectory(
            candidateDirectories: candidateDirectories,
            fileManager: fileManager
        )
        return .notInstalled(suggestedPath: (targetDir as NSString).appendingPathComponent("rapto"))
    }

    static func preferredInstallDirectory(
        candidateDirectories: [String] = defaultCandidateDirectories,
        fileManager: FileManager = .default
    ) -> String {
        for dir in candidateDirectories {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: dir, isDirectory: &isDir),
               isDir.boolValue,
               fileManager.isWritableFile(atPath: dir) {
                return dir
            }
        }
        return candidateDirectories.last ?? "/usr/local/bin"
    }

    static func install(
        bundledBinary: URL = bundledBinaryURL,
        candidateDirectories: [String] = defaultCandidateDirectories,
        fileManager: FileManager = .default
    ) -> Result<String, RaptoCommandError> {
        let binaryPath = bundledBinary.standardizedFileURL.path
        guard fileManager.isExecutableFile(atPath: binaryPath) else {
            return .failure(RaptoCommandError("The bundled rapto tool was not found inside this app."))
        }

        let current = status(
            bundledBinary: bundledBinary,
            candidateDirectories: candidateDirectories,
            fileManager: fileManager
        )
        let linkPath: String
        switch current {
        case .installed(let existing):
            return .success(existing)
        case .pointsElsewhere(let existing, _):
            linkPath = existing
        case .notInstalled(let suggested):
            linkPath = suggested
        case .binaryMissing:
            return .failure(RaptoCommandError("The bundled rapto tool was not found inside this app."))
        }

        let dir = (linkPath as NSString).deletingLastPathComponent
        if fileManager.isWritableFile(atPath: dir) {
            do {
                if symlinkOrFileExists(atPath: linkPath, fileManager: fileManager) {
                    try fileManager.removeItem(atPath: linkPath)
                }
                try fileManager.createSymbolicLink(atPath: linkPath, withDestinationPath: binaryPath)
                return .success(linkPath)
            } catch {
                return .failure(RaptoCommandError(error.localizedDescription))
            }
        }

        return runPrivilegedShell("mkdir -p \(shellQuote(dir)) && ln -sf \(shellQuote(binaryPath)) \(shellQuote(linkPath))")
            .map { linkPath }
    }

    static func uninstall(
        bundledBinary: URL = bundledBinaryURL,
        candidateDirectories: [String] = defaultCandidateDirectories,
        fileManager: FileManager = .default
    ) -> Result<String, RaptoCommandError> {
        let current = status(
            bundledBinary: bundledBinary,
            candidateDirectories: candidateDirectories,
            fileManager: fileManager
        )
        let linkPath: String
        switch current {
        case .installed(let existing):
            linkPath = existing
        case .pointsElsewhere(let existing, _):
            linkPath = existing
        case .notInstalled, .binaryMissing:
            return .failure(RaptoCommandError("The rapto command-line link is not installed."))
        }

        let dir = (linkPath as NSString).deletingLastPathComponent
        if fileManager.isWritableFile(atPath: dir) {
            do {
                try fileManager.removeItem(atPath: linkPath)
                return .success(linkPath)
            } catch {
                return .failure(RaptoCommandError(error.localizedDescription))
            }
        }

        return runPrivilegedShell("rm -f \(shellQuote(linkPath))")
            .map { linkPath }
    }

    private static func resolvedSymlinkTarget(atPath path: String, fileManager: FileManager) -> String? {
        guard let dest = try? fileManager.destinationOfSymbolicLink(atPath: path) else {
            return nil
        }
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        return URL(fileURLWithPath: dest, relativeTo: dir).standardizedFileURL.path
    }

    private static func symlinkOrFileExists(atPath path: String, fileManager: FileManager) -> Bool {
        (try? fileManager.attributesOfItem(atPath: path)) != nil
    }

    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func runPrivilegedShell(_ command: String) -> Result<Void, RaptoCommandError> {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"
        var errorDict: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            return .failure(RaptoCommandError("Could not start administrator authorization."))
        }
        _ = script.executeAndReturnError(&errorDict)
        if let errorDict {
            let message = (errorDict[NSAppleScript.errorMessage] as? String) ?? "Authorization failed."
            return .failure(RaptoCommandError(message))
        }
        return .success(())
    }
}
