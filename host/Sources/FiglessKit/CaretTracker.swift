import AppKit
import ApplicationServices
import Foundation
import FiglessCore

/// Where the terminal's text cursor is on screen.
///
/// Coordinates are Quartz global: origin at the top-left of the primary
/// display, y increasing downwards. That is what the accessibility API returns
/// and what `AutocompleteWindow` converts from.
public struct CaretPosition: Equatable {
    public var x: CGFloat
    public var y: CGFloat
    /// Height of one text row, used to place the popup clear of the cursor.
    public var height: CGFloat

    public init(x: CGFloat, y: CGFloat, height: CGFloat) {
        self.x = x
        self.y = y
        self.height = height
    }

    public var bottom: CGFloat { y + height }
}

/// Reads the caret rectangle out of the focused application over the
/// accessibility API.
///
/// This is a port of `crates/macos-utils/src/caret_position.rs` from
/// aws/amazon-q-developer-cli-autocomplete, including its two guards: a
/// selection longer than one character means the user is selecting rather than
/// typing, and a zero-sized rectangle means the terminal reported nothing
/// useful and the popup would otherwise flash in the corner of the screen.
public final class CaretTracker {
    /// Terminals whose cursor position we trust from the accessibility API.
    public enum Terminal: String {
        case iTerm2 = "com.googlecode.iterm2"
        case appleTerminal = "com.apple.Terminal"
    }

    private var systemWide: AXUIElement
    /// A hung terminal must not hang the app. AX calls block by default.
    private static let messagingTimeout: Float = 0.25

    public init() {
        systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, Self.messagingTimeout)
    }

    public static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    /// Shows the system prompt. Returns the permission state at call time,
    /// which will be false the first time even if the user then grants it.
    @discardableResult
    public static func requestAccessibilityPermission() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// The caret rectangle of whatever is focused, or nil when it cannot be
    /// determined. `extendRange` asks for the bounds of the character *at* the
    /// caret rather than the empty range, which some terminals answer better.
    public func caretPosition(extendRange: Bool = true) -> CaretPosition? {
        guard Self.hasAccessibilityPermission else { return nil }

        guard let focused = copyAttribute(systemWide, kAXFocusedUIElementAttribute) else {
            return nil
        }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)

        guard let rangeValue = copyAttribute(element, kAXSelectedTextRangeAttribute) else {
            return nil
        }
        let axRange = rangeValue as! AXValue
        var range = CFRange()
        guard AXValueGetValue(axRange, .cfRange, &range) else { return nil }

        // A multi-character selection means a drag or a copy, not a cursor.
        // Upstream comment: prevents the popup appearing while copy-pasting.
        if range.length > 1 { return nil }

        let queryRange: AXValue
        if extendRange {
            var extended = CFRange(location: range.location, length: 1)
            guard let value = AXValueCreate(.cfRange, &extended) else { return nil }
            queryRange = value
        } else {
            queryRange = axRange
        }

        var boundsRef: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            queryRange,
            &boundsRef
        )
        guard status == .success, let boundsRef else { return nil }

        var rect = CGRect.zero
        guard AXValueGetValue(boundsRef as! AXValue, .cgRect, &rect) else { return nil }

        // Guards against the popup flashing in the bottom corner of the screen.
        if rect.size.width == 0 && rect.size.height == 0 { return nil }

        return CaretPosition(x: rect.origin.x, y: rect.origin.y, height: rect.size.height)
    }

    /// Frame of the focused window in Quartz global coordinates, used to keep
    /// the popup inside the terminal it belongs to.
    public func focusedWindowFrame() -> CGRect? {
        guard Self.hasAccessibilityPermission,
              let app = NSWorkspace.shared.frontmostApplication
        else { return nil }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, Self.messagingTimeout)

        guard let windowRef = copyAttribute(appElement, kAXFocusedWindowAttribute) else {
            return nil
        }
        let window = windowRef as! AXUIElement

        guard let positionRef = copyAttribute(window, kAXPositionAttribute),
              let sizeRef = copyAttribute(window, kAXSizeAttribute)
        else { return nil }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        else { return nil }

        return CGRect(origin: origin, size: size)
    }

    /// The bundle identifier of the frontmost app, when it is a terminal we
    /// know how to follow.
    public static func frontmostTerminal() -> Terminal? {
        guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            return nil
        }
        return Terminal(rawValue: bundleID)
    }

    public static var frontmostBundleIdentifier: String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    /// Walk the same path as `caretPosition()`, recording where it stops.
    ///
    /// `figless caret` prints this. "No cursor position" on its own is not a
    /// diagnosis — the useful information is whether the focused element was
    /// found, whether it reports a text selection at all, and what the
    /// accessibility API said when it refused.
    public struct Diagnosis {
        public var accessibilityGranted: Bool
        public var focusedElementFound: Bool
        public var focusedRole: String?
        public var focusedSubrole: String?
        public var selectedRangeFound: Bool
        public var selectionLength: Int?
        public var boundsFound: Bool
        public var boundsRect: CGRect?
        /// The step that failed, in words.
        public var failure: String?
        /// The raw AXError, when there was one.
        public var axErrorCode: Int32?
    }

    public func diagnose() -> Diagnosis {
        var result = Diagnosis(
            accessibilityGranted: Self.hasAccessibilityPermission,
            focusedElementFound: false,
            focusedRole: nil,
            focusedSubrole: nil,
            selectedRangeFound: false,
            selectionLength: nil,
            boundsFound: false,
            boundsRect: nil,
            failure: nil,
            axErrorCode: nil
        )

        guard result.accessibilityGranted else {
            result.failure = "figless does not have Accessibility permission"
            return result
        }

        var focusedRef: CFTypeRef?
        let focusStatus = AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard focusStatus == .success, let focusedRef else {
            result.failure = "the system reported no focused UI element"
            result.axErrorCode = focusStatus.rawValue
            return result
        }
        result.focusedElementFound = true

        let element = focusedRef as! AXUIElement
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
        result.focusedRole = copyAttribute(element, kAXRoleAttribute) as? String
        result.focusedSubrole = copyAttribute(element, kAXSubroleAttribute) as? String

        var rangeRef: CFTypeRef?
        let rangeStatus = AXUIElementCopyAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, &rangeRef)
        guard rangeStatus == .success, let rangeRef else {
            result.failure = "the focused element does not report a text selection "
                + "(role \(result.focusedRole ?? "unknown"))"
            result.axErrorCode = rangeStatus.rawValue
            return result
        }
        result.selectedRangeFound = true

        var range = CFRange()
        if AXValueGetValue(rangeRef as! AXValue, .cfRange, &range) {
            result.selectionLength = range.length
            if range.length > 1 {
                result.failure = "text is selected in the terminal, which suppresses the popup"
                return result
            }
        }

        var extended = CFRange(location: range.location, length: 1)
        guard let queryRange = AXValueCreate(.cfRange, &extended) else {
            result.failure = "could not build the range query"
            return result
        }

        var boundsRef: CFTypeRef?
        let boundsStatus = AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, queryRange, &boundsRef)
        guard boundsStatus == .success, let boundsRef else {
            result.failure = "the terminal does not answer AXBoundsForRange "
                + "(role \(result.focusedRole ?? "unknown"))"
            result.axErrorCode = boundsStatus.rawValue
            return result
        }

        var rect = CGRect.zero
        guard AXValueGetValue(boundsRef as! AXValue, .cgRect, &rect) else {
            result.failure = "AXBoundsForRange returned something that was not a rectangle"
            return result
        }
        result.boundsFound = true
        result.boundsRect = rect

        if rect.size.width == 0 && rect.size.height == 0 {
            result.failure = "the terminal reported an empty cursor rectangle"
        }
        return result
    }

    private func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success else {
            if status != .noValue && status != .attributeUnsupported {
                Log.debug("AX \(attribute) failed: \(status.rawValue)")
            }
            return nil
        }
        return value
    }
}
