//
//  ConfigFile.swift
//  Rapto
//

import AppKit
import Combine
import CoreServices
import CryptoKit

/// Keeps `config.toml` and the app's settings the same, in both directions.
///
/// The stored preferences stay the only source of truth and the file mirrors them, so
/// nothing is lost when the file is missing, broken or turned off. There is no file until
/// the user creates one in Settings or with `rapto config init`.
///
/// Launch, an edit of the file and a change in the app all end in the same `pass()`. It
/// compares the file with the hash of the text both sides last agreed on: another text means
/// that the user edited the file, the same text means that only the app can have changed.
@MainActor
final class ConfigFile: ObservableObject {
    enum Status: Equatable {
        case off
        case synced
        /// Nothing is wrong, the file is applied later
        case waiting(String)
        /// The file and the app differ until the user acts. Settings are left as they were.
        case problem(String)
    }

    @Published private(set) var status = Status.off

    let url: URL
    private unowned let app: AppState
    private let parse: @Sendable (Data) async throws(TOMLHelper.Failure) -> TOMLNode
    private var defaults: UserDefaults { app.layoutManager.storageDefaults }

    // Local to this Mac, so neither is part of an exported settings file
    private static let enabledKey = "configFileEnabled"
    private static let hashKey = "configFileHash"
    private static let maxSize = TOMLTreeReply.maxInputBytes

    /// What the file said when both sides last agreed. Only lines that differ from it were
    /// edited, so a setting changed in the app meanwhile is not taken back.
    private var agreed: ConfigSettings.Values?
    private var madeSafetyCopy = false
    private var task: Task<Void, Never>?
    private var runsAgain = false
    private var timer: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []
    private var watcher: FolderWatcher?

    nonisolated static var defaultURL: URL {
        #if DEBUG
        let folder = "rapto-debug"
        #else
        let folder = "rapto"
        #endif
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/\(folder)/config.toml")
    }

    init(
        app: AppState, url: URL = ConfigFile.defaultURL,
        parse: @escaping @Sendable (Data) async throws(TOMLHelper.Failure) -> TOMLNode = ConfigFile.parseWithHelper
    ) {
        self.app = app
        self.url = url
        self.parse = parse
    }

    nonisolated static func parseWithHelper(_ data: Data) async throws(TOMLHelper.Failure) -> TOMLNode {
        // The tool blocks its thread, so it must not take one that async code shares
        let result = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { () throws(TOMLHelper.Failure) in try TOMLHelper.parse(data) })
            }
        }
        return try result.get()
    }

    var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    /// A link counts too, even one that leads nowhere.
    var exists: Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

    /// `~/.config/rapto/config.toml`
    var displayPath: String { (url.path as NSString).abbreviatingWithTildeInPath }

    // MARK: - Turning on and off

    /// Called once the app has loaded its settings.
    func start() {
        guard isEnabled else { return }
        observe()
        sync()
    }

    /// Writes a new file with the settings the app has now.
    func create() throws {
        let target = try writableTarget()
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let values = ConfigSettings.values(in: app).filter { !ConfigSettings.isLeftOutOfNewFile($0.key) }
        let text = Data(Self.render(values).utf8)
        try text.write(to: target, options: .atomic)
        defaults.set(true, forKey: Self.enabledKey)
        agree(on: values, text: text)
        observe()
        status = .synced
    }

    /// Starts using a file that is already there: its settings replace the ones in the app.
    func adopt() async {
        defaults.set(true, forKey: Self.enabledKey)
        defaults.removeObject(forKey: Self.hashKey)
        agreed = nil
        observe()
        await syncNow()
    }

    /// The file stays where it is, as it is.
    func turnOff() {
        defaults.removeObject(forKey: Self.enabledKey)
        defaults.removeObject(forKey: Self.hashKey)
        subscriptions = []
        watcher = nil
        timer?.cancel()
        agreed = nil
        status = .off
    }

    // MARK: - When to compare

    private func observe() {
        guard subscriptions.isEmpty else { return }
        // Every setting ends up in the preferences, whichever part of the app changed it
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.settingsChanged() } }
            .store(in: &subscriptions)
        app.$isPaused.dropFirst().removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.sync() } }
            .store(in: &subscriptions)
        if app.startsServices {
            // macOS keeps the login item, not the preferences
            LaunchAtLoginManager.shared.$isEnabled.dropFirst().removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.settingsChanged() } }
                .store(in: &subscriptions)
        }
        watch()
    }

    private func watch() {
        // Dotfiles are often linked, and editors either write into the file or replace it.
        // Watching both folders sees every combination of these.
        let files = Set([url, url.resolvingSymlinksInPath()].map { file in
            // macOS reports real paths, with /private in front where it belongs
            let folder = file.deletingLastPathComponent().path
            guard let real = realpath(folder, nil) else { return file.path }
            defer { free(real) }
            return String(cString: real) + "/" + file.lastPathComponent
        })
        guard watcher?.files != files else { return }
        watcher = FolderWatcher(files: files) { [weak self] in self?.sync() }
    }

    /// Rapto saves preferences all the time. Only a changed setting is worth a look at the file.
    private func settingsChanged() {
        if status == .synced, let agreed, differences(from: agreed).isEmpty { return }
        sync()
    }

    private func sync(after seconds: Double) {
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.sync() }
        }
    }

    func sync() {
        guard isEnabled else { return }
        runsAgain = true
        guard task == nil else { return }
        // The app owns this object and could go away in the middle of a comparison
        task = Task { [app] in
            defer { withExtendedLifetime(app) {} }
            while runsAgain, isEnabled {
                runsAgain = false
                let result = await pass()
                if isEnabled { status = result }
            }
            task = nil
        }
    }

    func syncNow() async {
        sync()
        await task?.value
    }

    // MARK: - Comparing

    private func pass() async -> Status {
        watch()
        guard let text = await readFile() else {
            return .problem(exists ? "Could not read \(displayPath)." : "\(displayPath) was not found. Your settings are unchanged.")
        }
        guard text.count <= Self.maxSize else { return .problem("\(displayPath) is too large.") }
        do {
            if Self.hash(text) != defaults.string(forKey: Self.hashKey) {
                if let status = try await applyFile(text) { return status }
            } else if agreed == nil {
                agreed = try await values(of: text)
            }
            return try await updateFile()
        } catch let problem as ConfigSetting.Problem {
            return .problem(problem.message)
        } catch {
            return .problem("Could not save \(displayPath). \(error.localizedDescription)")
        }
    }

    /// Takes the user's edit over. Nil when the app has it, a status when it has to wait.
    private func applyFile(_ text: Data) async throws -> Status? {
        if let wait = reasonToWait { return wait }
        let file = try await values(of: text)
        guard !changes(in: file).isEmpty else {
            agree(on: file, text: text)
            return nil
        }
        try ConfigSettings.check(changes(in: file), in: app)
        try await makeSafetyCopy()
        // Both sides could change while the copy was written
        if let wait = reasonToWait { return wait }
        guard isEnabled, read() == text else {
            runsAgain = true
            return status
        }
        let changes = changes(in: file)
        try ConfigSettings.apply(changes, in: app)
        agree(on: file, text: text)
        debugLog("ConfigFile", "Applied \(changes.count) settings from the file")
        return nil
    }

    /// Settings can also differ because macOS or the app turned a value down. Then the file
    /// shows what is really in use.
    private func updateFile() async throws -> Status {
        guard var next = agreed, let text = read(), Self.hash(text) == defaults.string(forKey: Self.hashKey) else {
            runsAgain = true
            return status
        }
        let stale = differences(from: next)
        guard !stale.isEmpty else { return .synced }
        next.merge(stale) { $1 }
        guard let edited = try? TOMLTextEdit.replacing(stale, in: text),
              let check = try? await values(of: edited), Self.same(check, next) else {
            let names = stale.keys.sorted().joined(separator: ", ")
            return .problem("Could not update \(names) in \(displayPath). Write each setting as `name = value` on its own line.")
        }
        // An editor may have saved its own text while this one was checked
        guard isEnabled, read() == text else {
            runsAgain = true
            return status
        }
        try write(edited)
        agree(on: next, text: edited)
        return .synced
    }

    private var reasonToWait: Status? {
        if let message = app.settingsRecoveryMessage { return .problem(message) }
        if app.isPaused { return .waiting("Resume Rapto to apply the changes in the file.") }
        guard app.settingsImportState == .idle, !app.profileApplyInProgress, !app.isRecordingShortcut,
              app.isReadyForLivePreferenceSideEffects else {
            sync(after: 2)
            return .waiting("Rapto will apply the changes in the file in a moment.")
        }
        return nil
    }

    private func agree(on values: ConfigSettings.Values, text: Data) {
        agreed = values
        defaults.set(Self.hash(text), forKey: Self.hashKey)
    }

    /// Settings of the file that the app has differently, with the app's values.
    private func differences(from file: ConfigSettings.Values) -> ConfigSettings.Values {
        let current = ConfigSettings.values(in: app)
        return current.filter { path, value in file[path].map { !ConfigSettings.same(path, $0, value) } ?? false }
    }

    /// What the user wants changed.
    private func changes(in file: ConfigSettings.Values) -> ConfigSettings.Values {
        let current = ConfigSettings.values(in: app)
        var changes = file.filter { path, value in
            if let agreed, ConfigSettings.same(path, value, agreed[path]) { return false }
            return !ConfigSettings.same(path, value, current[path])
        }
        // A new style brings its own shortcuts. When nothing but the style was edited they
        // replace the ones listed in the file. In a file from elsewhere the list itself counts.
        if agreed == nil, changes[ConfigSettings.stylePath] != nil,
           changes.keys.contains(where: { $0.hasPrefix(ConfigSettings.shortcutPrefix) && $0 != ConfigSettings.stylePath }) {
            changes.merge(file.filter { $0.key.hasPrefix(ConfigSettings.shortcutPrefix) }) { $1 }
        }
        return changes
    }

    private static func same(_ first: ConfigSettings.Values, _ second: ConfigSettings.Values) -> Bool {
        first.count == second.count && first.allSatisfy { ConfigSettings.same($0.key, $0.value, second[$0.key]) }
    }

    /// The same copy `config apply` makes, once per launch: enough to undo a file that turned
    /// out to be the wrong one.
    private func makeSafetyCopy() async throws {
        guard !madeSafetyCopy else { return }
        guard let paths = app.customTemplateStorage?.paths else {
            throw ConfigSetting.Problem("Could not locate the settings folder, so the file was not applied.")
        }
        app.profileApplyInProgress = true
        defer { app.profileApplyInProgress = false }
        do {
            let copy = try await ProfileSafetyCopy(defaults: defaults, paths: paths).prepare()
            _ = await copy.prune()
            madeSafetyCopy = true
        } catch {
            throw ConfigSetting.Problem("The file was not applied. Could not back up your settings first. \(error.localizedDescription)")
        }
    }

    // MARK: - The text

    private func values(of text: Data) async throws(ConfigSetting.Problem) -> ConfigSettings.Values {
        let root: TOMLNode
        do {
            root = try await parse(text)
        } catch {
            switch error {
            case .rejected(let failure):
                let place = failure.line.map { " Check line \($0)." } ?? ""
                throw ConfigSetting.Problem("\(displayPath) is not valid TOML.\(place) Your settings are unchanged.")
            default:
                throw ConfigSetting.Problem("Could not check \(displayPath). Your settings are unchanged.")
            }
        }
        var values: ConfigSettings.Values = [:]
        func collect(_ node: TOMLNode, _ path: String) throws(ConfigSetting.Problem) {
            if let setting = ConfigSettings.byPath[path] {
                guard setting.kind.normalized(node) != nil else {
                    throw ConfigSetting.Problem("\(path) must be \(setting.kind.expectation).")
                }
                values[path] = node
            } else if case .table(let members) = node {
                for name in members.keys.sorted() { try collect(members[name]!, path.isEmpty ? name : "\(path).\(name)") }
            } else if path == "schema" {
                guard node == .integer(1) else { throw ConfigSetting.Problem("schema must be 1.") }
            } else {
                throw ConfigSetting.Problem("\(path) is not a Rapto setting.")
            }
        }
        try collect(root, "")
        return values
    }

    /// The text of a new file. The order and the sections follow the table of settings.
    static func render(_ values: ConfigSettings.Values) -> String {
        var lines = [
            "# Rapto settings. Save this file and Rapto applies it. Changes you make in",
            "# Rapto are written back here, and your comments stay.",
            "# Remove a line to leave that setting out of the file.",
            "schema = 1"
        ]
        var section = ""
        for setting in ConfigSettings.all {
            guard let value = values[setting.path], let dot = setting.path.lastIndex(of: ".") else { continue }
            let next = String(setting.path[..<dot])
            if next != section {
                section = next
                lines += ["", "[\(section)]"]
            }
            lines.append("\(setting.path[setting.path.index(after: dot)...]) = \(value.literal)")
            if setting.path == ConfigSettings.stylePath {
                lines.append("# Another style replaces the shortcuts below. Use \"disabled\" for no shortcut.")
            }
        }
        lines += [
            "", "# Apps are left out because they show what you use. To list them here, add for example:",
            "# [apps]", "# ignored = [\"com.example.app\"]", "# passthrough = [\"com.example.editor\"]", ""
        ]
        return lines.joined(separator: "\n")
    }

    // MARK: - The file

    private func read() -> Data? { try? Data(contentsOf: url) }

    /// Some editors remove the file for a moment while they save it.
    private func readFile() async -> Data? {
        if let text = read() { return text }
        try? await Task.sleep(for: .seconds(1))
        return read()
    }

    /// The file behind any links, so that a linked dotfile is not replaced by a plain file.
    private func writableTarget() throws -> URL {
        let target = url.resolvingSymlinksInPath()
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: target.path)) != nil {
            throw ConfigSetting.Problem("\(displayPath) is a link to a file that does not exist.")
        }
        return target
    }

    private func write(_ text: Data) throws {
        try text.write(to: writableTarget(), options: .atomic)
    }

    private static func hash(_ text: Data) -> String {
        SHA256.hash(data: text).map { String(format: "%02x", $0) }.joined()
    }
}

/// Reports changes of single files, whether they are written in place, replaced or linked.
private final class FolderWatcher {
    let files: Set<String>
    private var stream: FSEventStreamRef?
    private let changed: @MainActor () -> Void

    init(files: Set<String>, changed: @escaping @MainActor () -> Void) {
        self.files = files
        self.changed = changed
        let folders = Set(files.map { ($0 as NSString).deletingLastPathComponent })
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        stream = FSEventStreamCreate(nil, { _, info, _, paths, _, _ in
            guard let info else { return }
            // The stream delivers on the main queue and is invalidated before the watcher goes away
            MainActor.assumeIsolated {
                let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
                let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
                // A dotfiles folder can hold a whole repository. Look only at our own file,
                // or at everything when macOS reports just a folder.
                if paths.contains(where: { path in watcher.files.contains { $0 == path || $0.hasPrefix(path + "/") } }) {
                    watcher.changed()
                }
            }
        }, &context, Array(folders) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer))
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
