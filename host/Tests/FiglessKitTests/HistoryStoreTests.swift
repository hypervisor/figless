import Foundation
import Testing
@testable import FiglessKit

/// History comes from the user's own `$HISTFILE`; figless keeps no second copy.
/// That means parsing zsh's format properly, including the parts that are not
/// valid UTF-8.
@Suite("History store")
struct HistoryStoreTests {
    @Test("parses the plain format")
    func plainFormat() {
        let entries = HistoryStore.parse(Data("""
        ls -la
        cd /tmp
        git status
        """.utf8), limit: 100)

        #expect(entries.map(\.command) == ["git status", "cd /tmp", "ls -la"],
                "most recent first")
    }

    @Test("parses the extended format with timestamps")
    func extendedFormat() {
        let entries = HistoryStore.parse(Data("""
        : 1699999999:0;ls -la
        : 1700000000:3;make build
        """.utf8), limit: 100)

        #expect(entries.count == 2)
        #expect(entries[0].command == "make build")
        #expect(entries[0].startTime == 1_700_000_000)
        #expect(entries[1].command == "ls -la")
        #expect(entries[1].startTime == 1_699_999_999)
    }

    @Test("joins a command continued across lines")
    func multilineCommand() {
        let entries = HistoryStore.parse(Data("""
        : 1700000000:0;for f in *; do\\
        echo $f\\
        done
        : 1700000001:0;ls
        """.utf8), limit: 100)

        #expect(entries.count == 2)
        #expect(entries.contains { $0.command.contains("for f in *; do") && $0.command.contains("done") })
    }

    @Test("skips blank lines")
    func skipsBlanks() {
        let entries = HistoryStore.parse(Data("ls\n\n\ncd\n".utf8), limit: 100)
        #expect(entries.map(\.command) == ["cd", "ls"])
    }

    @Test("honours the entry limit, keeping the most recent")
    func honoursLimit() {
        let lines = (1...50).map { "command\($0)" }.joined(separator: "\n")
        let entries = HistoryStore.parse(Data(lines.utf8), limit: 10)
        #expect(entries.count == 10)
        #expect(entries.first?.command == "command50")
    }

    @Test("undoes zsh metafication so non-ASCII history is not mangled")
    func unmetafy() {
        // zsh stores byte 0xC3 as 0x83 followed by 0xC3 ^ 32 = 0xE3.
        var bytes: [UInt8] = Array("cd caf".utf8)
        bytes.append(0x83)
        bytes.append(0xC3 ^ 32)
        bytes.append(0xA9) // completes "é"
        let entries = HistoryStore.parse(Data(bytes), limit: 10)
        #expect(entries.first?.command == "cd café")
    }

    @Test("leaves ordinary text alone")
    func unmetafyNoop() {
        let plain = Data("git commit -m 'hi'".utf8)
        #expect(HistoryStore.unmetafy(plain) == plain)
    }

    @Test("an empty file yields nothing rather than an error")
    func emptyFile() {
        #expect(HistoryStore.parse(Data(), limit: 10).isEmpty)
    }

    // MARK: - the query the popup issues

    @Test("answers the popup's query with the columns it asked for")
    func queryColumns() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("figless-hist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(".zsh_history")
        try Data(": 1700000000:0;git status\n".utf8).write(to: file)

        let store = HistoryStore()
        let rows = store.query(
            sql: "SELECT command, shell, session_id, cwd, start_time, exit_code FROM history",
            environment: ["HISTFILE": file.path]
        )

        #expect(rows.count == 1)
        #expect(rows[0]["command"] as? String == "git status")
        #expect(rows[0]["shell"] as? String == "zsh")
        #expect(rows[0].keys.sorted() ==
                ["command", "cwd", "exit_code", "session_id", "shell", "start_time"])
    }

    @Test("a statement that is not a SELECT returns nothing", arguments: [
        "DELETE FROM history",
        "DROP TABLE history",
        "UPDATE history SET command = 'x'",
        "INSERT INTO history VALUES ('x')",
        "SELECT * FROM secrets",
    ])
    func unsupportedQuery(sql: String) {
        let store = HistoryStore()
        // A real HISTFILE on purpose: the guard, not a missing file, is what
        // has to keep these from returning anything.
        let environment = ["HISTFILE": "\(NSHomeDirectory())/.zsh_history"]
        #expect(store.query(sql: sql, environment: environment).isEmpty)
    }

    @Test("a missing history file is not an error")
    func missingHistoryFile() {
        let store = HistoryStore()
        #expect(store.query(sql: "SELECT command FROM history",
                            environment: ["HISTFILE": "/nonexistent/nope"]).isEmpty)
    }
}
