import Foundation
import Testing
@testable import FiglessKit

/// Placement rules ported from `update_window_geometry` in fig_desktop. All
/// coordinates are Quartz global: origin top-left, y increasing downwards.
@Suite("Window placement")
struct WindowPlacementTests {
    /// A single 1920x1080 display at the origin.
    let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let size = CGSize(width: 320, height: 140)

    private func place(caret: CaretPosition,
                       anchor: CGSize = .zero,
                       maxHeight: CGFloat = 140,
                       screens: [CGRect]? = nil,
                       window: CGRect? = nil) -> AutocompleteWindowController.Placement {
        AutocompleteWindowController.place(
            caret: caret,
            size: size,
            anchor: anchor,
            maxHeight: maxHeight,
            screens: screens ?? [screen],
            activeWindowFrame: window
        )
    }

    @Test("sits just below the caret when there is room")
    func belowByDefault() {
        let caret = CaretPosition(x: 400, y: 300, height: 18)
        let placement = place(caret: caret)

        #expect(!placement.isAbove)
        #expect(placement.origin.x == 400)
        #expect(placement.origin.y == 318, "top of the popup should meet the bottom of the caret")
        #expect(!placement.isClipped)
    }

    @Test("flips above the caret near the bottom of the screen")
    func flipsAboveAtScreenBottom() {
        let caret = CaretPosition(x: 400, y: 1000, height: 18)
        let placement = place(caret: caret)

        #expect(placement.isAbove)
        let expectedTop: CGFloat = 1000 - 140
        #expect(placement.origin.y == expectedTop, "bottom of the popup should meet the top of the caret")
    }

    /// A short terminal window near the top of a tall screen: there is screen
    /// space below, but dropping the popup past the bottom of the window looks
    /// broken, so it flips.
    @Test("flips above when the terminal window runs out of room, not just the screen")
    func flipsAboveAtWindowBottom() {
        let caret = CaretPosition(x: 400, y: 300, height: 18)
        let window = CGRect(x: 200, y: 100, width: 900, height: 260) // bottom at y=360
        let placement = place(caret: caret, window: window)

        #expect(placement.isAbove)
    }

    @Test("stays below when the caret is too near the top to flip")
    func doesNotFlipWithNoRoomAbove() {
        // Only 40pt above the caret: flipping would put the popup off-screen.
        let caret = CaretPosition(x: 400, y: 40, height: 18)
        let placement = place(caret: caret, window: CGRect(x: 0, y: 0, width: 900, height: 100))

        #expect(!placement.isAbove)
    }

    @Test("is clamped inside the screen at the right edge")
    func clampsAtRightEdge() {
        let caret = CaretPosition(x: 1800, y: 300, height: 18)
        let placement = place(caret: caret)

        #expect(placement.isClipped, "the popup would have run past the right edge")
        let expectedRight: CGFloat = 1920 - 320
        #expect(placement.origin.x == expectedRight)
    }

    @Test("is clamped inside the screen at the left edge")
    func clampsAtLeftEdge() {
        let caret = CaretPosition(x: 10, y: 300, height: 18)
        let placement = place(caret: caret, anchor: CGSize(width: -200, height: 0))

        #expect(placement.origin.x == 0)
    }

    @Test("the anchor shifts the popup, which is how the description column flips")
    func anchorShiftsHorizontally() {
        let caret = CaretPosition(x: 800, y: 300, height: 18)
        let placement = place(caret: caret, anchor: CGSize(width: -200, height: 0))

        #expect(placement.origin.x == 600)
    }

    @Test("the anchor's vertical component offsets from the text baseline")
    func anchorOffsetsVertically() {
        let caret = CaretPosition(x: 400, y: 300, height: 18)
        let placement = place(caret: caret, anchor: CGSize(width: 0, height: -3))

        #expect(placement.origin.y == 315)
    }

    // MARK: - multiple displays

    @Test("follows the caret onto a second display")
    func secondDisplay() {
        let secondary = CGRect(x: 1920, y: 0, width: 2560, height: 1440)
        let caret = CaretPosition(x: 2400, y: 500, height: 18)
        let placement = place(caret: caret, screens: [screen, secondary])

        #expect(placement.origin.x == 2400)
        #expect(placement.origin.y == 518)
        #expect(!placement.isClipped)
    }

    @Test("clamps to the display the caret is actually on")
    func clampsToCorrectDisplay() {
        let secondary = CGRect(x: 1920, y: 0, width: 2560, height: 1440)
        let caret = CaretPosition(x: 4400, y: 500, height: 18)
        let placement = place(caret: caret, screens: [screen, secondary])

        #expect(placement.isClipped)
        let expectedSecondary: CGFloat = 1920 + 2560 - 320
        #expect(placement.origin.x == expectedSecondary)
    }

    @Test("a display above the primary one is handled")
    func displayAbovePrimary() {
        // Quartz y can be negative for a display stacked above the main one.
        let above = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        let caret = CaretPosition(x: 100, y: -500, height: 18)
        let placement = place(caret: caret, screens: [above, screen])

        #expect(placement.origin.y == -482)
    }

    @Test("a caret on no known display is still placed somewhere sensible")
    func caretOffAllDisplays() {
        let caret = CaretPosition(x: 5000, y: 5000, height: 18)
        let placement = place(caret: caret, screens: [screen])

        // No clamping is possible, but the result must still be finite and
        // below the caret rather than nonsense.
        #expect(placement.origin.x == 5000)
        #expect(placement.origin.y == 5018)
        #expect(!placement.isAbove)
    }

    // MARK: - popup height

    @Test("a taller popup flips sooner")
    func tallerPopupFlipsSooner() {
        let caret = CaretPosition(x: 400, y: 900, height: 18)
        #expect(!place(caret: caret, maxHeight: 100).isAbove)
        #expect(place(caret: caret, maxHeight: 400).isAbove)
    }
}
