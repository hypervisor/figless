import Foundation

/// Starts figless at login, through a per-user launchd agent.
///
/// A plain `~/Library/LaunchAgents` plist rather than `SMAppService`: it names
/// the app bundle by path, so `figless doctor` can say which build will start
/// and notice when it points at a checkout that has since moved. It is also a
/// file the user can read, which is the same bargain as the `.zshrc` block.
///
/// This type only writes and removes the plist. Loading it into launchd is the
/// CLI's job, because that is a `launchctl` call and everything here stays
/// testable against a temporary directory.
public enum LoginItem {
    public static let label = "com.figless.app"

    public enum Status: Equatable {
        case installed
        case notInstalled
        /// The agent exists but starts a different app, e.g. after a move.
        case outdated(found: String)
    }

    public static var plistFile: URL {
        Paths.home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// The executable a launchd agent runs for `app`.
    ///
    /// launchd execs a binary; it does not `open` a bundle. Naming the bundle's
    /// main executable keeps the process a child of launchd, so `RunAtLoad` and
    /// a later `figless stop` both behave.
    public static func executable(for app: URL) -> URL {
        app.appendingPathComponent("Contents/MacOS/Figless")
    }

    public static func plist(app: URL) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" \
        "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <!-- Managed by figless. Remove it with `figless autostart off`. -->
          <key>Label</key><string>\(label)</string>
          <key>ProgramArguments</key>
          <array>
            <string>\(executable(for: app).path)</string>
          </array>
          <key>RunAtLoad</key><true/>
          <!-- No KeepAlive: `figless stop` has to mean stopped. -->
          <key>KeepAlive</key><false/>
          <key>ProcessType</key><string>Interactive</string>
        </dict>
        </plist>

        """
    }

    /// The app path the installed agent starts, if there is one.
    public static func installedApp(plist: URL = plistFile) -> URL? {
        guard let data = try? Data(contentsOf: plist),
              let parsed = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil) as? [String: Any],
              let arguments = parsed["ProgramArguments"] as? [String],
              let program = arguments.first
        else { return nil }

        // …/Figless.app/Contents/MacOS/Figless back to …/Figless.app
        return URL(fileURLWithPath: program)
            .deletingLastPathComponent()   // MacOS
            .deletingLastPathComponent()   // Contents
            .deletingLastPathComponent()   // Figless.app
    }

    public static func status(app: URL?, plist: URL = plistFile) -> Status {
        guard let installed = installedApp(plist: plist) else { return .notInstalled }
        guard let app else { return .installed }
        // Compare paths, not URLs: `deletingLastPathComponent` leaves a
        // directory URL, and that alone makes two equal locations unequal.
        return installed.standardizedFileURL.path == app.standardizedFileURL.path
            ? .installed
            : .outdated(found: installed.path)
    }

    /// Writes the agent. Safe to run repeatedly.
    /// - Returns: `true` if the file was created or changed.
    @discardableResult
    public static func install(app: URL, plist: URL = plistFile) throws -> Bool {
        let desired = self.plist(app: app)
        let existing = try? String(contentsOf: plist, encoding: .utf8)
        guard existing != desired else { return false }

        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(desired.utf8).write(to: plist, options: .atomic)
        return true
    }

    /// Removes the agent.
    /// - Returns: `true` if there was one to remove.
    @discardableResult
    public static func uninstall(plist: URL = plistFile) throws -> Bool {
        guard FileManager.default.fileExists(atPath: plist.path) else { return false }
        try FileManager.default.removeItem(at: plist)
        return true
    }
}
