import Foundation

/// A private defaults domain for one test, kept in the temporary folder: a named domain would leave
/// an empty plist in ~/Library/Preferences after every run, even after `removePersistentDomain`.
struct TestDefaults {
    let name: String
    let defaults: UserDefaults

    init(prefix: String) {
        name = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix).\(UUID().uuidString)").path
        defaults = UserDefaults(suiteName: name)!
    }

    func remove() {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(atPath: name + ".plist")
    }
}

/// Simulate a lost write or an outdated read in the Shortcuts editor.
final class ShortcutWriteDefaults: UserDefaults {
    var dropKey: String?
    var afterDrop: (() -> Void)?
    var cachedBindings: Data?

    override func object(forKey key: String) -> Any? {
        if key == "customHotkeyBindings", let cachedBindings { return cachedBindings }
        return super.object(forKey: key)
    }

    override func set(_ value: Any?, forKey key: String) {
        if key == dropKey {
            afterDrop?()
            return
        }
        super.set(value, forKey: key)
    }
}
