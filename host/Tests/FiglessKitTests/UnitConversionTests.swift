import Foundation
import Testing
@testable import FiglessCore
@testable import FiglessKit

/// The popup counts in JavaScript string length — UTF-16 code units — and zsh
/// counts characters. They agree for everything in the Basic Multilingual
/// Plane and disagree for emoji, which appear in directory names often enough
/// to matter.
@Suite("Buffer unit conversion")
struct UnitConversionTests {
    // MARK: - offsets

    @Test("ASCII offsets are unchanged in both directions")
    func asciiOffsets() {
        let buffer = "git checkout"
        for offset in 0...buffer.count {
            #expect(NotificationBus.utf16Offset(in: buffer, characterOffset: offset) == offset)
            #expect(NotificationBus.characterOffset(in: buffer, utf16Offset: offset) == offset)
        }
    }

    @Test("a BMP character is one unit in both counts")
    func bmpCharacter() {
        let buffer = "cd café"
        #expect(buffer.count == 7)
        #expect(NotificationBus.utf16Offset(in: buffer, characterOffset: 7) == 7)
    }

    @Test("an astral character is two UTF-16 units but one character")
    func astralCharacter() {
        let buffer = "cd 🎉"
        #expect(buffer.count == 4)
        #expect(buffer.utf16.count == 5)
        #expect(NotificationBus.utf16Offset(in: buffer, characterOffset: 4) == 5)
        #expect(NotificationBus.characterOffset(in: buffer, utf16Offset: 5) == 4)
    }

    @Test("the two conversions are inverses")
    func roundTrip() {
        let buffer = "cd 🎉/naïve/👍x"
        for offset in 0...buffer.count {
            let utf16 = NotificationBus.utf16Offset(in: buffer, characterOffset: offset)
            #expect(NotificationBus.characterOffset(in: buffer, utf16Offset: utf16) == offset)
        }
    }

    @Test("an offset in the middle of a surrogate pair does not crash")
    func offsetInsideSurrogatePair() {
        let buffer = "a🎉b"
        // 2 lands between the two halves of the emoji.
        let characters = NotificationBus.characterOffset(in: buffer, utf16Offset: 2)
        #expect(characters >= 1 && characters <= buffer.count)
    }

    // MARK: - the edit itself

    private func convert(_ edit: InsertionTranslator.Edit,
                         buffer: String,
                         cursor: Int) -> InsertionTranslator.Edit {
        AutocompleteService.inCharacters(edit, buffer: buffer, cursor: cursor)
    }

    @Test("an ASCII deletion is passed through unchanged")
    func asciiDeletion() {
        let edit = InsertionTranslator.Edit(
            deleteBefore: 2, insert: "checkout ", cursorLeft: 0, execute: false)
        let converted = convert(edit, buffer: "git ch", cursor: 6)
        #expect(converted.deleteBefore == 2)
    }

    /// The case this exists for: the user typed `cd 🎉fo` and accepted a
    /// folder. The popup asks to delete the query term, counted as 4 UTF-16
    /// units for "🎉fo" — but that is 3 characters to zsh, and deleting 4 would
    /// eat the space before it.
    @Test("a deletion spanning an emoji is converted to characters")
    func emojiDeletion() {
        let buffer = "cd 🎉fo"
        #expect(buffer.count == 6)
        #expect(buffer.utf16.count == 7)

        let edit = InsertionTranslator.Edit(
            deleteBefore: 4, insert: "🎉folder/", cursorLeft: 0, execute: false)
        let converted = convert(edit, buffer: buffer, cursor: buffer.count)

        #expect(converted.deleteBefore == 3, "should delete 🎉, f and o — not the space too")
    }

    @Test("a cursor offset over an emoji is converted to characters")
    func emojiCursorOffset() {
        // `{cursor}` sat before a trailing emoji, so the popup emitted one
        // ESC [ D per UTF-16 unit of it.
        let edit = InsertionTranslator.Edit(
            deleteBefore: 0, insert: "x🎉", cursorLeft: 2, execute: false)
        let converted = convert(edit, buffer: "", cursor: 0)
        #expect(converted.cursorLeft == 1)
    }

    @Test("a deletion larger than the buffer is clamped rather than negative")
    func overlargeDeletion() {
        let edit = InsertionTranslator.Edit(
            deleteBefore: 99, insert: "x", cursorLeft: 0, execute: false)
        let converted = convert(edit, buffer: "ab", cursor: 2)
        #expect(converted.deleteBefore == 2)
    }

    @Test("nothing to convert stays untouched")
    func noConversionNeeded() {
        let edit = InsertionTranslator.Edit(
            deleteBefore: 0, insert: "status", cursorLeft: 0, execute: true)
        #expect(convert(edit, buffer: "git ", cursor: 4) == edit)
    }
}
