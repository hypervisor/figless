import Foundation
import FiglessCore

/// Command history for the popup's history suggestions.
///
/// Upstream this was a SQLite database that figterm wrote a row to after every
/// command. figless does not record anything: it reads zsh's own `$HISTFILE`,
/// which the user already has, already prunes, and already controls. Nothing
/// about your command history is duplicated into a second store.
public final class HistoryStore {
    public struct Entry {
        public var command: String
        public var startTime: Int64?
        public var exitCode: Int32?
    }

    private let lock = NSLock()
    private var cache: [Entry] = []
    private var cachedAt: Date?
    private var cachedSize: UInt64 = 0
    private let maxEntries: Int
    private let ttl: TimeInterval = 30

    public init(maxEntries: Int = 10_000) {
        self.maxEntries = maxEntries
    }

    public static func historyFileURL(environment: [String: String]) -> URL? {
        if let histfile = environment["HISTFILE"], !histfile.isEmpty {
            return URL(fileURLWithPath: ProcessRunner.expandTilde(histfile))
        }
        for name in [".zsh_history", ".zhistory"] {
            let url = Paths.home.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Answer the popup's history query.
    ///
    /// The UI issues exactly one statement, listing the columns it wants from a
    /// `history` table. Rather than embed a SQL engine for a single known query,
    /// the column list is honoured and anything else returns nothing — visibly,
    /// in the log, rather than by pretending to have run it.
    public func query(sql: String, environment: [String: String]) -> [[String: Any]] {
        let normalized = sql.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Only a read. Anything else is a caller doing something unexpected,
        // and answering it with the user's history would be worse than
        // answering with nothing.
        guard normalized.hasPrefix("select"), normalized.contains("from history") else {
            Log.warn("unsupported history query: \(sql)")
            return []
        }

        let entries = load(environment: environment)
        return entries.map { entry in
            var row: [String: Any] = [
                "command": entry.command,
                "shell": "zsh",
                "session_id": NSNull(),
                "cwd": NSNull(),
                "start_time": entry.startTime.map { $0 as Any } ?? NSNull(),
                "exit_code": entry.exitCode.map { $0 as Any } ?? NSNull(),
            ]
            if normalized.contains("select *") { return row }
            // Trim to the requested columns so the payload stays small.
            let requested = Self.selectedColumns(sql)
            if !requested.isEmpty {
                row = row.filter { requested.contains($0.key) }
            }
            return row
        }
    }

    static func selectedColumns(_ sql: String) -> Set<String> {
        let lower = sql.lowercased()
        guard let selectRange = lower.range(of: "select "),
              let fromRange = lower.range(of: " from ")
        else { return [] }
        let columns = lower[selectRange.upperBound..<fromRange.lowerBound]
        return Set(columns.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        })
    }

    private func load(environment: [String: String]) -> [Entry] {
        guard let url = Self.historyFileURL(environment: environment) else { return [] }

        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0

        lock.lock()
        if let cachedAt, Date().timeIntervalSince(cachedAt) < ttl, size == cachedSize {
            defer { lock.unlock() }
            return cache
        }
        lock.unlock()

        guard let data = try? Data(contentsOf: url) else { return [] }
        let entries = Self.parse(data, limit: maxEntries)

        lock.lock()
        cache = entries
        cachedAt = Date()
        cachedSize = size
        lock.unlock()
        return entries
    }

    /// Parse a zsh history file.
    ///
    /// Handles both the plain format (one command per line) and
    /// `EXTENDED_HISTORY`'s `: <started>:<elapsed>;<command>`, plus commands
    /// continued across lines with a trailing backslash.
    ///
    /// Unmetafication happens first, on the raw bytes: a zsh history file is
    /// not valid UTF-8, and decoding it to a String before undoing the escaping
    /// replaces the escaped bytes with U+FFFD, so every entry containing a
    /// non-ASCII character comes back mangled.
    static func parse(_ data: Data, limit: Int) -> [Entry] {
        let text = String(decoding: unmetafy(data), as: UTF8.self)
        var entries: [Entry] = []
        var pendingCommand: String?
        var pendingTime: Int64?

        func flush() {
            guard let command = pendingCommand else { return }
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                entries.append(Entry(command: trimmed, startTime: pendingTime, exitCode: nil))
            }
            pendingCommand = nil
            pendingTime = nil
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)

            if pendingCommand != nil {
                // Continuation of a multi-line command.
                pendingCommand!.removeLast() // the escaping backslash
                pendingCommand! += "\n" + line
                if line.hasSuffix("\\") { continue }
                flush()
                continue
            }

            if line.isEmpty { continue }

            var command = line
            var startTime: Int64?

            if line.hasPrefix(": ") {
                // `: 1699999999:0;command`
                if let semicolon = line.firstIndex(of: ";") {
                    let header = line[line.index(line.startIndex, offsetBy: 2)..<semicolon]
                    startTime = header.split(separator: ":").first.flatMap { Int64($0) }
                    command = String(line[line.index(after: semicolon)...])
                }
            }

            if command.hasSuffix("\\") {
                pendingCommand = command
                pendingTime = startTime
                continue
            }

            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                entries.append(Entry(command: trimmed, startTime: startTime, exitCode: nil))
            }
        }
        flush()

        // Most recent first, capped.
        return Array(entries.reversed().prefix(limit))
    }

    /// Undo zsh's metafication.
    ///
    /// zsh stores any byte it considers special as 0x83 followed by that byte
    /// xor 32. This has to run on the bytes, before any UTF-8 decoding, or the
    /// escape byte and its payload are both lossily replaced first.
    static func unmetafy(_ data: Data) -> Data {
        guard data.contains(0x83) else { return data }
        var out = Data()
        out.reserveCapacity(data.count)
        var escaped = false
        for byte in data {
            if escaped {
                out.append(byte ^ 32)
                escaped = false
            } else if byte == 0x83 {
                escaped = true
            } else {
                out.append(byte)
            }
        }
        return out
    }
}
