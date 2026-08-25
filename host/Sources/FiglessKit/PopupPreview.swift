import AppKit
import Foundation
import FiglessCore
import FiglessProto

/// A window for working on the popup without a terminal.
///
/// Type a command line into the field and the real popup renders below it,
/// against the real spec store and with real generators running, so a change to
/// the UI can be checked in a couple of seconds instead of by opening iTerm2
/// and reproducing a state by hand.
///
/// Unlike the live popup this window does take focus, because you need to type
/// into it.
public final class PopupPreviewController: NSObject, NSWindowDelegate {
    private let appRoot: URL
    private let iconsDirectory: URL
    private let specStore: SpecStore
    private let settings = SettingsStore(url: Paths.settingsFile)
    private let state = SettingsStore(url: Paths.stateFile)
    private let notifications = NotificationBus()
    private let processRunner = ProcessRunner()
    private let history = HistoryStore()

    private var window: NSWindow?
    private var input: NSTextField?
    private var statusLabel: NSTextField?
    private var webview: WebviewController?
    private var dispatcher: APIDispatcher!
    private var popupContainer: NSView?
    private var popupSize = CGSize(width: 320, height: 140)
    private var sessionID = "preview"

    public init(appRoot: URL, iconsDirectory: URL, specStore: SpecStore) {
        self.appRoot = appRoot
        self.iconsDirectory = iconsDirectory
        self.specStore = specStore
        super.init()
    }

    public func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        build()
    }

    private func build() {
        let contentRect = NSRect(x: 0, y: 0, width: 720, height: 460)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "figless — popup preview"
        window.delegate = self
        window.center()
        window.isReleasedWhenClosed = false

        let container = NSView(frame: contentRect)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor

        let hint = NSTextField(labelWithString:
            "Type a command line. ↑ ↓ navigate, Tab inserts, Esc hides. Generators run for real.")
        hint.frame = NSRect(x: 16, y: contentRect.height - 34, width: contentRect.width - 32, height: 18)
        hint.textColor = NSColor(calibratedWhite: 0.55, alpha: 1)
        hint.font = .systemFont(ofSize: 11)
        hint.autoresizingMask = [.width, .minYMargin]
        container.addSubview(hint)

        let field = NSTextField(frame: NSRect(
            x: 16, y: contentRect.height - 68, width: contentRect.width - 32, height: 26))
        field.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        field.placeholderString = "git switch "
        field.delegate = self
        field.autoresizingMask = [.width, .minYMargin]
        container.addSubview(field)

        let status = NSTextField(labelWithString: "no suggestions")
        status.frame = NSRect(x: 16, y: 12, width: contentRect.width - 32, height: 16)
        status.textColor = NSColor(calibratedWhite: 0.45, alpha: 1)
        status.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        status.autoresizingMask = [.width, .maxYMargin]
        container.addSubview(status)

        // A backdrop roughly the colour of a terminal, so the popup's own
        // rounded corners and shadow are visible rather than blending into a
        // grey window.
        let popupHost = NSView(frame: NSRect(x: 16, y: 40, width: contentRect.width - 32,
                                             height: contentRect.height - 120))
        popupHost.wantsLayer = true
        popupHost.layer?.backgroundColor = NSColor(calibratedRed: 0.11, green: 0.12,
                                                   blue: 0.13, alpha: 1).cgColor
        popupHost.layer?.cornerRadius = 6
        popupHost.autoresizingMask = [.width, .height]
        container.addSubview(popupHost)

        window.contentView = container

        buildWebview(into: popupHost)

        self.window = window
        self.input = field
        self.statusLabel = status
        self.popupContainer = popupHost

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildWebview(into host: NSView) {
        let assetProvider = AssetProvider(iconsDirectory: iconsDirectory)
        let controller = WebviewController(
            appRoot: appRoot,
            specStore: specStore,
            assetProvider: assetProvider,
            constants: .init(
                version: FiglessVersion.current,
                cliPath: nil,
                bundlePath: nil,
                themes: ["dark", "light", "system"],
                environment: ProcessInfo.processInfo.environment
            )
        )

        let environment = APIDispatcher.Environment(
            positionWindow: { [weak self] size, _, dryRun in
                if let size, !dryRun { self?.resizePopup(to: size) }
                return .init(isAbove: false, isClipped: false)
            },
            insertText: { [weak self] _, edit in
                self?.applyToInput(edit)
                return true
            },
            setInterceptKeystrokes: { [weak self] _, hasSuggestions, _ in
                DispatchQueue.main.async {
                    self?.statusLabel?.stringValue = hasSuggestions
                        ? "suggestions: yes  ·  popup \(Int(self?.popupSize.width ?? 0))×\(Int(self?.popupSize.height ?? 0))"
                        : "no suggestions"
                }
            },
            activeSessionCWD: { FileManager.default.currentDirectoryPath },
            sessionEnvironment: { _ in ProcessInfo.processInfo.environment },
            focusWindow: { _ in }
        )

        dispatcher = APIDispatcher(
            settings: settings, state: state, notifications: notifications,
            processRunner: processRunner, history: history, environment: environment
        )
        dispatcher.send = { [weak controller] data in controller?.send(data) }
        notifications.send = { [weak controller] data in controller?.send(data) }
        controller.onRequest = { [weak self] payload in self?.dispatcher.handle(payload) }
        controller.onReady = { [weak self] in
            self?.notifications.postSettingsChanged(jsonBlob: self?.settings.jsonBlob() ?? "{}")
            self?.sendBuffer()
        }

        let webView = controller.webView!
        webView.frame = host.bounds
        webView.autoresizingMask = [.width, .height]
        host.addSubview(webView)
        controller.load()
        webview = controller
    }

    private func resizePopup(to size: CGSize) {
        popupSize = size
        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.popupContainer else { return }
            self.webview?.webView.frame = NSRect(
                x: 0, y: host.bounds.height - size.height,
                width: max(size.width, 1), height: max(size.height, 1))
        }
    }

    private func sendBuffer() {
        let buffer = input?.stringValue ?? ""
        var context = FigCommon_ShellContext()
        context.sessionID = sessionID
        context.currentWorkingDirectory = FileManager.default.currentDirectoryPath
        context.shellPath = "/bin/zsh"
        context.processName = "zsh"
        context.terminal = "preview"

        notifications.postEditBuffer(
            sessionID: sessionID,
            buffer: buffer,
            cursor: buffer.count,
            context: context
        )
    }

    private func applyToInput(_ edit: InsertionTranslator.Edit) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let field = self.input else { return }
            var text = field.stringValue
            let removal = min(edit.deleteBefore, text.count)
            text.removeLast(removal)
            text += edit.insert
            field.stringValue = text
            self.sendBuffer()
        }
    }

    private func press(_ key: String) {
        var context = FigCommon_ShellContext()
        context.sessionID = sessionID
        context.currentWorkingDirectory = FileManager.default.currentDirectoryPath
        guard let action = Keybindings.action(for: key, settings: settings) else { return }
        notifications.postKeybinding(
            action: action,
            keyEvent: Keybindings.keyEvent(for: key),
            context: context
        )
    }

    public func windowWillClose(_ notification: Notification) {
        window = nil
        input = nil
        webview = nil
        popupContainer = nil
    }
}

extension PopupPreviewController: NSTextFieldDelegate {
    public func controlTextDidChange(_ notification: Notification) {
        sendBuffer()
    }

    public func control(_ control: NSControl,
                        textView: NSTextView,
                        doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            press("up")
        case #selector(NSResponder.moveDown(_:)):
            press("down")
        case #selector(NSResponder.insertTab(_:)):
            press("tab")
        case #selector(NSResponder.insertNewline(_:)):
            press("enter")
        case #selector(NSResponder.cancelOperation(_:)):
            press("esc")
        default:
            return false
        }
        return true
    }
}
