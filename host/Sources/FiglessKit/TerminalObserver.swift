import AppKit
import ApplicationServices
import Foundation
import FiglessCore

/// Watches the terminal so the popup stays glued to the cursor.
///
/// Everything here is a notification, never a timer. The caret can only move
/// when the user types, when the focused window changes, or when a window is
/// moved or resized, and macOS reports all three. That is what keeps idle CPU
/// at zero: with no terminal in front, this object is doing literally nothing.
public final class TerminalObserver {
    public enum Event {
        /// The frontmost app changed. `nil` means it is not a terminal we follow.
        case terminalFocusChanged(CaretTracker.Terminal?)
        /// The terminal window moved, resized, or a different one came forward.
        case terminalGeometryChanged
        /// Accessibility permission was granted or revoked.
        case accessibilityChanged(Bool)
    }

    public var onEvent: ((Event) -> Void)?

    private var axObserver: AXObserver?
    private var observedPID: pid_t?
    private var observedElement: AXUIElement?
    private var workspaceTokens: [NSObjectProtocol] = []
    private var distributedToken: NSObjectProtocol?
    private var lastAccessibilityState = CaretTracker.hasAccessibilityPermission

    public init() {}

    public func start() {
        let center = NSWorkspace.shared.notificationCenter

        workspaceTokens.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.handleActivation(app)
        })

        workspaceTokens.append(center.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // Resolved on the next activation; deactivation alone can mean a
            // transient panel took focus.
            self?.scheduleFocusReconciliation()
        })

        // macOS posts this when the user toggles an app in the Accessibility
        // pane, which lets the app pick up a newly granted permission without
        // being restarted.
        distributedToken = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil, queue: .main
        ) { [weak self] _ in
            // The value the system reports lags the notification slightly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self?.checkAccessibility()
            }
        }

        handleActivation(NSWorkspace.shared.frontmostApplication)
    }

    public func stop() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceTokens.forEach { center.removeObserver($0) }
        workspaceTokens.removeAll()
        if let distributedToken {
            DistributedNotificationCenter.default().removeObserver(distributedToken)
        }
        distributedToken = nil
        detachAXObserver()
    }

    public func checkAccessibility() {
        let current = CaretTracker.hasAccessibilityPermission
        guard current != lastAccessibilityState else { return }
        lastAccessibilityState = current
        Log.info("accessibility permission \(current ? "granted" : "revoked")")
        onEvent?(.accessibilityChanged(current))
        if current {
            // The observer could not have been attached without permission.
            handleActivation(NSWorkspace.shared.frontmostApplication)
        }
    }

    private var reconciliationScheduled = false

    private func scheduleFocusReconciliation() {
        guard !reconciliationScheduled else { return }
        reconciliationScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.reconciliationScheduled = false
            self?.handleActivation(NSWorkspace.shared.frontmostApplication)
        }
    }

    private func handleActivation(_ app: NSRunningApplication?) {
        guard let app, let bundleID = app.bundleIdentifier else {
            detachAXObserver()
            onEvent?(.terminalFocusChanged(nil))
            return
        }

        // Our own panel never takes focus, so seeing ourselves here means
        // something odd happened; either way it is not a focus change.
        if bundleID == Bundle.main.bundleIdentifier { return }

        guard let terminal = CaretTracker.Terminal(rawValue: bundleID) else {
            detachAXObserver()
            onEvent?(.terminalFocusChanged(nil))
            return
        }

        attachAXObserver(pid: app.processIdentifier)
        onEvent?(.terminalFocusChanged(terminal))
    }

    // MARK: - Accessibility observer

    private func attachAXObserver(pid: pid_t) {
        guard CaretTracker.hasAccessibilityPermission else { return }
        guard observedPID != pid else { return }
        detachAXObserver()

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let instance = Unmanaged<TerminalObserver>.fromOpaque(refcon).takeUnretainedValue()
            instance.onEvent?(.terminalGeometryChanged)
        }

        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else {
            Log.debug("could not create AX observer for pid \(pid)")
            return
        }

        let element = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        // Every way the caret can move without the user typing.
        let notifications: [String] = [
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification,
            kAXWindowMovedNotification,
            kAXWindowResizedNotification,
            kAXWindowMiniaturizedNotification,
            kAXFocusedUIElementChangedNotification,
            kAXApplicationHiddenNotification,
        ]
        for name in notifications {
            let status = AXObserverAddNotification(observer, element, name as CFString, refcon)
            if status != .success && status != .notificationAlreadyRegistered {
                Log.debug("AX \(name) not available on pid \(pid): \(status.rawValue)")
            }
        }

        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .defaultMode
        )

        axObserver = observer
        observedElement = element
        observedPID = pid
        Log.debug("watching terminal pid \(pid)")
    }

    private func detachAXObserver() {
        if let axObserver {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(axObserver),
                .defaultMode
            )
        }
        axObserver = nil
        observedElement = nil
        observedPID = nil
    }
}
