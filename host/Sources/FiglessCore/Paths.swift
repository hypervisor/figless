import Foundation

/// Every path figless reads or writes.
///
/// Nothing here is created implicitly; call `ensureDirectories()` from the app
/// and the installer, so a stray CLI invocation cannot litter the home folder.
public enum Paths {
    public static let appName = "figless"

    /// The user's home directory.
    ///
    /// `$HOME` first, `NSHomeDirectory()` only as a fallback. On macOS
    /// `NSHomeDirectory()` reads the user record and ignores the environment
    /// entirely, which is the wrong behaviour for a command line tool: every
    /// other Unix program honours `$HOME`, and a test that sets it must not end
    /// up editing the real `.zshrc`.
    public static var home: URL {
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    /// Expand a leading `~` against the same home directory.
    public static func expandingTilde(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        return home.path + path.dropFirst()
    }

    /// `~/.config/figless` — user-editable: settings, local spec overrides, themes.
    public static var configDir: URL {
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent(appName, isDirectory: true)
        }
        return home.appendingPathComponent(".config/\(appName)", isDirectory: true)
    }

    /// `~/.local/share/figless` — machine-generated: the spec store, sockets, state.
    public static var dataDir: URL {
        if let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent(appName, isDirectory: true)
        }
        return home.appendingPathComponent(".local/share/\(appName)", isDirectory: true)
    }

    public static var logsDir: URL { dataDir.appendingPathComponent("logs", isDirectory: true) }

    public static var settingsFile: URL { configDir.appendingPathComponent("settings.json") }
    public static var stateFile: URL { dataDir.appendingPathComponent("state.json") }

    /// User-authored specs, which win over the bundled collection.
    public static var localSpecsDir: URL { configDir.appendingPathComponent("specs", isDirectory: true) }
    public static var themesDir: URL { configDir.appendingPathComponent("themes", isDirectory: true) }

    /// The compiled upstream collection installed by `figless update-specs`.
    public static var specStoreDir: URL { dataDir.appendingPathComponent("specs", isDirectory: true) }
    public static var specStoreMetaFile: URL { specStoreDir.appendingPathComponent("figless-store.json") }

    /// The shell integration connects here. Kept short: `sun_path` is 104 bytes.
    public static var shellSocket: URL { dataDir.appendingPathComponent("shell.sock") }
    /// The CLI talks to the running app here.
    public static var controlSocket: URL { dataDir.appendingPathComponent("control.sock") }

    public static var zshIntegrationFile: URL {
        dataDir.appendingPathComponent("shell/figless.zsh")
    }

    public static func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [configDir, dataDir, logsDir, localSpecsDir, themesDir,
                    dataDir.appendingPathComponent("shell", isDirectory: true)] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// A unix socket path longer than `sun_path` fails at bind time with a
    /// confusing error, so surface it as a real diagnostic instead.
    public static func socketPathIsUsable(_ url: URL) -> Bool {
        url.path.utf8.count < 104
    }
}
