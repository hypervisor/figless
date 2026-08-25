import Foundation
import Testing
@testable import FiglessCore

/// `NSHomeDirectory()` reads the user record and ignores `$HOME`, which for a
/// command line tool is the wrong default: it means a test, a sandbox or a
/// `HOME=... figless install` all reach for the real home directory anyway.
/// This suite pins the behaviour that stops that happening.
@Suite("Paths", .serialized)
struct PathsTests {
    /// Runs `body` with `$HOME` pointed somewhere harmless, then restores it.
    private func withHome<T>(_ home: String, _ body: () throws -> T) rethrows -> T {
        let previous = ProcessInfo.processInfo.environment["HOME"]
        setenv("HOME", home, 1)
        defer {
            if let previous { setenv("HOME", previous, 1) } else { unsetenv("HOME") }
        }
        return try body()
    }

    @Test("home follows $HOME")
    func homeFollowsEnvironment() {
        withHome("/tmp/figless-fake-home") {
            #expect(Paths.home.path == "/tmp/figless-fake-home")
        }
    }

    @Test("every derived path follows $HOME too")
    func derivedPathsFollowHome() {
        withHome("/tmp/figless-fake-home") {
            #expect(Paths.configDir.path.hasPrefix("/tmp/figless-fake-home"))
            #expect(Paths.dataDir.path.hasPrefix("/tmp/figless-fake-home"))
            #expect(Paths.specStoreDir.path.hasPrefix("/tmp/figless-fake-home"))
            #expect(ShellIntegration.rcFile.path == "/tmp/figless-fake-home/.zshrc")
        }
    }

    @Test("ZDOTDIR wins over HOME for the rc file")
    func zdotdirWins() {
        withHome("/tmp/figless-fake-home") {
            setenv("ZDOTDIR", "/tmp/figless-zdotdir", 1)
            defer { unsetenv("ZDOTDIR") }
            #expect(ShellIntegration.rcFile.path == "/tmp/figless-zdotdir/.zshrc")
        }
    }

    @Test("XDG variables win over the defaults")
    func xdgWins() {
        withHome("/tmp/figless-fake-home") {
            setenv("XDG_CONFIG_HOME", "/tmp/xdg-config", 1)
            setenv("XDG_DATA_HOME", "/tmp/xdg-data", 1)
            defer {
                unsetenv("XDG_CONFIG_HOME")
                unsetenv("XDG_DATA_HOME")
            }
            #expect(Paths.configDir.path == "/tmp/xdg-config/figless")
            #expect(Paths.dataDir.path == "/tmp/xdg-data/figless")
        }
    }

    @Test("tilde expansion uses the same home", arguments: [
        ("~", "/tmp/figless-fake-home"),
        ("~/notes.txt", "/tmp/figless-fake-home/notes.txt"),
        ("/absolute/path", "/absolute/path"),
        ("relative/path", "relative/path"),
        // Not a home reference: `~other` is another user, which figless does
        // not try to resolve.
        ("~other/path", "~other/path"),
    ])
    func tildeExpansion(input: String, expected: String) {
        withHome("/tmp/figless-fake-home") {
            #expect(Paths.expandingTilde(input) == expected)
        }
    }

    @Test("the socket path fits in sun_path")
    func socketPathFits() {
        // 104 bytes is the hard limit; a path that overruns it fails at bind
        // time with a confusing error, so this is checked up front.
        withHome("/tmp/figless-fake-home") {
            #expect(Paths.socketPathIsUsable(Paths.shellSocket))
            #expect(Paths.socketPathIsUsable(Paths.controlSocket))
        }
    }

    @Test("an over-long socket path is reported as unusable")
    func overlongSocketPath() {
        let long = URL(fileURLWithPath: "/" + String(repeating: "x", count: 120) + "/s.sock")
        #expect(!Paths.socketPathIsUsable(long))
    }
}
