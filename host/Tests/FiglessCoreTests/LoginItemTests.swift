import Foundation
import Testing
@testable import FiglessCore

/// The login item is a file in the user's LaunchAgents folder, so the bar is
/// the same as the `.zshrc` block: exactly reversible, and honest about
/// pointing at an app that is no longer there.
@Suite("Login item")
struct LoginItemTests {
    let directory: URL
    let plist: URL
    let app = URL(fileURLWithPath: "/Users/someone/Applications/Figless.app")

    init() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("figless-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        plist = directory.appendingPathComponent("com.figless.app.plist")
    }

    @Test("installs a plist launchd can parse")
    func installWritesParseablePlist() throws {
        #expect(try LoginItem.install(app: app, plist: plist))

        let data = try Data(contentsOf: plist)
        let parsed = try #require(try PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any])
        #expect(parsed["Label"] as? String == LoginItem.label)
        #expect(parsed["RunAtLoad"] as? Bool == true)
        // KeepAlive would resurrect the app behind `figless stop`.
        #expect(parsed["KeepAlive"] as? Bool == false)
        #expect(parsed["ProgramArguments"] as? [String]
                == ["\(app.path)/Contents/MacOS/Figless"])
    }

    @Test("installing twice changes nothing the second time")
    func installIsIdempotent() throws {
        #expect(try LoginItem.install(app: app, plist: plist))
        #expect(try LoginItem.install(app: app, plist: plist) == false)
    }

    @Test("reports the app it starts")
    func statusMatchesTheInstalledApp() throws {
        #expect(LoginItem.status(app: app, plist: plist) == .notInstalled)
        try LoginItem.install(app: app, plist: plist)
        #expect(LoginItem.status(app: app, plist: plist) == .installed)
        #expect(LoginItem.installedApp(plist: plist)?.path == app.path)
    }

    @Test("notices an agent left behind by a moved app")
    func statusDetectsAnotherApp() throws {
        try LoginItem.install(app: URL(fileURLWithPath: "/old/out/Figless.app"), plist: plist)
        #expect(LoginItem.status(app: app, plist: plist)
                == .outdated(found: "/old/out/Figless.app"))
    }

    @Test("uninstall removes it, and says so only once")
    func uninstallIsReversible() throws {
        try LoginItem.install(app: app, plist: plist)
        #expect(try LoginItem.uninstall(plist: plist))
        #expect(FileManager.default.fileExists(atPath: plist.path) == false)
        #expect(try LoginItem.uninstall(plist: plist) == false)
    }
}
