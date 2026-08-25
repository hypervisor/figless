import Foundation
import Testing
@testable import FiglessCore

/// Installing and uninstalling touches the user's `.zshrc`, so the bar is that
/// it is exactly reversible and never disturbs anything else in the file.
@Suite("Shell integration")
struct ShellIntegrationTests {
    let directory: URL
    let rc: URL
    let integration = URL(fileURLWithPath: "/tmp/figless-test/figless.zsh")

    init() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("figless-rc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        rc = directory.appendingPathComponent(".zshrc")
    }

    private func write(_ contents: String) throws {
        try Data(contents.utf8).write(to: rc)
    }

    private func read() throws -> String {
        try String(contentsOf: rc, encoding: .utf8)
    }

    // MARK: - install

    @Test("appends to an existing file")
    func installAppends() throws {
        try write("export EDITOR=vim\nalias ll='ls -la'\n")
        #expect(try ShellIntegration.install(rc: rc, integrationPath: integration))

        let contents = try read()
        #expect(contents.hasPrefix("export EDITOR=vim\nalias ll='ls -la'\n"))
        #expect(contents.contains(ShellIntegration.beginMarker))
        #expect(contents.contains(ShellIntegration.endMarker))
        #expect(contents.contains(integration.path))
    }

    @Test("creates the file when there is none")
    func installCreates() throws {
        #expect(try ShellIntegration.install(rc: rc, integrationPath: integration))
        #expect(ShellIntegration.status(rc: rc, integrationPath: integration) == .installed)
    }

    @Test("is idempotent")
    func installIsIdempotent() throws {
        try write("export EDITOR=vim\n")
        #expect(try ShellIntegration.install(rc: rc, integrationPath: integration))
        let afterFirst = try read()

        #expect(try ShellIntegration.install(rc: rc, integrationPath: integration) == false)
        #expect(try read() == afterFirst)
    }

    @Test("refreshes a block that points somewhere else")
    func installRefreshesStale() throws {
        try write("""
        export EDITOR=vim

        \(ShellIntegration.beginMarker)
        source "/somewhere/else/figless.zsh"
        \(ShellIntegration.endMarker)
        """)

        if case .outdated = ShellIntegration.status(rc: rc, integrationPath: integration) {
            // expected
        } else {
            Issue.record("expected the stale block to be reported as outdated")
        }

        #expect(try ShellIntegration.install(rc: rc, integrationPath: integration))
        #expect(ShellIntegration.status(rc: rc, integrationPath: integration) == .installed)
        #expect(try !read().contains("/somewhere/else/"))
        #expect(try read().contains("export EDITOR=vim"))
    }

    // MARK: - uninstall

    @Test("install then uninstall restores the file exactly")
    func uninstallIsExact() throws {
        let original = """
        export EDITOR=vim
        alias ll='ls -la'

        # a comment
        eval "$(rbenv init -)"
        """
        try write(original)

        try ShellIntegration.install(rc: rc, integrationPath: integration)
        #expect(try read() != original)

        try ShellIntegration.uninstall(rc: rc)
        #expect(try read() == original)
    }

    @Test("round-trips whether or not the file ended with a newline", arguments: [
        "export EDITOR=vim\nalias ll='ls -la'\n",
        "export EDITOR=vim\nalias ll='ls -la'",
        "\n\n",
        "# just a comment",
    ])
    func uninstallPreservesTrailingNewline(original: String) throws {
        try write(original)
        try ShellIntegration.install(rc: rc, integrationPath: integration)
        try ShellIntegration.uninstall(rc: rc)
        #expect(try read() == original)
    }

    @Test("round-trips an empty file")
    func uninstallRestoresEmpty() throws {
        try write("")
        try ShellIntegration.install(rc: rc, integrationPath: integration)
        try ShellIntegration.uninstall(rc: rc)
        #expect(try read() == "")
    }

    @Test("is idempotent")
    func uninstallIsIdempotent() throws {
        try write("export EDITOR=vim\n")
        try ShellIntegration.install(rc: rc, integrationPath: integration)
        #expect(try ShellIntegration.uninstall(rc: rc))
        #expect(try ShellIntegration.uninstall(rc: rc) == false)
    }

    @Test("leaves someone else's marker block alone")
    func uninstallIgnoresOtherBlocks() throws {
        let original = "export EDITOR=vim\n# >>> something else >>>\nfoo\n# <<< something else <<<\n"
        try write(original)
        #expect(try ShellIntegration.uninstall(rc: rc) == false)
        #expect(try read() == original)
    }

    @Test("keeps whatever the user added after the block")
    func uninstallKeepsFollowingContent() throws {
        try write("before\n")
        try ShellIntegration.install(rc: rc, integrationPath: integration)
        var contents = try read()
        contents += "after the block\n"
        try Data(contents.utf8).write(to: rc)

        try ShellIntegration.uninstall(rc: rc)
        #expect(try read() == "before\nafter the block\n")
    }

    @Test("backs the file up before editing it")
    func uninstallBacksUp() throws {
        try write("export EDITOR=vim\n")
        try ShellIntegration.install(rc: rc, integrationPath: integration)
        try ShellIntegration.uninstall(rc: rc)

        let backups = try FileManager.default
            .contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains("figless-backup") }
        #expect(!backups.isEmpty)
    }

    // MARK: - status

    @Test("reports not-installed for a missing file")
    func statusMissingFile() {
        #expect(ShellIntegration.status(rc: rc, integrationPath: integration) == .notInstalled)
    }

    @Test("finds an indented marker block")
    func statusIgnoresIndentation() throws {
        try write("""
        export EDITOR=vim
          \(ShellIntegration.beginMarker)
        source "/x/figless.zsh"
          \(ShellIntegration.endMarker)
        """)
        #expect(try ShellIntegration.uninstall(rc: rc))
        #expect(try read() == "export EDITOR=vim")
    }
}
