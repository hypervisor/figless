import AppKit
import FiglessCore

/// The floating popup window.
///
/// An `NSPanel` with `.nonactivatingPanel` rather than a plain `NSWindow`: a
/// panel that refuses key status is the one window kind macOS will show above
/// another app without moving focus, which is the whole requirement. Everything
/// else here follows what fig_desktop asked `tao` for — transparent, no
/// decorations, no resize, no native shadow (the popup draws its own in CSS),
/// floating window level — so the result looks the same.
public final class AutocompletePanel: NSPanel {
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        level = .floating
        // Follow the user across spaces and sit above a fullscreen terminal
        // without becoming a space of its own.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        // Not in the window menu, not in Exposé, not a Dock item.
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        // A borderless panel would otherwise still take a shot at key status
        // when clicked; the popup is click-to-insert, not click-to-focus.
        becomesKeyOnlyIfNeeded = true
        isFloatingPanel = true
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
    }
}

/// Places the popup next to the caret.
public final class AutocompleteWindowController {
    public struct Geometry: Equatable {
        public var isAbove: Bool
        public var isClipped: Bool
    }

    /// State the popup asked for, remembered between calls because the UI sends
    /// size and anchor updates independently of caret movement.
    private struct Requested {
        var size = CGSize(width: 1, height: 1)
        var anchor = CGSize(width: 0, height: 0)
        var caret: CaretPosition?
    }

    public let panel: AutocompletePanel
    private var requested = Requested()
    private var isShown = false
    private let caretTracker: CaretTracker
    private let settings: SettingsStore

    public init(contentView: NSView, caretTracker: CaretTracker, settings: SettingsStore) {
        self.caretTracker = caretTracker
        self.settings = settings
        panel = AutocompletePanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 140))
        contentView.frame = panel.contentLayoutRect
        contentView.autoresizingMask = [.width, .height]
        panel.contentView = contentView
    }

    public var isVisible: Bool { isShown && panel.isVisible }

    /// Whether the popup knows where the cursor is.
    ///
    /// Without it there is nowhere to put the window, and showing it anyway
    /// parks it at its construction frame in the corner of the screen — which
    /// is what "the popup is always in the bottom left" looks like.
    public var hasCaret: Bool { requested.caret != nil }

    public func updateCaret(_ caret: CaretPosition?) {
        requested.caret = caret
    }

    /// Apply a frame request from the popup.
    ///
    /// `size` is in CSS pixels, matching the popup's own layout. `anchor.x`
    /// shifts the window horizontally (used when the description column flips
    /// to the left) and `anchor.y` is the offset from the text baseline.
    @discardableResult
    public func setFrame(size: CGSize?, anchor: CGSize?, dryRun: Bool) -> Geometry {
        if let size, !dryRun { requested.size = size }
        if let anchor, !dryRun { requested.anchor = anchor }

        let effectiveSize = dryRun ? (size ?? requested.size) : requested.size
        let effectiveAnchor = dryRun ? (anchor ?? requested.anchor) : requested.anchor

        // No cursor position means the window cannot be placed. The caller
        // must not show it in that state; returning here without applying a
        // frame would otherwise leave it wherever it was last put.
        guard let caret = requested.caret else {
            Log.debug("frame requested with no known caret position; not placing")
            return Geometry(isAbove: false, isClipped: false)
        }

        let placement = Self.place(
            caret: caret,
            size: effectiveSize,
            anchor: effectiveAnchor,
            maxHeight: settings.double(SettingKey.height, default: 140),
            screens: Self.screenFramesInQuartz(),
            activeWindowFrame: caretTracker.focusedWindowFrame()
        )

        if !dryRun {
            apply(quartzOrigin: placement.origin, size: effectiveSize)
        }

        return Geometry(isAbove: placement.isAbove, isClipped: placement.isClipped)
    }

    public func show() {
        guard !isShown else { return }
        isShown = true
        // orderFrontRegardless, not orderFront: the app is an accessory and is
        // never the active application, so a plain orderFront would be ignored.
        panel.orderFrontRegardless()
    }

    public func hide() {
        guard isShown else { return }
        isShown = false
        panel.orderOut(nil)
    }

    private func apply(quartzOrigin: CGPoint, size: CGSize) {
        // AppKit window frames are bottom-left origin on the primary display;
        // the placement math is all top-left origin like the accessibility API.
        let primaryHeight = Self.primaryDisplayHeight()
        let cocoaOrigin = NSPoint(
            x: quartzOrigin.x,
            y: primaryHeight - quartzOrigin.y - size.height
        )
        panel.setFrame(NSRect(origin: cocoaOrigin, size: size), display: true)
    }

    // MARK: - Placement
    //
    // Ported from `update_window_geometry` in
    // crates/fig_desktop/src/webview/window.rs. The decision to flip above the
    // caret is deliberately the upstream one, including the case where the
    // terminal window (not the screen) is what runs out of room: dropping a
    // popup below the bottom edge of a short terminal looks broken even when
    // the display has space.

    public struct Placement: Equatable {
        public var origin: CGPoint
        public var isAbove: Bool
        public var isClipped: Bool
    }

    public static func place(caret: CaretPosition,
                             size: CGSize,
                             anchor: CGSize,
                             maxHeight: CGFloat,
                             screens: [CGRect],
                             activeWindowFrame: CGRect?) -> Placement {
        let containing = screens.first { $0.contains(CGPoint(x: caret.x, y: caret.y)) }

        let overflowsMonitorAbove: Bool
        let overflowsMonitorBelow: Bool
        if let screen = containing {
            overflowsMonitorAbove = screen.minY >= caret.y - maxHeight
            overflowsMonitorBelow = screen.maxY < caret.y + caret.height + maxHeight
        } else {
            overflowsMonitorAbove = false
            overflowsMonitorBelow = false
        }

        let overflowsWindowBelow: Bool
        if let window = activeWindowFrame {
            overflowsWindowBelow = window.maxY < maxHeight + caret.y + caret.height
        } else {
            overflowsWindowBelow = false
        }

        let isAbove = !overflowsMonitorAbove && (overflowsMonitorBelow || overflowsWindowBelow)

        var x = caret.x + anchor.width
        var y = isAbove
            ? caret.y - size.height - anchor.height
            : caret.y + caret.height + anchor.height

        var isClipped = false
        if let screen = containing {
            isClipped = caret.x + size.width > screen.maxX
            x = min(max(x, screen.minX), screen.maxX - size.width)
            y = min(max(y, screen.minY), screen.maxY - size.height)
        }

        return Placement(origin: CGPoint(x: x, y: y), isAbove: isAbove, isClipped: isClipped)
    }

    /// Screen frames converted to Quartz global coordinates (top-left origin),
    /// so they can be compared directly against accessibility rectangles.
    public static func screenFramesInQuartz() -> [CGRect] {
        let primaryHeight = primaryDisplayHeight()
        return NSScreen.screens.map { screen in
            let frame = screen.frame
            return CGRect(
                x: frame.origin.x,
                y: primaryHeight - frame.origin.y - frame.height,
                width: frame.width,
                height: frame.height
            )
        }
    }

    /// Height of the display AppKit measures everything else against, which is
    /// `NSScreen.screens.first`, not necessarily the one with the menu bar.
    public static func primaryDisplayHeight() -> CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }
}
