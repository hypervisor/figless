import Foundation
import Testing
@testable import FiglessCore
@testable import FiglessKit

/// The popup encodes an insertion as control bytes, because that is what it did
/// when the other end was a pty. Decoding that into positions is the step that
/// makes talking to ZLE possible, so it needs to be exactly right.
@Suite("Insertion translation")
struct InsertionTranslatorTests {
    @Test("a plain completion inserts and deletes nothing")
    func plainInsertion() {
        let edit = InsertionTranslator.decode("checkout ")
        #expect(edit == .init(deleteBefore: 0, insert: "checkout ", cursorLeft: 0, execute: false))
    }

    @Test("leading backspaces become a deletion count")
    func backspacesBecomeDeletion() {
        // The user typed "ch"; the popup replaces it with the full subcommand.
        let edit = InsertionTranslator.decode("\u{08}\u{08}checkout ")
        #expect(edit.deleteBefore == 2)
        #expect(edit.insert == "checkout ")
    }

    @Test("trailing cursor-left sequences become a cursor offset")
    func cursorLeftSequences() {
        // `commit -m "{cursor}"` — insert, then step back inside the quotes.
        let edit = InsertionTranslator.decode("\u{08}\u{08}commit -m \"\"\u{1B}[D")
        #expect(edit.deleteBefore == 2)
        #expect(edit.insert == "commit -m \"\"")
        #expect(edit.cursorLeft == 1)
    }

    @Test("several cursor-left sequences accumulate")
    func multipleCursorLeft() {
        let edit = InsertionTranslator.decode("abc\u{1B}[D\u{1B}[D\u{1B}[D")
        #expect(edit.insert == "abc")
        #expect(edit.cursorLeft == 3)
    }

    @Test("a trailing newline means run it")
    func trailingNewlineExecutes() {
        let edit = InsertionTranslator.decode("status\n")
        #expect(edit.insert == "status")
        #expect(edit.execute)
    }

    @Test("repeated trailing newlines still mean run it once")
    func repeatedNewlines() {
        let edit = InsertionTranslator.decode("status\n\n")
        #expect(edit.insert == "status")
        #expect(edit.execute)
    }

    @Test("escaped spaces and quotes pass through untouched", arguments: [
        "my\\ project/",
        "'it'\"'\"'s'",
        "\"hello world\"",
        "café/",
        "--exclude='*.log'",
    ])
    func specialCharactersSurvive(text: String) {
        #expect(InsertionTranslator.decode(text).insert == text)
    }

    /// Anything that could be reinterpreted by the terminal is dropped rather
    /// than handed to the shell. A completion cannot smuggle in a control
    /// sequence.
    @Test("stray control characters are dropped")
    func controlCharactersDropped() {
        let edit = InsertionTranslator.decode("safe\u{07}\u{1B}text")
        #expect(edit.insert == "safetext")
    }

    @Test("a backspace inside the text shortens the insertion")
    func embeddedBackspace() {
        let edit = InsertionTranslator.decode("abcd\u{08}")
        #expect(edit.insert == "abc")
        #expect(edit.deleteBefore == 0)
    }

    @Test("an empty insertion is harmless")
    func emptyInsertion() {
        #expect(InsertionTranslator.decode("") == .init(
            deleteBefore: 0, insert: "", cursorLeft: 0, execute: false))
    }

    @Test("only backspaces means a pure deletion")
    func pureDeletion() {
        let edit = InsertionTranslator.decode("\u{08}\u{08}\u{08}")
        #expect(edit.deleteBefore == 3)
        #expect(edit.insert.isEmpty)
    }

    // MARK: - TextUpdate

    @Test("a TextUpdate states the deletion count outright")
    func textUpdate() {
        let edit = InsertionTranslator.fromTextUpdate(insertion: "checkout ", deletion: 2, offset: 0)
        #expect(edit.deleteBefore == 2)
        #expect(edit.insert == "checkout ")
    }

    @Test("a negative TextUpdate offset moves the cursor left")
    func textUpdateNegativeOffset() {
        let edit = InsertionTranslator.fromTextUpdate(insertion: "()", deletion: 0, offset: -1)
        #expect(edit.cursorLeft == 1)
    }

    // MARK: - the resulting shell message

    @Test("the shell message keeps the insertion last")
    func toHostMessage() {
        let line = InsertionTranslator.decode("\u{08}\u{08}checkout ").hostMessage.shellLine()
        #expect(line == #"{"t":"apply","del":2,"left":0,"exec":false,"gen":0,"ins":"checkout "}"#)
    }
}
