import Foundation
import FiglessCore

/// Turns the popup's insertion request into an exact line-buffer edit.
///
/// The popup builds an insertion the way Fig always has: a run of `\b` to erase
/// what the user already typed, the completion text, then `ESC [ D` to walk the
/// cursor back over a `{cursor}` marker. Upstream those bytes went straight into
/// a pty and the shell's line editor interpreted them.
///
/// figless talks to ZLE, so the bytes are decoded here into positions instead.
/// That removes a whole class of failure: a `\b` cannot be swallowed by
/// bracketed paste, an `ESC [ D` cannot be re-read as a keymap prefix, and a
/// completion containing a literal escape character cannot be executed as a
/// control sequence.
public enum InsertionTranslator {
    public struct Edit: Equatable {
        public var deleteBefore: Int
        public var insert: String
        public var cursorLeft: Int
        public var execute: Bool
        /// Filled in by the service from the session; see ShellSession.generation.
        public var generation: Int

        public init(deleteBefore: Int, insert: String, cursorLeft: Int,
                    execute: Bool, generation: Int = 0) {
            self.deleteBefore = deleteBefore
            self.insert = insert
            self.cursorLeft = cursorLeft
            self.execute = execute
            self.generation = generation
        }

        public var hostMessage: HostMessage {
            .apply(.init(deleteBefore: deleteBefore,
                         insert: insert,
                         cursorLeft: cursorLeft,
                         execute: execute,
                         generation: generation))
        }
    }

    /// Decode the control-byte insertion format.
    ///
    /// The grammar the popup emits is fixed:
    ///   `\b`* text (`ESC [ D`)*  with an optional trailing newline to execute
    ///
    /// Anything else — a stray escape, a `\b` in the middle of the text — is
    /// handled conservatively: backspaces only count while they are still a
    /// prefix, and any remaining control characters are dropped from the text
    /// rather than passed to the shell.
    public static func decode(_ raw: String) -> Edit {
        var scalars = Array(raw.unicodeScalars)
        var deleteBefore = 0

        // Leading backspaces: what the user already typed and must be replaced.
        var index = 0
        while index < scalars.count, scalars[index] == "\u{08}" {
            deleteBefore += 1
            index += 1
        }
        scalars.removeFirst(index)

        // Trailing `ESC [ D` cursor-left sequences.
        var cursorLeft = 0
        while scalars.count >= 3,
              scalars[scalars.count - 3] == "\u{1B}",
              scalars[scalars.count - 2] == "[",
              scalars[scalars.count - 1] == "D" {
            cursorLeft += 1
            scalars.removeLast(3)
        }

        // A trailing newline means "and run it".
        var execute = false
        while let last = scalars.last, last == "\n" || last == "\r" {
            execute = true
            scalars.removeLast()
        }

        var insert = String(String.UnicodeScalarView(scalars))
        insert = stripControlCharacters(insert, countingBackspacesInto: &deleteBefore)

        return Edit(deleteBefore: deleteBefore,
                    insert: insert,
                    cursorLeft: cursorLeft,
                    execute: execute)
    }

    /// Remove control characters the shell must never be handed.
    ///
    /// A backspace found here means the popup wanted to erase part of what it
    /// had already emitted, which for a positional edit is the same as
    /// shortening the insertion; anything else is dropped.
    static func stripControlCharacters(_ s: String, countingBackspacesInto deleteBefore: inout Int) -> String {
        guard s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return s
        }
        var out = String.UnicodeScalarView()
        for scalar in s.unicodeScalars {
            if scalar == "\u{08}" {
                if out.isEmpty {
                    deleteBefore += 1
                } else {
                    out.removeLast()
                }
                continue
            }
            if scalar.value < 0x20 || scalar.value == 0x7F {
                Log.debug("dropping control character U+\(String(scalar.value, radix: 16)) from insertion")
                continue
            }
            out.append(scalar)
        }
        return String(out)
    }

    /// Build an edit from a `TextUpdate`, which states the deletion count
    /// outright instead of encoding it as backspaces.
    public static func fromTextUpdate(insertion: String,
                                      deletion: Int,
                                      offset: Int) -> Edit {
        var edit = decode(insertion)
        if deletion > 0 { edit.deleteBefore = deletion }
        // A negative offset moves the cursor left, matching the `\e[D` runs.
        if offset < 0 { edit.cursorLeft = -offset }
        return edit
    }
}
