import AppKit
import Foundation
import FiglessCore
import FiglessProto

/// The whole app, wired together.
///
/// Data flows one way for the common case: zsh reports an edit, the popup is
/// told, the popup computes suggestions and asks to be positioned and sized,
/// and the window moves. The one place that reverses is insertion, where the
/// popup asks for a buffer edit and it goes back down to zsh.
public final class AutocompleteService: NSObject {
    public struct Configuration {
        public var version: String
        public var appBundleRoot: URL
        public var iconsDirectory: URL
        public var cliPath: String?
        public var bundlePath: String?

        public init(version: String, appBundleRoot: URL, iconsDirectory: URL,
                    cliPath: String?, bundlePath: String?) {
            self.version = version
            self.appBundleRoot = appBundleRoot
            self.iconsDirectory = iconsDirectory
            self.cliPath = cliPath
            self.bundlePath = bundlePath
        }
    }

    public let settings: SettingsStore
    public let state: SettingsStore
    public let specStore: SpecStore
    public let sessions = ShellSessionRegistry()

    private let configuration: Configuration
    private let caretTracker = CaretTracker()
    private let terminalObserver = TerminalObserver()
    private let notifications = NotificationBus()
    private let processRunner: ProcessRunner
    private let history = HistoryStore()
    private var server: UnixSocketServer!
    private var webview: WebviewController!
    private var window: AutocompleteWindowController!
    private var dispatcher: APIDispatcher!
    private var settingsWatcher: FileWatcher?

    /// Set by the popup via `UpdateApplicationPropertiesRequest` whenever the
    /// suggestion list changes. This is the single source of truth for whether
    /// a keypress belongs to the popup or to the shell, and answering from it
    /// is what keeps the key round trip to one socket hop.
    private var interceptKeystrokes = false
    private var popupHasSuggestions = false
    /// Read from the socket queue while answering a keystroke, written from the
    /// main thread, so it is a lock rather than a plain property.
    private let popupIsVisible = Atomic(false)
    private var focusedTerminal: CaretTracker.Terminal?

    public init(configuration: Configuration) {
        self.configuration = configuration
        self.settings = SettingsStore(url: Paths.settingsFile)
        self.state = SettingsStore(url: Paths.stateFile)
        self.specStore = SpecStore()
        self.processRunner = ProcessRunner(
            defaultTimeout: max(1, settings.double(SettingKey.scriptTimeout, default: 5))
        )
        super.init()
    }

    // MARK: - Lifecycle

    public func start() throws {
        try Paths.ensureDirectories()
        Log.configure(verbose: settings.bool(SettingKey.verboseLogging, default: false))

        buildWebview()
        buildWindow()
        buildDispatcher()
        try buildServer()
        watchSettings()
        startTerminalObserver()

        webview.load()
    }

    public func stop() {
        terminalObserver.stop()
        server?.stop()
        settingsWatcher?.stop()
        window?.hide()
    }

    private func buildWebview() {
        let assetProvider = AssetProvider(iconsDirectory: configuration.iconsDirectory)
        let constants = WebviewController.Constants(
            version: configuration.version,
            cliPath: configuration.cliPath,
            bundlePath: configuration.bundlePath,
            themes: availableThemes(),
            environment: baseEnvironment()
        )
        webview = WebviewController(
            appRoot: configuration.appBundleRoot,
            specStore: specStore,
            assetProvider: assetProvider,
            constants: constants
        )
        webview.onRequest = { [weak self] payload in
            self?.dispatcher.handle(payload)
        }
        webview.onReady = { [weak self] in
            self?.pushCurrentState()
        }
        notifications.send = { [weak self] data in
            self?.webview.send(data)
        }
    }

    private func buildWindow() {
        window = AutocompleteWindowController(
            contentView: webview.webView,
            caretTracker: caretTracker,
            settings: settings
        )
    }

    private func buildDispatcher() {
        let environment = APIDispatcher.Environment(
            positionWindow: { [weak self] size, anchor, dryRun in
                guard let self else {
                    return AutocompleteWindowController.Geometry(isAbove: false, isClipped: false)
                }
                return self.positionWindow(size: size, anchor: anchor, dryRun: dryRun)
            },
            insertText: { [weak self] sessionID, edit in
                self?.insert(edit, into: sessionID) ?? false
            },
            setInterceptKeystrokes: { [weak self] intercept, hasSuggestions, sessionID in
                self?.setIntercept(intercept, hasSuggestions: hasSuggestions, sessionID: sessionID)
            },
            activeSessionCWD: { [weak self] in
                self?.sessions.active?.cwd
            },
            sessionEnvironment: { [weak self] sessionID in
                self?.environment(for: sessionID) ?? [:]
            },
            focusWindow: { _ in
                // figless never takes focus. The popup asks for this when it
                // wants keyboard input, which it does not have and must not
                // get: taking focus would pull the caret out of the terminal.
            }
        )

        dispatcher = APIDispatcher(
            settings: settings,
            state: state,
            notifications: notifications,
            processRunner: processRunner,
            history: history,
            environment: environment
        )
        dispatcher.send = { [weak self] data in
            self?.webview.send(data)
        }
    }

    private func buildServer() throws {
        server = UnixSocketServer(path: Paths.shellSocket.path, label: "com.figless.shell")
        server.onConnect = { [weak self] connection in
            connection.onLine = { [weak self, weak connection] line in
                guard let self, let connection else { return }
                self.handle(line: line, from: connection)
            }
            connection.onClose = { [weak self, weak connection] in
                guard let self, let connection else { return }
                DispatchQueue.main.async {
                    self.sessions.remove(connectionID: connection.id)
                    if self.sessions.active == nil { self.hidePopup() }
                }
            }
        }
        try server.start()
    }

    private func watchSettings() {
        settings.onChange = { [weak self] values in
            guard let self else { return }
            Log.configure(verbose: self.settings.bool(SettingKey.verboseLogging, default: false))
            self.notifications.postSettingsChanged(jsonBlob: self.settings.jsonBlob())
            if !self.settings.isEnabled { self.hidePopup() }
            _ = values
        }
        state.onChange = { [weak self] _ in
            guard let self else { return }
            self.notifications.postLocalStateChanged(jsonBlob: self.state.jsonBlob())
        }
        settingsWatcher = FileWatcher(url: Paths.settingsFile) { [weak self] in
            self?.settings.reload()
        }
        settingsWatcher?.start()
    }

    private func startTerminalObserver() {
        terminalObserver.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .terminalFocusChanged(let terminal):
                self.focusedTerminal = terminal
                if terminal == nil {
                    self.hidePopup()
                } else {
                    self.refreshCaret()
                }
            case .terminalGeometryChanged:
                self.refreshCaret()
            case .accessibilityChanged(let enabled):
                self.notifications.postAccessibilityChanged(enabled: enabled)
                if !enabled { self.hidePopup() }
            }
        }
        terminalObserver.start()
    }

    // MARK: - Shell messages

    private func handle(line: Data, from connection: UnixSocketServer.Connection) {
        guard let message = try? ShellWire.decode(ShellMessage.self, from: line) else {
            Log.warn("could not decode shell message")
            return
        }

        switch message {
        case .key(let key):
            // Answered on the socket queue with no hop to the main thread: this
            // is in the path between the user pressing a key and zsh deciding
            // what to do, and a thread hop here would be felt as input lag.
            let consumed = shouldConsume(key: key.key, connection: connection)
            let expectEdit = consumed
                && Keybindings.action(for: key.key, settings: settings)
                    .map(Keybindings.actionProducesEdit) == true
            connection.send(line: HostMessage.keyVerdict(
                .init(serial: key.serial, consumed: consumed, expectEdit: expectEdit)
            ).shellLine())
            if consumed {
                DispatchQueue.main.async { [weak self] in
                    self?.forwardKeypress(key, connection: connection)
                }
            }

        default:
            DispatchQueue.main.async { [weak self] in
                self?.handleOnMain(message, connection: connection)
            }
        }
    }

    private func handleOnMain(_ message: ShellMessage, connection: UnixSocketServer.Connection) {
        switch message {
        case .hello(let hello):
            let session = sessions.register(hello: hello, connection: connection)
            if !settings.isEnabled { session.send(.mute(true)) }

        case .edit(let edit):
            guard let session = sessions.session(forConnection: connection.id) else { return }
            guard session.apply(edit) else { return }
            sessions.setActive(session.id)
            handleEdit(session)

        case .prompt(let prompt):
            guard let session = sessions.session(forConnection: connection.id) else { return }
            let previousCWD = session.cwd
            session.apply(prompt)
            notifications.postPrompt(sessionID: session.id, context: session.shellContext)
            if previousCWD != session.cwd {
                notifications.postLocationChanged(sessionID: session.id, directory: session.cwd)
                // Generator caches are keyed by directory; a `cd` invalidates
                // branch lists, npm scripts and everything else project-shaped.
                webview.emit(event: "clear-cache", payload: "{}")
            }
            hidePopup()

        case .preexec:
            guard let session = sessions.session(forConnection: connection.id) else { return }
            session.markRunningCommand()
            dispatcher.cancelActiveRuns()
            hidePopup()

        case .paste:
            guard sessions.session(forConnection: connection.id) != nil else { return }
            // Whatever is on screen was computed for the line as it was before
            // the paste, and the pasted line may not be reported until the
            // next key is typed. The popup comes down now, and is told so that
            // it stays down until the line next changes by typing.
            hidePopup()
            notifications.postEvent(name: "paste", payload: "{}")

        case .bye:
            sessions.remove(connectionID: connection.id)
            if sessions.active == nil { hidePopup() }

        case .key:
            break // handled on the socket queue
        }
    }

    private func handleEdit(_ session: ShellSession) {
        guard settings.isEnabled else {
            hidePopup()
            return
        }
        guard !isDisabledCommand(session.buffer) else {
            hidePopup()
            return
        }

        if session.buffer.isEmpty {
            hidePopup()
        }

        // A new keystroke makes any in-flight generator output stale.
        dispatcher.cancelActiveRuns()

        refreshCaret()
        notifications.postEditBuffer(
            sessionID: session.id,
            buffer: session.buffer,
            cursor: session.cursor,
            context: session.shellContext
        )
    }

    /// Commands the user asked figless to stay out of, e.g. `ssh` or an editor.
    private func isDisabledCommand(_ buffer: String) -> Bool {
        let disabled = settings.stringArray(SettingKey.disableForCommands)
        guard !disabled.isEmpty else { return false }
        let firstToken = buffer.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        let name = (firstToken as NSString).lastPathComponent
        return disabled.contains(name)
    }

    // MARK: - Keys

    /// Decide whether the popup owns a key, without involving the webview.
    ///
    /// Everything needed is already here: the popup reports its suggestion
    /// state as it changes, so this is a lookup, and the shell gets its answer
    /// in the time it takes to write a line to a socket.
    private func shouldConsume(key: String, connection: UnixSocketServer.Connection) -> Bool {
        guard settings.isEnabled else { return false }
        guard let action = Keybindings.action(for: key, settings: settings) else { return false }

        if Keybindings.actionRequiresVisiblePopup(action) {
            return interceptKeystrokes && popupHasSuggestions && popupIsVisible.get()
        }
        // `hideAutocomplete` only matters while something is on screen.
        return popupIsVisible.get()
    }

    private func forwardKeypress(_ key: ShellMessage.Key,
                                 connection: UnixSocketServer.Connection) {
        guard let session = sessions.session(forConnection: connection.id),
              let action = Keybindings.action(for: key.key, settings: settings)
        else { return }

        notifications.postKeybinding(
            action: action,
            keyEvent: Keybindings.keyEvent(for: key.key),
            context: session.shellContext
        )
    }

    private func setIntercept(_ intercept: Bool, hasSuggestions: Bool, sessionID: String?) {
        interceptKeystrokes = intercept
        popupHasSuggestions = hasSuggestions
    }

    /// Whether the popup may be on screen at all, independent of whether it
    /// currently has anything to show.
    private var canShowPopup: Bool {
        settings.isEnabled
            && focusedTerminal != nil
            && sessions.active != nil
            && !(sessions.active?.isRunningCommand ?? true)
    }

    private func showPopup() {
        guard canShowPopup, window.hasCaret else {
            hidePopup()
            return
        }
        guard !window.isVisible else { return }
        window.show()
        popupIsVisible.set(true)
        sessions.active?.setVisible(true)
    }

    private func hidePopup() {
        if window?.isVisible == true { window.hide() }
        popupIsVisible.set(false)
        sessions.all.forEach { $0.setVisible(false) }
    }

    // MARK: - Window

    /// Gap between the text cursor and the popup, matching the
    /// `autocomplete_padding` fig_desktop adds to every frame request.
    private static let caretPadding: CGFloat = 5

    private func positionWindow(size: CGSize?,
                                anchor: CGSize?,
                                dryRun: Bool) -> AutocompleteWindowController.Geometry {
        // The popup sizes itself from a resize observer, so this arrives on
        // whatever thread WebKit used; window geometry is main-thread only.
        if Thread.isMainThread {
            return applyFrame(size: size, anchor: anchor, dryRun: dryRun)
        }
        return DispatchQueue.main.sync {
            applyFrame(size: size, anchor: anchor, dryRun: dryRun)
        }
    }

    private func applyFrame(size: CGSize?,
                            anchor: CGSize?,
                            dryRun: Bool) -> AutocompleteWindowController.Geometry {
        // A 1x1 frame is how the popup says "nothing to show": its root element
        // collapses when there are no suggestions or when it has been
        // dismissed, and the resize observer reports that as a degenerate size.
        // fig_desktop reads exactly the same signal.
        let isHide = size.map { $0.width <= 1 || $0.height <= 1 } ?? false

        if isHide {
            if !dryRun { hidePopup() }
            return .init(isAbove: false, isClipped: false)
        }

        // Never move the popup over output that is still being written.
        if sessions.active?.isRunningCommand == true {
            if !dryRun { hidePopup() }
            return .init(isAbove: false, isClipped: false)
        }

        // Read the cursor position now, rather than trusting whatever the last
        // edit or window notification left behind. The popup should land where
        // the cursor is at the moment it appears.
        if !dryRun { updateCaret() }

        guard window.hasCaret else {
            // Nowhere to put it. Hiding is the only honest option: showing it
            // would park it in the corner of the screen.
            if !dryRun {
                Log.warn("no cursor position available, hiding the popup")
                hidePopup()
            }
            return .init(isAbove: false, isClipped: false)
        }

        let padded = anchor.map { CGSize(width: $0.width, height: $0.height + Self.caretPadding) }
        let geometry = window.setFrame(size: size, anchor: padded, dryRun: dryRun)

        if !dryRun { showPopup() }
        return geometry
    }

    /// Read the cursor position from the accessibility API.
    /// - Returns: true if a position was found.
    @discardableResult
    private func updateCaret() -> Bool {
        guard focusedTerminal != nil else {
            window.updateCaret(nil)
            return false
        }
        let caret = caretTracker.caretPosition()
        window.updateCaret(caret)
        return caret != nil
    }

    /// Follow the cursor while the popup is already on screen — after a window
    /// move, a resize, or the user typing.
    private func refreshCaret() {
        guard updateCaret() else {
            // No cursor means nowhere to put the popup, and leaving it at a
            // stale position is worse than hiding it.
            hidePopup()
            return
        }
        if window.isVisible {
            _ = window.setFrame(size: nil, anchor: nil, dryRun: false)
        }
    }

    // MARK: - Insertion

    private func insert(_ edit: InsertionTranslator.Edit, into sessionID: String?) -> Bool {
        let session: ShellSession?
        if let sessionID, !sessionID.isEmpty {
            session = sessions.session(id: sessionID) ?? sessions.active
        } else {
            session = sessions.active
        }
        guard let session else { return false }

        var adjusted = Self.inCharacters(edit, buffer: session.buffer, cursor: session.cursor)
        adjusted.generation = session.generation
        Log.debug("insert: delete \(adjusted.deleteBefore), insert \(adjusted.insert.count) chars")
        session.send(adjusted.hostMessage)
        return true
    }

    /// Convert an edit from the popup's units into zsh's.
    ///
    /// The popup counts in JavaScript string length, which is UTF-16 code
    /// units; zsh's `$CURSOR` and `$LBUFFER` count characters. They agree until
    /// something outside the BMP is involved — an emoji in a directory name, a
    /// non-BMP character in a branch — and then the popup asks to delete one
    /// more character than it meant to, quietly eating a character to the left.
    static func inCharacters(_ edit: InsertionTranslator.Edit,
                             buffer: String,
                             cursor: Int) -> InsertionTranslator.Edit {
        var adjusted = edit

        if edit.deleteBefore > 0 {
            let cursorUTF16 = NotificationBus.utf16Offset(in: buffer, characterOffset: cursor)
            let startUTF16 = max(0, cursorUTF16 - edit.deleteBefore)
            let startCharacters = NotificationBus.characterOffset(in: buffer, utf16Offset: startUTF16)
            adjusted.deleteBefore = max(0, cursor - startCharacters)
        }

        if edit.cursorLeft > 0 {
            // The offset is from the end of the inserted text.
            let insertedUTF16 = edit.insert.utf16.count
            let targetUTF16 = max(0, insertedUTF16 - edit.cursorLeft)
            let targetCharacters = NotificationBus.characterOffset(
                in: edit.insert, utf16Offset: targetUTF16)
            adjusted.cursorLeft = max(0, edit.insert.count - targetCharacters)
        }

        return adjusted
    }

    // MARK: - Environment

    private func environment(for sessionID: String?) -> [String: String] {
        if let sessionID, let session = sessions.session(id: sessionID) {
            return merged(session.hello.env, cwd: session.cwd)
        }
        if let active = sessions.active {
            return merged(active.hello.env, cwd: active.cwd)
        }
        return baseEnvironment()
    }

    private func merged(_ sessionEnv: [String: String], cwd: String) -> [String: String] {
        var env = sessionEnv
        env["PWD"] = cwd
        // Generators occasionally shell out to something that expects a TERM.
        // A dumb terminal is right here: nothing renders this output.
        env["TERM"] = "dumb"
        // Stop tools from paging or colourising output that is about to be
        // parsed as a suggestion list.
        env["PAGER"] = "cat"
        env["GIT_PAGER"] = "cat"
        env["NO_COLOR"] = "1"
        return env
    }

    private func baseEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        // An app launched from Finder or launchd inherits a bare PATH. Fall
        // back to the standard one so `figless doctor` and a first-run popup
        // are not completely blind before a shell has connected.
        if env["PATH"] == nil || env["PATH"]?.isEmpty == true {
            env["PATH"] = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        }
        return env
    }

    private func availableThemes() -> [String] {
        let builtin = ["dark", "light", "system"]
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: Paths.themesDir, includingPropertiesForKeys: nil
        ) else { return builtin }
        let custom = contents
            .filter { $0.pathExtension == "json" }
            .map { $0.deletingPathExtension().lastPathComponent }
        return builtin + custom
    }

    private func pushCurrentState() {
        notifications.postSettingsChanged(jsonBlob: settings.jsonBlob())
        notifications.postAccessibilityChanged(enabled: CaretTracker.hasAccessibilityPermission)
    }

    // MARK: - Introspection for the CLI

    public var diagnostics: Diagnostics {
        Diagnostics(
            version: configuration.version,
            accessibilityGranted: CaretTracker.hasAccessibilityPermission,
            sessionCount: sessions.count,
            activeSession: sessions.active.map { session in
                Diagnostics.Session(
                    id: session.id,
                    tty: session.hello.tty,
                    terminal: session.hello.terminal ?? "unknown",
                    cwd: session.cwd,
                    integrationVersion: session.hello.integrationVersion
                )
            },
            popupVisible: window?.isVisible ?? false,
            popupRendererLoaded: webview?.isLoaded ?? false,
            specsInstalled: specStore.isInstalled,
            specFileCount: specStore.installedSpecFileCount(),
            specMetadata: specStore.metadata(),
            focusedTerminal: focusedTerminal?.rawValue
        )
    }

    /// What the accessibility API reports right now, for `figless doctor`.
    public struct CaretProbe: Codable {
        public var frontmostApp: String?
        public var isKnownTerminal: Bool
        public var accessibilityGranted: Bool
        public var x: Double?
        public var y: Double?
        public var height: Double?
        public var windowFrame: [Double]?
        public var focusedRole: String?
        public var selectionLength: Int?
        public var failure: String?
        public var axErrorCode: Int32?
    }

    public func probeCaret() -> CaretProbe {
        let bundleID = CaretTracker.frontmostBundleIdentifier
        let caret = caretTracker.caretPosition()
        let frame = caretTracker.focusedWindowFrame()
        let diagnosis = caretTracker.diagnose()
        return CaretProbe(
            frontmostApp: bundleID,
            isKnownTerminal: bundleID.flatMap { CaretTracker.Terminal(rawValue: $0) } != nil,
            accessibilityGranted: CaretTracker.hasAccessibilityPermission,
            x: caret.map { Double($0.x) },
            y: caret.map { Double($0.y) },
            height: caret.map { Double($0.height) },
            windowFrame: frame.map { [Double($0.minX), Double($0.minY),
                                      Double($0.width), Double($0.height)] },
            focusedRole: diagnosis.focusedRole,
            selectionLength: diagnosis.selectionLength,
            failure: diagnosis.failure,
            axErrorCode: diagnosis.axErrorCode
        )
    }

    public struct Diagnostics: Codable {
        public struct Session: Codable {
            public var id: String
            public var tty: String
            public var terminal: String
            public var cwd: String
            public var integrationVersion: String
        }

        public var version: String
        public var accessibilityGranted: Bool
        public var sessionCount: Int
        public var activeSession: Session?
        public var popupVisible: Bool
        public var popupRendererLoaded: Bool
        public var specsInstalled: Bool
        /// Spec files on disk, which can be zero while `specsInstalled` is true.
        public var specFileCount: Int
        public var specMetadata: SpecStore.Metadata?
        public var focusedTerminal: String?
    }
}
