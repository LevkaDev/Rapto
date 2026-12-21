//
//  ProfileSafetyCopy.swift
//  Rapto
//

#if DEBUG
import Darwin
import Foundation

/// UserDefaults supports concurrent reads. The snapshot contains only immutable
/// property-list values. The caller owns all AppState access on the main actor.
nonisolated struct ProfileSafetyCopy: @unchecked Sendable {
    private let defaults: UserDefaults
    private let paths: RaptoStoragePaths
    private let appVersion: String
    private let date = Date()
    private let settings: [String: Any]
    private let layouts: Version?

    init(
        defaults: UserDefaults, paths: RaptoStoragePaths,
        appVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    ) throws {
        self.defaults = defaults
        self.paths = paths
        self.appVersion = appVersion
        settings = Self.values(in: defaults)
        layouts = try Self.layoutVersion(paths)
    }

    struct Prepared: Sendable {
        let url: URL
        fileprivate let source: ProfileSafetyCopy
        fileprivate let version: Version

        /// Call immediately before applying, without suspending between this check and the edits.
        func isCurrent() -> Bool {
            source.isCurrent() && (try? source.withFolder { isIntact(in: $0) }) == true
        }

        /// A cancelled request never rotates older copies. Cleanup must still run in a cancelled task.
        @concurrent func discard() async -> String? {
            do {
                try source.withFolder { folder in
                    guard isIntact(in: folder), unlinkat(folder, url.lastPathComponent, 0) == 0 else {
                        throw Failure.verification
                    }
                }
                return nil
            } catch {
                return "Could not remove the unused profile backup at \(url.path)."
            }
        }

        @concurrent func prune() async -> String? {
            do {
                try source.withFolder { folder in
                    guard isIntact(in: folder) else { throw Failure.verification }
                    let previous = try ProfileSafetyCopy.ownedCopies(in: folder, excluding: url.lastPathComponent)
                    // Always keep the copy just reported to the caller, even after a clock adjustment.
                    for (name, version) in previous.dropFirst(4) {
                        guard version.matches(in: folder, name: name), unlinkat(folder, name, 0) == 0 else {
                            throw Failure.verification
                        }
                    }
                }
                return nil
            } catch {
                return "Could not finish cleaning up older profile backups in \(url.deletingLastPathComponent().path)."
            }
        }

        private func isIntact(in folder: Int32) -> Bool {
            version.matches(in: folder, name: url.lastPathComponent)
        }
    }

    /// Keep all JSON processing, file contents and durability checks off the main actor.
    /// A structured call preserves cancellation while writing and verifying the copy.
    @concurrent func prepare() async throws -> Prepared {
        try Task.checkCancellation()
        guard isCurrent() else { throw Failure.stale }
        let data = try SettingsBackup.export(
            from: defaults, templatesFile: paths.templatesFile, appVersion: appVersion, date: date
        )
        // Export can skip values it cannot represent. Reject an incomplete or
        // oversized archive before creating even a temporary backup.
        let archive = try SettingsBackup.read(data)
        guard (settings as NSDictionary).isEqual(to: archive.settings) else { throw Failure.incomplete }
        try Task.checkCancellation()
        guard isCurrent() else { throw Failure.stale }
        return try withFolder(create: true) { folder in
            try save(data, in: folder)
        }
    }

    private static func values(in defaults: UserDefaults) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in SettingsBackup.settingKeys { result[key] = defaults.object(forKey: key) }
        return result
    }

    private func isCurrent() -> Bool {
        do {
            guard try Self.layoutVersion(paths) == layouts else { return false }
        } catch { return false }
        return Self.equal(settings, Self.values(in: defaults))
    }

    // NSNumber considers true and 1 equal. Check property-list numeric types
    // as well as values when comparing snapshots of the same defaults store.
    private static func equal(_ original: [String: Any], _ current: [String: Any]) -> Bool {
        guard original.count == current.count else { return false }
        return original.allSatisfy { key, value in
            guard let other = current[key] else { return false }
            if let a = value as? NSNumber, let b = other as? NSNumber {
                return strcmp(a.objCType, b.objCType) == 0 && a == b
            }
            if let a = value as? [String: Any], let b = other as? [String: Any] {
                return equal(a, b)
            }
            return (value as? NSObject)?.isEqual(other) == true
        }
    }

    private static func layoutVersion(_ paths: RaptoStoragePaths) throws -> Version? {
        var info = stat()
        if lstat(paths.directory.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw ioError
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
        if lstat(paths.templatesFile.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw ioError
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        guard info.st_size <= SettingsBackup.maxFileSize else { throw POSIXError(.EFBIG) }
        return Version(info)
    }

    // MARK: - Private files

    private var folderURL: URL { paths.safetyCopiesDirectory.appendingPathComponent("Profiles", isDirectory: true) }

    /// Pin each application-owned directory without following links. All mutations
    /// below Profiles are relative to its descriptor, even if a folder is moved.
    private func withFolder<T>(create: Bool = false, _ body: (Int32) throws -> T) throws -> T {
        if create {
            try FileManager.default.createDirectory(
                at: paths.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }
        func directory(_ name: String, in parent: Int32) throws -> Int32 {
            if create && parent != AT_FDCWD && mkdirat(parent, name, 0o700) != 0 && errno != EEXIST {
                throw Self.ioError
            }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Self.ioError }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
                close(fd)
                throw POSIXError(.EACCES)
            }
            return fd
        }
        let app = try directory(paths.directory.path, in: AT_FDCWD)
        defer { close(app) }
        let backups = try directory(paths.safetyCopiesDirectory.lastPathComponent, in: app)
        defer { close(backups) }
        let folder = try directory(folderURL.lastPathComponent, in: backups)
        defer { close(folder) }
        return try body(folder)
    }

    private static let marker = "app.rapto.profile-copy"

    private static func ownership(of name: String, _ info: stat) -> [UInt8] {
        Array("\(info.st_ino) \(name)".utf8)
    }

    private func save(_ data: Data, in folder: Int32) throws -> Prepared {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        let name = "Before Profile \(formatter.string(from: date)) \(UUID().uuidString).json"
        var entry = ".rapto-\(UUID().uuidString)"
        let fd = openat(folder, entry, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Self.ioError }
        defer { close(fd) }
        do {
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try file.write(contentsOf: data)
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Self.ioError }
            let marked = Self.ownership(of: name, info).withUnsafeBytes {
                fsetxattr(fd, Self.marker, $0.baseAddress, $0.count, 0, XATTR_CREATE)
            }
            guard marked == 0 else { throw Self.ioError }
            try file.synchronize()
            try Task.checkCancellation()
            guard renameatx_np(folder, entry, folder, name, UInt32(RENAME_EXCL)) == 0 else { throw Self.ioError }
            entry = name

            guard fstat(fd, &info) == 0 else { throw Self.ioError }
            let version = Version(info)
            let reader = openat(folder, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard reader >= 0 else { throw Self.ioError }
            defer { close(reader) }
            let saved = FileHandle(fileDescriptor: reader, closeOnDealloc: false)
            guard fstat(reader, &info) == 0, version == Version(info),
                  let bytes = try saved.read(upToCount: data.count + 1), bytes == data else {
                throw Failure.verification
            }
            _ = try SettingsBackup.read(bytes)
            let copy = Prepared(url: folderURL.appendingPathComponent(name), source: self, version: version)
            guard copy.isCurrent() else { throw Failure.stale }
            try Task.checkCancellation()
            return copy
        } catch {
            // Keep the descriptor open through cleanup to distinguish a replacement at this path.
            var ours = stat(), found = stat()
            guard fstat(fd, &ours) == 0, fstatat(folder, entry, &found, AT_SYMLINK_NOFOLLOW) == 0,
                  ours.st_dev == found.st_dev, ours.st_ino == found.st_ino,
                  unlinkat(folder, entry, 0) == 0 else {
                throw Failure.cleanup(error.localizedDescription, folderURL.appendingPathComponent(entry).path)
            }
            throw error
        }
    }

    /// A name alone does not establish ownership. A copied, renamed or manually
    /// created JSON file in this directory must not count against retention.
    private static func ownedCopies(in folder: Int32, excluding current: String) throws -> [(String, Version)] {
        let fd = dup(folder)
        guard fd >= 0 else { throw ioError }
        guard let stream = fdopendir(fd) else {
            close(fd)
            throw ioError
        }
        defer { closedir(stream) }
        var result: [(String, Version)] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw ioError }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            guard name != current, name.hasPrefix("Before Profile "), name.hasSuffix(".json") else { continue }
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw ioError }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_nlink == 1, info.st_mode & 0o777 == 0o600 else { continue }
            let file = openat(folder, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard file >= 0 else { throw ioError }
            defer { close(file) }
            let expected = ownership(of: name, info)
            var buffer = [UInt8](repeating: 0, count: expected.count)
            let count = buffer.withUnsafeMutableBytes {
                fgetxattr(file, marker, $0.baseAddress, $0.count, 0, 0)
            }
            if count < 0 && errno != ENOATTR && errno != ERANGE { throw ioError }
            guard count == expected.count, buffer == expected else { continue }
            result.append((name, Version(info)))
        }
        return result.sorted { $0.1.created > $1.1.created }
    }

    fileprivate struct Version: Equatable, Sendable {
        private let device: dev_t
        private let inode: ino_t
        private let size: off_t
        private let modified: timespec
        private let changed: timespec
        let created: (Int, Int)

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec
            changed = info.st_ctimespec
            created = (info.st_birthtimespec.tv_sec, info.st_birthtimespec.tv_nsec)
        }

        static func == (a: Self, b: Self) -> Bool {
            a.device == b.device && a.inode == b.inode && a.size == b.size &&
                a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec &&
                a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec
        }

        func matches(in folder: Int32, name: String) -> Bool {
            var info = stat()
            return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && self == Version(info)
        }
    }

    private static var ioError: POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private enum Failure: LocalizedError {
        case stale
        case incomplete
        case verification
        case cleanup(String, String)

        var errorDescription: String? {
            switch self {
            case .stale: "Settings, layouts or the backup changed during preparation. Preview the profile again."
            case .incomplete: "Could not back up all current settings. Check for changes or damaged settings."
            case .verification: "Could not verify the saved profile backup."
            case .cleanup(let reason, let path): "\(reason) Could not remove the unfinished copy at \(path)."
            }
        }
    }
}
#endif
