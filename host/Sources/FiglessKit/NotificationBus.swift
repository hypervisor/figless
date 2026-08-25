import Foundation
import FiglessCore
import FiglessProto

/// Tracks which notifications the popup has subscribed to.
///
/// The UI subscribes by sending a `NotificationRequest` with a type and gets
/// back a stream of `ServerOriginatedMessage`s reusing the request's id, which
/// is how one request id ends up carrying many responses.
public final class NotificationBus {
    private let lock = NSLock()
    /// notification type -> the request id that subscribed to it
    private var subscriptions: [Fig_NotificationType: Int64] = [:]

    public var send: ((Data) -> Void)?

    public init() {}

    public func subscribe(_ type: Fig_NotificationType, requestID: Int64) {
        lock.lock()
        subscriptions[type] = requestID
        lock.unlock()
        Log.debug("subscribed to \(type) as \(requestID)")
    }

    public func unsubscribe(_ type: Fig_NotificationType) {
        lock.lock()
        subscriptions.removeValue(forKey: type)
        lock.unlock()
    }

    /// Deliver a notification to whoever asked for that type.
    public func post(_ notification: Fig_Notification, type: Fig_NotificationType) {
        lock.lock()
        let id = subscriptions[type] ?? subscriptions[.all]
        lock.unlock()

        guard let id else { return }

        var message = Fig_ServerOriginatedMessage()
        message.id = id
        message.notification = notification

        guard let data = try? message.serializedData() else {
            Log.error("failed to serialize \(type) notification")
            return
        }
        send?(data)
    }

    // MARK: - Convenience builders

    public func postEditBuffer(sessionID: String,
                               buffer: String,
                               cursor: Int,
                               context: FigCommon_ShellContext) {
        var change = Fig_EditBufferChangedNotification()
        change.sessionID = sessionID
        change.buffer = buffer
        // The popup indexes the buffer by UTF-16 code unit, matching JS string
        // semantics; zsh counts characters. Convert rather than let an emoji in
        // a path silently shift every suggestion.
        change.cursor = Int32(Self.utf16Offset(in: buffer, characterOffset: cursor))
        change.context = context

        var notification = Fig_Notification()
        notification.editBufferNotification = change
        post(notification, type: .notifyOnEditbuffferChange)
    }

    public func postPrompt(sessionID: String, context: FigCommon_ShellContext) {
        var returned = Fig_ShellPromptReturnedNotification()
        returned.sessionID = sessionID
        var process = Fig_Process()
        process.pid = context.pid
        process.executable = context.shellPath
        process.directory = context.currentWorkingDirectory
        returned.shell = process

        var notification = Fig_Notification()
        notification.shellPromptReturnedNotification = returned
        post(notification, type: .notifyOnPrompt)
    }

    public func postLocationChanged(sessionID: String, directory: String) {
        var changed = Fig_LocationChangedNotification()
        changed.sessionID = sessionID
        changed.directory = directory

        var notification = Fig_Notification()
        notification.locationChangedNotification = changed
        post(notification, type: .notifyOnLocationChange)
    }

    public func postProcessChanged(sessionID: String, context: FigCommon_ShellContext) {
        var changed = Fig_ProcessChangedNotification()
        changed.sessionID = sessionID
        var process = Fig_Process()
        process.pid = context.pid
        process.executable = context.shellPath
        process.directory = context.currentWorkingDirectory
        changed.newProcess = process

        var notification = Fig_Notification()
        notification.processChangeNotification = changed
        post(notification, type: .notifyOnProcessChanged)
    }

    public func postKeybinding(action: String,
                               keyEvent: Fig_KeyEvent,
                               context: FigCommon_ShellContext) {
        var pressed = Fig_KeybindingPressedNotification()
        pressed.action = action
        pressed.keypress = keyEvent
        pressed.context = context

        var notification = Fig_Notification()
        notification.keybindingPressedNotification = pressed
        post(notification, type: .notifyOnKeybindingPressed)
    }

    public func postSettingsChanged(jsonBlob: String) {
        var changed = Fig_SettingsChangedNotification()
        changed.jsonBlob = jsonBlob

        var notification = Fig_Notification()
        notification.settingsChangedNotification = changed
        post(notification, type: .notifyOnSettingsChange)
    }

    public func postLocalStateChanged(jsonBlob: String) {
        var changed = Fig_LocalStateChangedNotification()
        changed.jsonBlob = jsonBlob

        var notification = Fig_Notification()
        notification.localStateChangedNotification = changed
        post(notification, type: .notifyOnLocalStateChanged)
    }

    public func postEvent(name: String, payload: String) {
        var event = Fig_EventNotification()
        event.eventName = name
        event.payload = payload

        var notification = Fig_Notification()
        notification.eventNotification = event
        post(notification, type: .notifyOnEvent)
    }

    public func postAccessibilityChanged(enabled: Bool) {
        var change = Fig_AccessibilityChangeNotification()
        change.enabled = enabled

        var notification = Fig_Notification()
        notification.accessibilityChangeNotification = change
        post(notification, type: .notifyOnAccessibilityChange)
    }

    /// zsh's `$CURSOR` counts characters; JavaScript string indices count
    /// UTF-16 code units. They differ for anything outside the BMP.
    public static func utf16Offset(in string: String, characterOffset: Int) -> Int {
        guard characterOffset > 0 else { return 0 }
        guard characterOffset < string.count else { return string.utf16.count }
        let index = string.index(string.startIndex, offsetBy: characterOffset)
        return string.utf16.distance(from: string.utf16.startIndex, to: index)
    }

    /// The inverse, for turning a popup-supplied length back into something
    /// zsh can act on.
    public static func characterOffset(in string: String, utf16Offset: Int) -> Int {
        guard utf16Offset > 0 else { return 0 }
        guard utf16Offset < string.utf16.count else { return string.count }
        guard let index = String.Index(
            string.utf16.index(string.utf16.startIndex, offsetBy: utf16Offset),
            within: string
        ) else { return string.count }
        return string.distance(from: string.startIndex, to: index)
    }
}
