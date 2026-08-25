import Foundation

/// Installs and removes the one-line hook figless adds to `.zshrc`.
///
/// The hook only sources a file in figless's data directory, so updating the
/// integration never touches the user's rc file again after the first install.
/// Everything is delimited by markers, and uninstall must leave the rest of the
/// file byte-for-byte unchanged.
public enum ShellIntegration {
    public static let beginMarker = "# >>> figless >>>"
    public static let endMarker = "# <<< figless <<<"

    public enum Status: Equatable {
        case installed
        case notInstalled
        /// The block is present but points somewhere else, e.g. after a move.
        case outdated(found: String)
    }

    public static var rcFile: URL {
        if let zdotdir = ProcessInfo.processInfo.environment["ZDOTDIR"], !zdotdir.isEmpty {
            return URL(fileURLWithPath: zdotdir, isDirectory: true).appendingPathComponent(".zshrc")
        }
        return Paths.home.appendingPathComponent(".zshrc")
    }

    public static func block(integrationPath: URL = Paths.zshIntegrationFile) -> String {
        """
        \(beginMarker)
        # Managed by figless. Remove this block with `figless uninstall`.
        [[ -f "\(integrationPath.path)" ]] && source "\(integrationPath.path)"
        \(endMarker)
        """
    }

    public static func status(rc: URL = rcFile,
                              integrationPath: URL = Paths.zshIntegrationFile) -> Status {
        guard let contents = try? String(contentsOf: rc, encoding: .utf8),
              let found = extractBlock(from: contents)
        else { return .notInstalled }

        return found.trimmingCharacters(in: .whitespacesAndNewlines)
            == block(integrationPath: integrationPath).trimmingCharacters(in: .whitespacesAndNewlines)
            ? .installed
            : .outdated(found: found)
    }

    /// Adds or refreshes the block. Safe to run repeatedly.
    /// - Returns: `true` if the file was modified.
    @discardableResult
    public static func install(rc: URL = rcFile,
                               integrationPath: URL = Paths.zshIntegrationFile) throws -> Bool {
        let fm = FileManager.default
        let existing = (try? String(contentsOf: rc, encoding: .utf8)) ?? ""
        let desired = block(integrationPath: integrationPath)

        let updated: String
        if extractBlock(from: existing) != nil {
            updated = replacingBlock(in: existing, with: desired)
        } else {
            // Preserve whether the file ended with a newline. Adding one that
            // was not there would survive uninstall, and "we left your .zshrc
            // exactly as we found it" should be literally true.
            let hadTrailingNewline = existing.isEmpty || existing.hasSuffix("\n")

            var base = existing
            if !base.isEmpty {
                if !base.hasSuffix("\n") { base += "\n" }
                base += "\n"
            }
            updated = base + desired + (hadTrailingNewline ? "\n" : "")
        }

        guard updated != existing else { return false }

        if fm.fileExists(atPath: rc.path) {
            try backup(rc)
        }
        try fm.createDirectory(at: rc.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(updated.utf8).write(to: rc, options: .atomic)
        return true
    }

    /// Removes the block, and the blank line that `install` added ahead of it.
    /// - Returns: `true` if the file was modified.
    @discardableResult
    public static func uninstall(rc: URL = rcFile) throws -> Bool {
        guard let existing = try? String(contentsOf: rc, encoding: .utf8),
              extractBlock(from: existing) != nil
        else { return false }

        let updated = removingBlock(from: existing)
        guard updated != existing else { return false }

        try backup(rc)
        try Data(updated.utf8).write(to: rc, options: .atomic)
        return true
    }

    public static func backupURL(for rc: URL) -> URL {
        let stamp = BackupStamp.formatter.string(from: Date())
        return rc.deletingLastPathComponent()
            .appendingPathComponent("\(rc.lastPathComponent).figless-backup-\(stamp)")
    }

    private static func backup(_ rc: URL) throws {
        try? FileManager.default.copyItem(at: rc, to: backupURL(for: rc))
    }

    // MARK: - Block surgery
    //
    // Line-based so that CRLF, missing trailing newlines and indented markers
    // all round-trip. `install` then `uninstall` on any file must be identity.

    static func lineRange(in text: String) -> (start: Int, end: Int)? {
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == beginMarker })
        else { return nil }
        guard let end = lines[start...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == endMarker })
        else { return nil }
        return (start, end)
    }

    static func extractBlock(from text: String) -> String? {
        guard let range = lineRange(in: text) else { return nil }
        let lines = text.components(separatedBy: "\n")
        return lines[range.start...range.end].joined(separator: "\n")
    }

    static func replacingBlock(in text: String, with replacement: String) -> String {
        guard let range = lineRange(in: text) else { return text }
        var lines = text.components(separatedBy: "\n")
        lines.replaceSubrange(range.start...range.end, with: replacement.components(separatedBy: "\n"))
        return lines.joined(separator: "\n")
    }

    static func removingBlock(from text: String) -> String {
        guard let range = lineRange(in: text) else { return text }
        var lines = text.components(separatedBy: "\n")
        var start = range.start

        // Swallow the blank separator line `install` inserts before the block,
        // but only one, and only if it is genuinely blank. The element after
        // the end marker is left alone: when the block sits at the end of the
        // file that element is the file's trailing newline.
        if start > 0, lines[start - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            start -= 1
        }

        lines.removeSubrange(start...range.end)
        return lines.joined(separator: "\n")
    }
}

enum BackupStamp {
    static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()
}
