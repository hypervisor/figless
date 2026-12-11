import Foundation

/// The wire protocol between the zsh integration and the figless app.
///
/// Newline-delimited JSON over a unix socket. JSON rather than protobuf because
/// the other end is a shell script: `figless doctor` can print a live message
/// trace and it stays readable, and zsh can emit it without a helper binary on
/// the hot path.
public enum ShellProtocolVersion {
    public static let current = 1
}

/// shell -> host
public enum ShellMessage: Equatable {
    case hello(Hello)
    /// The line editor's buffer changed. Sent on every edit.
    case edit(Edit)
    /// A new prompt was drawn: cwd may have changed, aliases may have changed.
    case prompt(Prompt)
    /// A command started running; suppress the popup until the next prompt.
    case preexec
    /// A bound key was pressed and the shell needs a consume/pass verdict.
    case key(Key)
    /// A paste is starting. Sent before the paste widget runs, because that
    /// widget may not return, and the pasted buffer may not be reported,
    /// until the next key is typed.
    case paste
    case bye

    public struct Hello: Equatable {
        public var sessionID: String
        public var pid: Int32
        public var tty: String
        public var shellPath: String
        public var shellVersion: String
        /// Bundle identifier of the hosting terminal, when it could be determined.
        public var terminal: String?
        /// The terminal's own session identifier, e.g. iTerm2's `$ITERM_SESSION_ID`.
        public var terminalSessionID: String?
        public var cwd: String
        public var hostname: String
        public var integrationVersion: String
        /// Environment the host should use when running generators for this session.
        public var env: [String: String]

        public init(sessionID: String, pid: Int32, tty: String, shellPath: String,
                    shellVersion: String, terminal: String?, terminalSessionID: String?,
                    cwd: String, hostname: String, integrationVersion: String,
                    env: [String: String]) {
            self.sessionID = sessionID
            self.pid = pid
            self.tty = tty
            self.shellPath = shellPath
            self.shellVersion = shellVersion
            self.terminal = terminal
            self.terminalSessionID = terminalSessionID
            self.cwd = cwd
            self.hostname = hostname
            self.integrationVersion = integrationVersion
            self.env = env
        }
    }

    public struct Edit: Equatable {
        public var buffer: String
        /// Cursor offset in *characters*, matching zsh's `$CURSOR`.
        public var cursor: Int
        public var cwd: String?
        /// Monotonic per-session counter; lets the host drop out-of-order updates.
        public var serial: Int
        /// Which prompt line this belongs to. Echoed back on any resulting
        /// edit so the shell can discard one computed for a line it has
        /// already accepted.
        public var generation: Int

        public init(buffer: String, cursor: Int, cwd: String?, serial: Int, generation: Int = 0) {
            self.buffer = buffer
            self.cursor = cursor
            self.cwd = cwd
            self.serial = serial
            self.generation = generation
        }
    }

    public struct Prompt: Equatable {
        public var cwd: String
        public var exitCode: Int32
        /// Raw output of `alias`, parsed by the UI to expand aliased commands.
        public var alias: String?

        public init(cwd: String, exitCode: Int32, alias: String?) {
            self.cwd = cwd
            self.exitCode = exitCode
            self.alias = alias
        }
    }

    public struct Key: Equatable {
        public var key: String
        /// Echoed back on the reply so the shell can discard a stale verdict.
        public var serial: Int
        public var buffer: String
        public var cursor: Int

        public init(key: String, serial: Int, buffer: String, cursor: Int) {
            self.key = key
            self.serial = serial
            self.buffer = buffer
            self.cursor = cursor
        }
    }
}

/// host -> shell
public enum HostMessage: Equatable {
    /// Verdict for a `key` message.
    case keyVerdict(KeyVerdict)
    /// An edit the popup wants applied to the line buffer.
    case apply(Apply)
    /// The popup is showing suggestions for this session. The shell only binds
    /// Escape while this is true, so Escape stays a plain prefix key the rest
    /// of the time and Alt-<key> bindings are unaffected.
    case visible(Bool)
    /// Stop sending edit updates (autocomplete disabled, or this shell is ignored).
    case mute(Bool)

    public struct KeyVerdict: Equatable {
        public var serial: Int
        /// `true` when the popup owned the key and zsh must not run its widget.
        public var consumed: Bool
        /// `true` when the consumed key's action makes the popup send an
        /// `apply` back. The shell then keeps the key's widget alive until
        /// that edit arrives: `zle .accept-line` only takes effect inside a
        /// widget invoked by a keypress, so an edit that executes must not be
        /// left to the `zle -F` watcher, where the accept would sit unnoticed
        /// until the next keystroke.
        public var expectEdit: Bool

        public init(serial: Int, consumed: Bool, expectEdit: Bool = false) {
            self.serial = serial
            self.consumed = consumed
            self.expectEdit = expectEdit
        }
    }

    /// A precise line-buffer edit.
    ///
    /// Upstream Fig sent a stream of `\b` and `\e[D` bytes into the pty and let
    /// the shell's line editor interpret them. Talking to ZLE directly means the
    /// edit can be expressed exactly, so it cannot be mangled by a keymap, a
    /// bracketed-paste setting, or a partially-consumed escape sequence.
    public struct Apply: Equatable {
        /// Characters to delete immediately before the cursor.
        public var deleteBefore: Int
        /// Text to insert at the cursor.
        public var insert: String
        /// Move the cursor this many characters left after inserting.
        public var cursorLeft: Int
        /// Accept the line once the edit is applied.
        public var execute: Bool
        /// The prompt line this edit was computed for.
        public var generation: Int

        public init(deleteBefore: Int, insert: String, cursorLeft: Int,
                    execute: Bool, generation: Int = 0) {
            self.deleteBefore = deleteBefore
            self.insert = insert
            self.cursorLeft = cursorLeft
            self.execute = execute
            self.generation = generation
        }
    }
}

// MARK: - Codable

extension ShellMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case t, v
        case session, pid, tty, shell, shellVersion, terminal, termSession, cwd, hostname
        case integration, env
        case buffer, cursor, serial, gen
        case exit, alias
        case key
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .t)
        switch type {
        case "hello":
            self = .hello(.init(
                sessionID: try c.decode(String.self, forKey: .session),
                pid: try c.decodeIfPresent(Int32.self, forKey: .pid) ?? 0,
                tty: try c.decodeIfPresent(String.self, forKey: .tty) ?? "",
                shellPath: try c.decodeIfPresent(String.self, forKey: .shell) ?? "/bin/zsh",
                shellVersion: try c.decodeIfPresent(String.self, forKey: .shellVersion) ?? "",
                terminal: try c.decodeIfPresent(String.self, forKey: .terminal),
                terminalSessionID: try c.decodeIfPresent(String.self, forKey: .termSession),
                cwd: try c.decodeIfPresent(String.self, forKey: .cwd) ?? "",
                hostname: try c.decodeIfPresent(String.self, forKey: .hostname) ?? "",
                integrationVersion: try c.decodeIfPresent(String.self, forKey: .integration) ?? "",
                env: try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
            ))
        case "edit":
            self = .edit(.init(
                buffer: try c.decodeIfPresent(String.self, forKey: .buffer) ?? "",
                cursor: try c.decodeIfPresent(Int.self, forKey: .cursor) ?? 0,
                cwd: try c.decodeIfPresent(String.self, forKey: .cwd),
                serial: try c.decodeIfPresent(Int.self, forKey: .serial) ?? 0,
                generation: try c.decodeIfPresent(Int.self, forKey: .gen) ?? 0
            ))
        case "prompt":
            self = .prompt(.init(
                cwd: try c.decodeIfPresent(String.self, forKey: .cwd) ?? "",
                exitCode: try c.decodeIfPresent(Int32.self, forKey: .exit) ?? 0,
                alias: try c.decodeIfPresent(String.self, forKey: .alias)
            ))
        case "preexec":
            self = .preexec
        case "key":
            self = .key(.init(
                key: try c.decode(String.self, forKey: .key),
                serial: try c.decodeIfPresent(Int.self, forKey: .serial) ?? 0,
                buffer: try c.decodeIfPresent(String.self, forKey: .buffer) ?? "",
                cursor: try c.decodeIfPresent(Int.self, forKey: .cursor) ?? 0
            ))
        case "paste":
            self = .paste
        case "bye":
            self = .bye
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .t, in: c, debugDescription: "unknown shell message '\(type)'")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let h):
            try c.encode("hello", forKey: .t)
            try c.encode(ShellProtocolVersion.current, forKey: .v)
            try c.encode(h.sessionID, forKey: .session)
            try c.encode(h.pid, forKey: .pid)
            try c.encode(h.tty, forKey: .tty)
            try c.encode(h.shellPath, forKey: .shell)
            try c.encode(h.shellVersion, forKey: .shellVersion)
            try c.encodeIfPresent(h.terminal, forKey: .terminal)
            try c.encodeIfPresent(h.terminalSessionID, forKey: .termSession)
            try c.encode(h.cwd, forKey: .cwd)
            try c.encode(h.hostname, forKey: .hostname)
            try c.encode(h.integrationVersion, forKey: .integration)
            try c.encode(h.env, forKey: .env)
        case .edit(let e):
            try c.encode("edit", forKey: .t)
            try c.encode(e.buffer, forKey: .buffer)
            try c.encode(e.cursor, forKey: .cursor)
            try c.encodeIfPresent(e.cwd, forKey: .cwd)
            try c.encode(e.serial, forKey: .serial)
            try c.encode(e.generation, forKey: .gen)
        case .prompt(let p):
            try c.encode("prompt", forKey: .t)
            try c.encode(p.cwd, forKey: .cwd)
            try c.encode(p.exitCode, forKey: .exit)
            try c.encodeIfPresent(p.alias, forKey: .alias)
        case .preexec:
            try c.encode("preexec", forKey: .t)
        case .key(let k):
            try c.encode("key", forKey: .t)
            try c.encode(k.key, forKey: .key)
            try c.encode(k.serial, forKey: .serial)
            try c.encode(k.buffer, forKey: .buffer)
            try c.encode(k.cursor, forKey: .cursor)
        case .paste:
            try c.encode("paste", forKey: .t)
        case .bye:
            try c.encode("bye", forKey: .t)
        }
    }
}

extension HostMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case t, serial, consumed, expectEdit, del, ins, left, exec, on, gen
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .t) {
        case "key":
            self = .keyVerdict(.init(
                serial: try c.decodeIfPresent(Int.self, forKey: .serial) ?? 0,
                consumed: try c.decodeIfPresent(Bool.self, forKey: .consumed) ?? false,
                expectEdit: try c.decodeIfPresent(Bool.self, forKey: .expectEdit) ?? false
            ))
        case "apply":
            self = .apply(.init(
                deleteBefore: try c.decodeIfPresent(Int.self, forKey: .del) ?? 0,
                insert: try c.decodeIfPresent(String.self, forKey: .ins) ?? "",
                cursorLeft: try c.decodeIfPresent(Int.self, forKey: .left) ?? 0,
                execute: try c.decodeIfPresent(Bool.self, forKey: .exec) ?? false,
                generation: try c.decodeIfPresent(Int.self, forKey: .gen) ?? 0
            ))
        case "visible":
            self = .visible(try c.decodeIfPresent(Bool.self, forKey: .on) ?? false)
        case "mute":
            self = .mute(try c.decodeIfPresent(Bool.self, forKey: .on) ?? true)
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .t, in: c, debugDescription: "unknown host message '\(other)'")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .keyVerdict(let v):
            try c.encode("key", forKey: .t)
            try c.encode(v.serial, forKey: .serial)
            try c.encode(v.consumed, forKey: .consumed)
            if v.expectEdit { try c.encode(true, forKey: .expectEdit) }
        case .apply(let a):
            try c.encode("apply", forKey: .t)
            try c.encode(a.deleteBefore, forKey: .del)
            try c.encode(a.cursorLeft, forKey: .left)
            try c.encode(a.execute, forKey: .exec)
            try c.encode(a.generation, forKey: .gen)
            try c.encode(a.insert, forKey: .ins)
        case .visible(let on):
            try c.encode("visible", forKey: .t)
            try c.encode(on, forKey: .on)
        case .mute(let on):
            try c.encode("mute", forKey: .t)
            try c.encode(on, forKey: .on)
        }
    }

    /// Serialise for the shell.
    ///
    /// Written by hand rather than through `JSONEncoder` because the reader is
    /// a zsh function matching globs, not a JSON parser, and it needs two
    /// guarantees `JSONEncoder` does not make: a stable key order, and `ins`
    /// last so the insertion string can be recovered as "everything between
    /// `"ins":"` and the final `"}`" no matter what it contains.
    public func shellLine() -> String {
        switch self {
        case .keyVerdict(let v):
            // `expectEdit` only appears when true, so a host that never sets
            // it emits lines byte-identical to the previous protocol.
            let edit = v.expectEdit ? #","expectEdit":true"# : ""
            return #"{"t":"key","serial":\#(v.serial),"consumed":\#(v.consumed)\#(edit)}"#
        case .visible(let on):
            return #"{"t":"visible","on":\#(on)}"#
        case .mute(let on):
            return #"{"t":"mute","on":\#(on)}"#
        case .apply(let a):
            return #"{"t":"apply","del":\#(a.deleteBefore),"left":\#(a.cursorLeft),"#
                + #""exec":\#(a.execute),"gen":\#(a.generation),"#
                + #""ins":"\#(Self.escape(a.insert))"}"#
        }
    }

    static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count + 8)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case let c where c.value < 0x20 || c.value == 0x7F:
                out += String(format: "\\u%04x", c.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

// MARK: - Framing

public enum ShellWire {
    /// JSON without escaped slashes or sorted keys: the shell reads this too.
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = []
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    public static func decode<T: Decodable>(_ type: T.Type, from line: Data) throws -> T {
        try JSONDecoder().decode(type, from: line)
    }
}
