import Foundation

/// The settings keys figless itself acts on.
///
/// The popup understands a much larger set (it is the upstream Fig UI), and any
/// key present in `settings.json` is forwarded to it verbatim. These are the
/// ones the host reads.
public enum SettingKey {
    /// Master switch. When false the host accepts shell connections but never
    /// shows the popup, so `figless disable` does not require a restart.
    public static let enabled = "autocomplete.enabled"
    /// "dark" | "light" | "system"
    public static let theme = "autocomplete.theme"
    /// Popup height in points; the UI turns this into a row count.
    public static let height = "autocomplete.height"
    public static let width = "autocomplete.width"
    /// Commands that should never trigger the popup, e.g. ["ssh", "vim"].
    public static let disableForCommands = "autocomplete.disableForCommands"
    public static let fontFamily = "autocomplete.fontFamily"
    public static let fontSize = "autocomplete.fontSize"
    /// Seconds a generator subprocess may run before it is killed.
    public static let scriptTimeout = "autocomplete.scriptTimeout"
    /// Write verbose logs. Off by default; the app is otherwise silent.
    public static let verboseLogging = "figless.verboseLogging"
}

/// A JSON object of loosely-typed settings, persisted at
/// `~/.config/figless/settings.json` and mirrored into the popup.
///
/// Values are `Any` because the popup owns most of the schema; the host only
/// type-checks the handful of keys it uses.
public final class SettingsStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private let url: URL

    /// Called after any change, with the full settings map.
    public var onChange: (([String: Any]) -> Void)?

    public init(url: URL = Paths.settingsFile) {
        self.url = url
        reload()
    }

    public var all: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return values
    }

    public func value(_ key: String) -> Any? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    public func bool(_ key: String, default defaultValue: Bool) -> Bool {
        value(key) as? Bool ?? defaultValue
    }

    public func double(_ key: String, default defaultValue: Double) -> Double {
        if let d = value(key) as? Double { return d }
        if let i = value(key) as? Int { return Double(i) }
        return defaultValue
    }

    public func string(_ key: String) -> String? {
        value(key) as? String
    }

    public func stringArray(_ key: String) -> [String] {
        value(key) as? [String] ?? []
    }

    /// Autocomplete is on unless explicitly disabled.
    public var isEnabled: Bool { bool(SettingKey.enabled, default: true) }

    @discardableResult
    public func reload() -> Bool {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            lock.lock()
            let wasEmpty = values.isEmpty
            values = [:]
            lock.unlock()
            return !wasEmpty
        }

        lock.lock()
        let changed = !NSDictionary(dictionary: values).isEqual(to: object)
        values = object
        lock.unlock()

        if changed { onChange?(all) }
        return changed
    }

    public func set(_ key: String, to newValue: Any?) throws {
        lock.lock()
        if let newValue, !(newValue is NSNull) {
            values[key] = newValue
        } else {
            values.removeValue(forKey: key)
        }
        let snapshot = values
        lock.unlock()

        try persist(snapshot)
        onChange?(snapshot)
    }

    public func replaceAll(_ newValues: [String: Any]) throws {
        lock.lock()
        values = newValues
        lock.unlock()
        try persist(newValues)
        onChange?(newValues)
    }

    private func persist(_ snapshot: [String: Any]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(
            withJSONObject: snapshot, options: [.prettyPrinted, .sortedKeys])
        // Write via a temporary file so a crash mid-write cannot truncate the
        // user's settings.
        let tmp = url.appendingPathExtension("tmp")
        try data.write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }

    public func jsonBlob() -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }
}
