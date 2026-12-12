//
//  CLIInstaller.swift
//  Rapto
//
//  Installs or removes a symlink to Rapto's bundled `rapto` command-line binary
//  for users who installed via DMG or Sparkle (Homebrew Cask links it automatically).
//

import AppKit
import Darwin
import Foundation

nonisolated enum CLIInstallConflictKind: Equatable, Sendable {
    case regularFile
    case directory
    case foreignSymlink(destination: String)
    case other
}

nonisolated enum CLIInstallState: Equatable, Sendable {
    case installed(linkPath: String)
    case pointsElsewhere(linkPath: String, destination: String)
    case conflict(linkPath: String, kind: CLIInstallConflictKind)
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
        case .conflict(let path, let kind):
            switch kind {
            case .regularFile:
                return "Cannot install CLI: a file already exists at \(path)"
            case .directory:
                return "Cannot install CLI: a folder already exists at \(path)"
            case .foreignSymlink(let destination):
                return "Cannot install CLI: \(path) links to \(destination)"
            case .other:
                return "Cannot install CLI: another item already exists at \(path)"
            }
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

    private static let raptoBundleNames: Set<String> = [
        "rapto.app",
        "rapto debug.app"
    ]

    private enum PathEntry: Equatable {
        case absent
        case symlink(rawDestination: String, resolvedDestination: String)
        case regularFile
        case directory
        case other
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

        // Scan in PATH order so an earlier conflicting item or link to another copy
        // is surfaced rather than hidden behind a matching link later in PATH.
        for dir in candidateDirectories {
            let linkPath = (dir as NSString).appendingPathComponent("rapto")
            switch inspectEntry(atPath: linkPath, fileManager: fileManager) {
            case .absent:
                continue
            case .symlink(_, let resolved):
                if resolved == binaryPath {
                    return .installed(linkPath: linkPath)
                }
                if isRaptoBinaryPath(resolved, fileManager: fileManager) {
                    return .pointsElsewhere(linkPath: linkPath, destination: resolved)
                }
                return .conflict(linkPath: linkPath, kind: .foreignSymlink(destination: resolved))
            case .regularFile:
                return .conflict(linkPath: linkPath, kind: .regularFile)
            case .directory:
                return .conflict(linkPath: linkPath, kind: .directory)
            case .other:
                return .conflict(linkPath: linkPath, kind: .other)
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

    /// Returns true only for paths belonging to a Rapto app bundle's embedded CLI helper.
    /// Existing bundles are checked via `CFBundleIdentifier`; dangling paths fall back to known bundle names.
    static func isRaptoBinaryPath(_ resolvedPath: String, fileManager: FileManager = .default) -> Bool {
        let url = URL(fileURLWithPath: resolvedPath).standardizedFileURL
        let components = url.pathComponents
        guard components.count >= 4,
              components[components.count - 1] == "rapto",
              components[components.count - 2] == "Helpers",
              components[components.count - 3] == "Contents" else {
            return false
        }

        let appName = components[components.count - 4]
        guard appName.lowercased().hasSuffix(".app") else {
            return false
        }

        let appBundleURL = url
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let infoPlistURL = appBundleURL.appendingPathComponent("Contents/Info.plist")
        if fileManager.fileExists(atPath: infoPlistURL.path) {
            guard let info = NSDictionary(contentsOf: infoPlistURL) as? [String: Any],
                  let bundleID = info["CFBundleIdentifier"] as? String else {
                return false
            }
            return bundleID == "app.rapto.mac"
                || bundleID == "app.rapto.mac.debug"
                || bundleID.hasPrefix("app.rapto.")
        }

        return raptoBundleNames.contains(appName.lowercased())
    }

    static func install(
        bundledBinary: URL = bundledBinaryURL,
        candidateDirectories: [String] = defaultCandidateDirectories,
        replaceExistingRaptoLink: Bool = false,
        fileManager: FileManager = .default,
        beforeWrite: (() -> Void)? = nil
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
        let expectedExisting: (raw: String, resolved: String)?

        switch current {
        case .installed(let existing):
            return .success(existing)
        case .conflict(let existing, let kind):
            return .failure(RaptoCommandError(conflictMessage(atPath: existing, kind: kind)))
        case .binaryMissing:
            return .failure(RaptoCommandError("The bundled rapto tool was not found inside this app."))
        case .notInstalled(let suggested):
            linkPath = suggested
            expectedExisting = nil
        case .pointsElsewhere(let existing, let destination):
            guard replaceExistingRaptoLink else {
                return .failure(RaptoCommandError("An existing Rapto link at \(existing) points to \(destination). Choose Update Link to replace it."))
            }
            guard case .symlink(let raw, let resolved) = inspectEntry(atPath: existing, fileManager: fileManager),
                  resolved == destination,
                  isRaptoBinaryPath(resolved, fileManager: fileManager) else {
                return .failure(RaptoCommandError("The item at \(existing) changed before it could be updated."))
            }
            linkPath = existing
            expectedExisting = (raw: raw, resolved: resolved)
        }

        beforeWrite?()

        let dir = (linkPath as NSString).deletingLastPathComponent
        if fileManager.isWritableFile(atPath: dir) {
            if let expectedExisting {
                return replaceVerifiedSymlink(
                    atPath: linkPath,
                    expectedRawDestination: expectedExisting.raw,
                    expectedResolvedDestination: expectedExisting.resolved,
                    newDestination: binaryPath,
                    fileManager: fileManager
                )
            }
            return createSymlinkWithoutOverwriting(atPath: linkPath, destination: binaryPath)
        }

        guard let command = privilegedInstallShellCommand(
            binaryPath: binaryPath,
            linkPath: linkPath,
            expectedRawTarget: expectedExisting?.raw
        ) else {
            return .failure(RaptoCommandError("Cannot install CLI using a path with unsupported control characters."))
        }

        return runPrivilegedShell(command).map { linkPath }
    }

    static func uninstall(
        bundledBinary: URL = bundledBinaryURL,
        candidateDirectories: [String] = defaultCandidateDirectories,
        fileManager: FileManager = .default,
        beforeWrite: (() -> Void)? = nil
    ) -> Result<String, RaptoCommandError> {
        let binaryPath = bundledBinary.standardizedFileURL.path
        let current = status(
            bundledBinary: bundledBinary,
            candidateDirectories: candidateDirectories,
            fileManager: fileManager
        )

        let linkPath: String
        let expectedResolved: String
        switch current {
        case .installed(let existing):
            linkPath = existing
            expectedResolved = binaryPath
        case .pointsElsewhere(let existing, let destination):
            linkPath = existing
            expectedResolved = destination
        case .conflict(let existing, _):
            return .failure(RaptoCommandError("Cannot remove \(existing) because it is not a Rapto command link."))
        case .notInstalled, .binaryMissing:
            return .failure(RaptoCommandError("The rapto command-line link is not installed."))
        }

        guard case .symlink(let rawTarget, let resolved) = inspectEntry(atPath: linkPath, fileManager: fileManager),
              resolved == expectedResolved,
              resolved == binaryPath || isRaptoBinaryPath(resolved, fileManager: fileManager) else {
            return .failure(RaptoCommandError("The item at \(linkPath) changed before it could be removed."))
        }

        beforeWrite?()

        let dir = (linkPath as NSString).deletingLastPathComponent
        if fileManager.isWritableFile(atPath: dir) {
            guard case .symlink(let liveRaw, let liveResolved) = inspectEntry(atPath: linkPath, fileManager: fileManager),
                  liveRaw == rawTarget,
                  liveResolved == expectedResolved else {
                return .failure(RaptoCommandError("The item at \(linkPath) changed before it could be removed."))
            }
            guard Darwin.unlink(linkPath) == 0 else {
                return .failure(RaptoCommandError(posixErrorMessage(errno, fallback: "Could not remove link at \(linkPath).")))
            }
            return .success(linkPath)
        }

        guard let command = privilegedUninstallShellCommand(
            linkPath: linkPath,
            expectedRawTarget: rawTarget
        ) else {
            return .failure(RaptoCommandError("Cannot remove CLI link using a path with unsupported control characters."))
        }

        return runPrivilegedShell(command).map { linkPath }
    }

    static func privilegedInstallShellCommand(
        binaryPath: String,
        linkPath: String,
        expectedRawTarget: String?
    ) -> String? {
        guard isSafeShellPath(binaryPath), isSafeShellPath(linkPath) else { return nil }
        let dir = (linkPath as NSString).deletingLastPathComponent
        guard isSafeShellPath(dir) else { return nil }

        let qDir = shellQuote(dir)
        let qBinary = shellQuote(binaryPath)
        let qLink = shellQuote(linkPath)

        if let expectedRawTarget {
            guard isSafeShellPath(expectedRawTarget) else { return nil }
            let qExpected = shellQuote(expectedRawTarget)
            let qMsg = shellQuote("Existing rapto link changed before update at \(linkPath).")
            return "if [ ! -L \(qLink) ] || [ \"$(/usr/bin/readlink \(qLink))\" != \(qExpected) ]; then echo \(qMsg) >&2; exit 17; fi && /bin/unlink \(qLink) && /bin/ln -sh \(qBinary) \(qLink)"
        }

        let qMsg = shellQuote("Another item already exists at \(linkPath). Remove or rename it first.")
        return "/bin/mkdir -p \(qDir) && if [ -e \(qLink) ] || [ -L \(qLink) ]; then echo \(qMsg) >&2; exit 17; fi && /bin/ln -sh \(qBinary) \(qLink)"
    }

    static func privilegedUninstallShellCommand(
        linkPath: String,
        expectedRawTarget: String
    ) -> String? {
        guard isSafeShellPath(linkPath), isSafeShellPath(expectedRawTarget) else { return nil }
        let qLink = shellQuote(linkPath)
        let qExpected = shellQuote(expectedRawTarget)
        let qMsg = shellQuote("Refusing to remove unexpected item at \(linkPath).")
        return "if [ ! -L \(qLink) ] || [ \"$(/usr/bin/readlink \(qLink))\" != \(qExpected) ]; then echo \(qMsg) >&2; exit 17; fi && /bin/unlink \(qLink)"
    }

    // MARK: - Helpers

    private static func inspectEntry(atPath path: String, fileManager: FileManager) -> PathEntry {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return .absent
            }
            return .other
        }

        switch st.st_mode & S_IFMT {
        case S_IFLNK:
            guard let raw = try? fileManager.destinationOfSymbolicLink(atPath: path) else {
                return .other
            }
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
            let resolved = URL(fileURLWithPath: raw, relativeTo: dir).standardizedFileURL.path
            return .symlink(rawDestination: raw, resolvedDestination: resolved)
        case S_IFREG:
            return .regularFile
        case S_IFDIR:
            return .directory
        default:
            return .other
        }
    }

    private static func createSymlinkWithoutOverwriting(
        atPath linkPath: String,
        destination: String
    ) -> Result<String, RaptoCommandError> {
        if Darwin.symlink(destination, linkPath) == 0 {
            return .success(linkPath)
        }
        let err = errno
        if err == EEXIST {
            return .failure(RaptoCommandError("Another item already exists at \(linkPath). Remove or rename it first."))
        }
        return .failure(RaptoCommandError(posixErrorMessage(err, fallback: "Could not create link at \(linkPath).")))
    }

    private static func replaceVerifiedSymlink(
        atPath linkPath: String,
        expectedRawDestination: String,
        expectedResolvedDestination: String,
        newDestination: String,
        fileManager: FileManager
    ) -> Result<String, RaptoCommandError> {
        guard case .symlink(let liveRaw, let liveResolved) = inspectEntry(atPath: linkPath, fileManager: fileManager),
              liveRaw == expectedRawDestination,
              liveResolved == expectedResolvedDestination else {
            return .failure(RaptoCommandError("The item at \(linkPath) changed before it could be updated."))
        }

        // Create the replacement symlink next to the existing link and swap atomically.
        // POSIX rename fails with EISDIR if a directory replaced the link in the meantime.
        let dir = (linkPath as NSString).deletingLastPathComponent
        let tempPath = (dir as NSString).appendingPathComponent(".rapto-cli-link-\(UUID().uuidString)")
        guard Darwin.symlink(newDestination, tempPath) == 0 else {
            return .failure(RaptoCommandError(posixErrorMessage(errno, fallback: "Could not stage updated link in \(dir).")))
        }

        guard case .symlink(let finalRaw, let finalResolved) = inspectEntry(atPath: linkPath, fileManager: fileManager),
              finalRaw == expectedRawDestination,
              finalResolved == expectedResolvedDestination else {
            _ = Darwin.unlink(tempPath)
            return .failure(RaptoCommandError("The item at \(linkPath) changed before it could be updated."))
        }

        if Darwin.rename(tempPath, linkPath) == 0 {
            return .success(linkPath)
        }

        let err = errno
        _ = Darwin.unlink(tempPath)
        return .failure(RaptoCommandError(posixErrorMessage(err, fallback: "Could not update link at \(linkPath).")))
    }

    private static func conflictMessage(atPath path: String, kind: CLIInstallConflictKind) -> String {
        switch kind {
        case .regularFile:
            return "Another file already exists at \(path). Remove or rename it first."
        case .directory:
            return "A folder already exists at \(path). Remove or rename it first."
        case .foreignSymlink(let destination):
            return "Another command link at \(path) points to \(destination). Remove or rename it first."
        case .other:
            return "Another item already exists at \(path). Remove or rename it first."
        }
    }

    private static func posixErrorMessage(_ code: Int32, fallback: String) -> String {
        guard let cString = strerror(code) else { return fallback }
        return String(cString: cString)
    }

    private static func isSafeShellPath(_ value: String) -> Bool {
        !value.isEmpty && !value.contains("\0") && !value.contains("\n") && !value.contains("\r")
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
