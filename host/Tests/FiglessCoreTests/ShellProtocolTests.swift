import Foundation
import Testing
@testable import FiglessCore

/// The shell reads these messages with globs rather than a JSON parser, so the
/// exact shape matters as much as the values.
@Suite("Shell protocol")
struct ShellProtocolTests {
    private func roundTrip(_ message: ShellMessage) throws -> ShellMessage {
        let data = try ShellWire.encode(message)
        #expect(data.last == 0x0A, "messages must be newline terminated")
        return try ShellWire.decode(ShellMessage.self, from: data.dropLast())
    }

    @Test("hello round-trips")
    func helloRoundTrips() throws {
        let hello = ShellMessage.Hello(
            sessionID: "abc-123", pid: 4242, tty: "/dev/ttys004",
            shellPath: "/bin/zsh", shellVersion: "5.9",
            terminal: "com.googlecode.iterm2", terminalSessionID: "w0t0p0:XYZ",
            cwd: "/Users/x/code", hostname: "host", integrationVersion: "1",
            env: ["PATH": "/usr/bin", "HOME": "/Users/x"]
        )
        guard case .hello(let decoded) = try roundTrip(.hello(hello)) else {
            Issue.record("expected hello")
            return
        }
        #expect(decoded == hello)
    }

    @Test("edit round-trips awkward buffers", arguments: [
        #"git commit -m "hello world""#,
        "ls My\\ Documents",
        "echo 'it'\\''s'",
        "cd café/naïve",
        "echo 🎉",
        "grep -E '\\d+' file",
        "echo \"a\\\\b\"",
        "printf 'a\tb'",
    ])
    func editRoundTrips(buffer: String) throws {
        let edit = ShellMessage.Edit(buffer: buffer, cursor: buffer.count, cwd: "/tmp", serial: 7)
        guard case .edit(let decoded) = try roundTrip(.edit(edit)) else {
            Issue.record("expected edit")
            return
        }
        #expect(decoded.buffer == buffer)
        #expect(decoded.cursor == buffer.count)
    }

    @Test("an unknown message type is rejected rather than ignored")
    func unknownTypeRejected() {
        let line = Data(#"{"t":"something-new"}"#.utf8)
        #expect(throws: (any Error).self) {
            try ShellWire.decode(ShellMessage.self, from: line)
        }
    }

    // MARK: - host -> shell

    @Test("key verdict has the exact shape the shell matches")
    func keyVerdictLine() {
        #expect(HostMessage.keyVerdict(.init(serial: 12, consumed: true)).shellLine()
                == #"{"t":"key","serial":12,"consumed":true}"#)
    }

    @Test("visible has the exact shape the shell matches")
    func visibleLine() {
        #expect(HostMessage.visible(true).shellLine() == #"{"t":"visible","on":true}"#)
        #expect(HostMessage.visible(false).shellLine() == #"{"t":"visible","on":false}"#)
    }

    /// The shell recovers the insertion as everything between `"ins":"` and the
    /// final `"}`, so `ins` has to come last no matter what.
    @Test("apply puts the insertion last")
    func applyPutsInsertionLast() {
        let line = HostMessage.apply(
            .init(deleteBefore: 2, insert: "checkout ", cursorLeft: 0, execute: false)
        ).shellLine()
        #expect(line == #"{"t":"apply","del":2,"left":0,"exec":false,"ins":"checkout "}"#)
        #expect(line.hasSuffix(#""}"#))
    }

    @Test("apply escapes the insertion")
    func applyEscapes() throws {
        let tricky = "say \"hi\"\\ there\n\ttab"
        let line = HostMessage.apply(
            .init(deleteBefore: 0, insert: tricky, cursorLeft: 0, execute: false)
        ).shellLine()

        let decoded = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        #expect(decoded?["ins"] as? String == tricky)
    }

    @Test("apply escapes control characters")
    func applyEscapesControls() {
        let line = HostMessage.apply(
            .init(deleteBefore: 0, insert: "a\u{01}b", cursorLeft: 0, execute: false)
        ).shellLine()
        #expect(line.contains("\\u0001"))
        #expect((try? JSONSerialization.jsonObject(with: Data(line.utf8))) != nil)
    }

    /// The shell splits on `"ins":"` and trims `"}`; a completion containing
    /// that exact text must not confuse it.
    @Test("apply survives an insertion that looks like the framing")
    func applyResistsFramingInjection() {
        let hostile = #"x"} and "ins":" more"#
        let line = HostMessage.apply(
            .init(deleteBefore: 0, insert: hostile, cursorLeft: 0, execute: false)
        ).shellLine()

        // Emulate the shell: everything after the first `"ins":"` up to the
        // final `"}`, then unescape.
        guard let range = line.range(of: #""ins":""#) else {
            Issue.record("no ins key")
            return
        }
        var payload = String(line[range.upperBound...])
        #expect(payload.hasSuffix(#""}"#))
        payload.removeLast(2)
        let unescaped = payload
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
        #expect(unescaped == hostile)
    }
}
