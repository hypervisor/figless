import Foundation
import FiglessCore

/// `figless` — the companion CLI.
///
/// Everything it reports it either reads off disk itself or asks the running
/// app for, so it stays useful when the app is stopped, which is exactly when
/// you need `figless doctor`.
struct CLI {
    static func main() {
        var arguments = Array(CommandLine.arguments.dropFirst())
        let command = arguments.isEmpty ? "status" : arguments.removeFirst()

        switch command {
        case "status": status()
        case "doctor": doctor()
        case "enable": setEnabled(true)
        case "disable": setEnabled(false)
        case "install": install()
        case "uninstall": uninstall(arguments)
        case "update-specs": updateSpecs(arguments)
        case "autostart": autostart(arguments)
        case "start": start()
        case "stop": stop()
        case "restart": restart()
        case "preview": preview()
        case "caret": caret()
        case "settings": settings(arguments)
        case "logs": logs()
        case "version", "--version", "-v": print("figless \(FiglessVersion.current)")
        case "help", "--help", "-h": usage()
        default:
            fputs("figless: unknown command '\(command)'\n\n", stderr)
            usage()
            exit(2)
        }
    }

    // MARK: - status / doctor

    static func status() {
        let running = ControlClient.isAppRunning
        let integration = ShellIntegration.status()
        let store = SpecStore()

        print("figless \(FiglessVersion.current)")
        line("app running", running)
        line("shell integration", integration == .installed, detail: describe(integration))
        line("accessibility", accessibilityGranted(), detail: accessibilityDetail())
        let specFiles = store.installedSpecFileCount()
        line("specs installed", store.isInstalled && specFiles > 0,
             detail: specDetail(store, filesOnDisk: specFiles))
        line("autocomplete enabled", SettingsStore().isEnabled)
        print("  starts at login:  \(describe(LoginItem.status(app: locateApp())))")

        if running, let diagnostics = fetchDiagnostics() {
            let count = diagnostics["sessionCount"] as? Int ?? 0
            print("  connected shells: \(count)")
            if let session = diagnostics["activeSession"] as? [String: Any] {
                print("  active session:   \(session["terminal"] as? String ?? "?") "
                      + "\(session["tty"] as? String ?? "")")
            }
        }

        if !running || integration != .installed || specFiles == 0 {
            print("\nRun `figless doctor` for details.")
        }
    }

    static func doctor() {
        var problems: [String] = []
        var notes: [String] = []

        print("figless \(FiglessVersion.current)\n")

        // --- app
        let running = ControlClient.isAppRunning
        line("app running", running)
        if !running {
            problems.append("The app is not running. Start it with `figless start`.")
        }

        // --- accessibility
        let ax = accessibilityGranted()
        line("accessibility permission", ax, detail: accessibilityDetail())
        if !ax {
            problems.append("""
            Accessibility permission is not granted, so figless cannot find the \
            terminal cursor and the popup has nowhere to appear.

              System Settings > Privacy & Security > Accessibility

            If Figless is already listed there, the entry is stale rather than \
            missing: the permission is tied to the app's code signature, and an \
            ad-hoc signature changes on every rebuild. Remove the entry with the \
            minus button, add \(appPathForMessage()) again, and switch it on. \
            Then run `figless restart`.

            `./scripts/make-signing-cert.sh` stops that happening again.
            """)
        }

        // --- shell integration
        let integration = ShellIntegration.status()
        line("shell integration", integration == .installed, detail: describe(integration))
        switch integration {
        case .notInstalled:
            problems.append("Shell integration is not installed. Run `figless install`.")
        case .outdated:
            problems.append("The block in \(ShellIntegration.rcFile.path) points somewhere else. "
                            + "Run `figless install` to refresh it.")
        case .installed:
            let script = Paths.zshIntegrationFile
            if !FileManager.default.fileExists(atPath: script.path) {
                problems.append(".zshrc sources \(script.path), but that file is missing. "
                                + "Run `figless install`.")
            }
        }

        // --- shell
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? ""
        let isZsh = shell.hasSuffix("zsh")
        line("shell is zsh", isZsh, detail: shell.isEmpty ? "unknown" : shell)
        if !isZsh && !shell.isEmpty {
            notes.append("Your login shell is \(shell). figless currently only supports zsh.")
        }

        // --- terminal
        let terminal = detectTerminal()
        line("terminal", terminal != nil, detail: terminal ?? "unknown")
        if terminal == nil {
            notes.append("Could not identify the terminal. figless targets iTerm2 and Terminal.app; "
                         + "other terminals may not report a cursor position.")
        }

        // --- specs
        let store = SpecStore()
        let specFiles = store.isInstalled ? store.installedSpecFileCount() : 0
        line("spec store", store.isInstalled && specFiles > 0,
             detail: specDetail(store, filesOnDisk: specFiles))
        if !store.isInstalled {
            problems.append("No specs installed. Run `figless update-specs`.")
        } else if specFiles == 0 {
            // index.json is generated from the upstream source tree, so it
            // lists every completion even when nothing compiled. That store
            // looks healthy everywhere else and completes nothing at all.
            problems.append("The spec store has an index but no spec files, so nothing can "
                            + "complete: the popup comes up empty. Reinstall the bundled "
                            + "collection with `figless update-specs --force`, or rebuild it "
                            + "from upstream with `figless update-specs --latest`.")
        } else if let claimed = store.metadata()?.specCount, specFiles * 2 < claimed {
            notes.append("The store holds \(specFiles) spec files but its index lists \(claimed) "
                         + "completions, so most commands will not complete. Rebuild it with "
                         + "`figless update-specs --latest`.")
        }
        let localSpecs = SpecStore.discoverLocalSpecs(in: Paths.localSpecsDir)
        if !localSpecs.isEmpty {
            print("  local overrides:  \(localSpecs.count) in \(Paths.localSpecsDir.path)")
        }

        // --- sockets and live state
        if running {
            let start = Date()
            let pong = (try? ControlClient.send(.ping)) != nil
            let latency = Date().timeIntervalSince(start) * 1000
            line("control socket", pong, detail: String(format: "%.1f ms round trip", latency))

            if let diagnostics = fetchDiagnostics() {
                let count = diagnostics["sessionCount"] as? Int ?? 0
                line("edit-buffer connection", count > 0,
                     detail: "\(count) shell\(count == 1 ? "" : "s") connected")
                if count == 0 {
                    problems.append("No shell is connected. Open a new terminal tab, "
                                    + "or run `exec zsh` in this one, after installing the integration.")
                }
                if let session = diagnostics["activeSession"] as? [String: Any] {
                    let reported = session["integrationVersion"] as? String ?? ""
                    let matches = reported == FiglessVersion.shellIntegration
                    line("integration version", matches,
                         detail: matches ? reported
                                         : "shell reports \(reported.isEmpty ? "none" : reported), "
                                         + "app expects \(FiglessVersion.shellIntegration)")
                    if !matches {
                        problems.append("A connected shell is running an older integration. "
                                        + "Run `figless install`, then open a new tab.")
                    }
                    print("  active session:   \(session["terminal"] as? String ?? "?") "
                          + "\(session["tty"] as? String ?? "") in \(session["cwd"] as? String ?? "?")")
                }
                let rendererLoaded = diagnostics["popupRendererLoaded"] as? Bool ?? false
                let popupVisible = diagnostics["popupVisible"] as? Bool ?? false
                line("popup renderer", rendererLoaded,
                     detail: rendererLoaded ? (popupVisible ? "visible" : "idle") : "did not load")
                if !rendererLoaded {
                    problems.append("The popup UI did not load, so there is nothing to show even "
                                    + "when suggestions are found. Run `figless restart`; if it "
                                    + "persists the app bundle is incomplete, so rebuild it with "
                                    + "scripts/build.sh.")
                }

                // The popup is placed against the focused terminal's cursor, so
                // with no terminal in front there is nowhere for it to go. Worth
                // saying, because every other check here can still pass.
                if count > 0, (diagnostics["focusedTerminal"] as? String) == nil {
                    notes.append("No terminal is focused, so the popup has nowhere to appear right "
                                 + "now. That is expected when this ran from another app or with "
                                 + "the screen locked. Check it by typing in your terminal.")
                }
            }
        } else {
            line("control socket", false, detail: "app not running")
        }

        // --- enabled
        let enabled = SettingsStore().isEnabled
        line("autocomplete enabled", enabled)
        if !enabled {
            notes.append("Autocomplete is disabled. Run `figless enable`.")
        }

        // --- autostart
        //
        // Optional, so not having it is not a failure: it is reported as a
        // plain line, and only a stale one is a problem.
        let autostart = LoginItem.status(app: locateApp())
        print("  starts at login:  \(describe(autostart))")
        switch autostart {
        case .installed, .notInstalled:
            break
        case .outdated(let found):
            problems.append("The login item starts \(found), which is not the app this CLI "
                            + "belongs to. Run `figless autostart on` to point it here.")
        }

        if !problems.isEmpty {
            print("\nProblems:")
            for problem in problems { print("  • \(problem)") }
        }
        if !notes.isEmpty {
            print("\nNotes:")
            for note in notes { print("  • \(note)") }
        }
        if problems.isEmpty && notes.isEmpty {
            print("\nEverything looks fine.")
        }
        exit(problems.isEmpty ? 0 : 1)
    }

    // MARK: - install / uninstall

    static func install() {
        do {
            try Paths.ensureDirectories()
            try installIntegrationScript()

            let changed = try ShellIntegration.install()
            if changed {
                print("Added the figless block to \(ShellIntegration.rcFile.path).")
                print("Open a new terminal tab, or run `exec zsh`, to pick it up.")
            } else {
                print("Shell integration is already installed and current.")
            }
        } catch {
            fputs("figless: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    /// Put `figless.zsh` where the `.zshrc` block will source it from.
    ///
    /// The rc file only ever points at this one path, so updating figless never
    /// needs to touch the user's rc file again. A symlink placed by
    /// `install-dev.sh --link` is left alone, so editing the checkout keeps
    /// working.
    static func installIntegrationScript() throws {
        let destination = Paths.zshIntegrationFile
        let fm = FileManager.default

        if let attributes = try? fm.attributesOfItem(atPath: destination.path),
           attributes[.type] as? FileAttributeType == .typeSymbolicLink {
            return
        }

        guard let source = locateIntegrationSource() else {
            if fm.fileExists(atPath: destination.path) { return }
            throw CLIError.message("""
            could not find figless.zsh to install. Run this from a checkout,             or reinstall Figless.app.
            """)
        }
        if source.standardizedFileURL == destination.standardizedFileURL { return }

        try fm.createDirectory(at: destination.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: source, to: destination)
    }

    static func locateIntegrationSource() -> URL? {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("shell/figless.zsh"))
        }
        if let app = locateApp() {
            candidates.append(app.appendingPathComponent("Contents/Resources/shell/figless.zsh"))
        }
        var directory = Paths.executableFile.deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(directory.appendingPathComponent("shell/figless.zsh"))
            directory = directory.deletingLastPathComponent()
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    enum CLIError: Error, LocalizedError {
        case message(String)
        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    static func uninstall(_ arguments: [String]) {
        let purge = arguments.contains("--purge")
        do {
            let changed = try ShellIntegration.uninstall()
            print(changed
                  ? "Removed the figless block from \(ShellIntegration.rcFile.path)."
                  : "No figless block found in \(ShellIntegration.rcFile.path).")
        } catch {
            fputs("figless: could not update \(ShellIntegration.rcFile.path): "
                  + "\(error.localizedDescription)\n", stderr)
            exit(1)
        }

        bootout()
        if (try? LoginItem.uninstall()) == true {
            print("Removed the login item.")
        }

        if ControlClient.isAppRunning {
            _ = try? ControlClient.send(.quit)
            print("Stopped the app.")
        }

        if purge {
            for directory in [Paths.dataDir, Paths.configDir] {
                try? FileManager.default.removeItem(at: directory)
                print("Removed \(directory.path).")
            }
        } else {
            print("Left \(Paths.configDir.path) and \(Paths.dataDir.path) in place "
                  + "(use `--purge` to remove them).")
        }
        print("Open a new terminal tab to finish.")
    }

    // MARK: - autostart

    /// `figless autostart [on|off|status]` — the launchd agent that starts the
    /// app at login.
    ///
    /// Writing the plist is only half of it: launchd has to be told about it
    /// too, or the agent first takes effect one login later, which reads as
    /// "it did not work".
    static func autostart(_ arguments: [String]) {
        let action = arguments.first ?? "status"
        switch action {
        case "status", "":
            print(describe(LoginItem.status(app: locateApp())))
        case "on", "enable":
            guard let app = locateApp() else {
                fputs("figless: could not find Figless.app. Build it with `scripts/build.sh`.\n", stderr)
                exit(1)
            }
            do {
                let changed = try LoginItem.install(app: app)
                // Reload either way: the plist can be current while launchd has
                // never been told about it, e.g. after a --purge.
                bootout()
                // Hand the running instance over to launchd rather than leaving
                // it beside the agent, where the second copy loses the race for
                // the socket and exits.
                stop(quiet: true)
                guard bootstrap() else {
                    fputs("figless: wrote \(LoginItem.plistFile.path) but launchctl would not "
                          + "load it. It will still take effect at your next login.\n", stderr)
                    exit(1)
                }
                // launchd returns before the app has bound its sockets, and a
                // `figless status` straight after this should not say it is
                // down.
                if !waitUntil({ ControlClient.isAppRunning }) {
                    fputs("figless: the login item is installed but the app did not come up. "
                          + "Try `figless doctor`.\n", stderr)
                    exit(1)
                }
                print(changed
                      ? "figless will start at login, from \(app.path)."
                      : "figless already starts at login, from \(app.path).")
                if app.path.contains("/out/Figless.app") {
                    print("That is a build inside a checkout, so moving or deleting the checkout "
                          + "stops it working. `make install-app` copies it to ~/Applications.")
                }
            } catch {
                fputs("figless: could not write \(LoginItem.plistFile.path): "
                      + "\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        case "off", "disable":
            // bootout stops whatever the agent started, and "do not start it at
            // login" is not "stop it now", so put it back.
            let wasRunning = ControlClient.isAppRunning
            bootout()
            do {
                let removed = try LoginItem.uninstall()
                if wasRunning && !ControlClient.isAppRunning { start(quiet: true) }
                print(removed
                      ? "figless will no longer start at login."
                      : "figless was not set to start at login.")
            } catch {
                fputs("figless: could not remove \(LoginItem.plistFile.path): "
                      + "\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        default:
            fputs("figless: unknown argument '\(action)'. Use `figless autostart on|off|status`.\n",
                  stderr)
            exit(2)
        }
    }

    static var guiDomain: String { "gui/\(getuid())" }

    @discardableResult
    static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Unload the agent, leaving a running app alone.
    ///
    /// `bootout` kills what the agent started, so this deliberately runs before
    /// the app would be started again, never as a way to stop figless.
    static func bootout() {
        launchctl(["bootout", "\(guiDomain)/\(LoginItem.label)"])
    }

    static func bootstrap() -> Bool {
        launchctl(["bootstrap", guiDomain, LoginItem.plistFile.path]) == 0
    }

    // MARK: - specs

    static func updateSpecs(_ arguments: [String]) {
        guard let script = locateScript("update-specs.sh") else {
            fputs("figless: could not find the spec update script. "
                  + "Run it from a checkout, or reinstall figless.\n", stderr)
            exit(1)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path] + arguments
        do {
            try process.run()
        } catch {
            fputs("figless: could not run \(script.path): \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        process.waitUntilExit()

        if process.terminationStatus == 0, ControlClient.isAppRunning {
            _ = try? ControlClient.send(.reloadSpecs)
        }
        exit(process.terminationStatus)
    }

    // MARK: - lifecycle

    /// Wait until `condition` holds, or give up.
    /// - Returns: whether it held.
    @discardableResult
    static func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }

    @discardableResult
    static func start(quiet: Bool = false) -> Bool {
        if ControlClient.isAppRunning {
            if !quiet { print("figless is already running.") }
            return true
        }
        guard let app = locateApp() else {
            fputs("figless: could not find Figless.app. Build it with `scripts/build.sh`.\n", stderr)
            exit(1)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", app.path]
        try? process.run()
        process.waitUntilExit()

        // Wait for the sockets to be bound, so `figless start && figless status`
        // reports the truth rather than a race.
        if waitUntil({ ControlClient.isAppRunning }) {
            if !quiet { print("Started figless.") }
            return true
        }
        fputs("figless: started the app but it did not come up. Try `figless doctor`.\n", stderr)
        return false
    }

    /// Stop the app and wait for it to actually be gone.
    ///
    /// The app terminates a moment after acknowledging the request, so
    /// returning immediately would let `restart` see it as still running and
    /// decline to start it — which is exactly what used to happen.
    @discardableResult
    static func stop(quiet: Bool = false) -> Bool {
        guard ControlClient.isAppRunning else {
            if !quiet { print("figless is not running.") }
            return true
        }
        _ = try? ControlClient.send(.quit)

        if waitUntil({ !ControlClient.isAppRunning }) {
            if !quiet { print("Stopped figless.") }
            return true
        }
        fputs("figless: the app did not stop.\n", stderr)
        return false
    }

    static func restart() {
        guard stop(quiet: true) else { exit(1) }
        guard start(quiet: true) else { exit(1) }
        print("Restarted figless.")
    }

    /// Where does the app think the cursor is, right now?
    ///
    /// Run it from the terminal you want to check, then click back into that
    /// terminal within the two seconds. If it reports a position, the popup has
    /// somewhere to go; if it does not, that is why nothing appears.
    static func caret() {
        guard ControlClient.isAppRunning else {
            fputs("figless: the app is not running. Start it with `figless start`.\n", stderr)
            exit(1)
        }

        print("Click into the terminal window you want to check...")
        Thread.sleep(forTimeInterval: 2)

        guard let response = try? ControlClient.send(.caret),
              let json = response.json,
              let data = json.data(using: .utf8),
              let probe = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            fputs("figless: could not read the cursor position.\n", stderr)
            exit(1)
        }

        let app = probe["frontmostApp"] as? String ?? "unknown"
        let known = probe["isKnownTerminal"] as? Bool ?? false
        let granted = probe["accessibilityGranted"] as? Bool ?? false
        _ = app

        line("accessibility", granted)
        line("frontmost app", known, detail: app + (known ? "" : " (not a terminal figless follows)"))

        if let x = probe["x"] as? Double, let y = probe["y"] as? Double {
            let height = probe["height"] as? Double ?? 0
            line("cursor position", true,
                 detail: String(format: "x %.0f, y %.0f, row height %.0f", x, y, height))
            if let frame = probe["windowFrame"] as? [Double], frame.count == 4 {
                print(String(format: "  terminal window:      x %.0f, y %.0f, %.0f x %.0f",
                             frame[0], frame[1], frame[2], frame[3]))
            }
            print("\nThe popup has somewhere to go.")
        } else {
            line("cursor position", false, detail: probe["failure"] as? String ?? "not reported")

            if let role = probe["focusedRole"] as? String {
                print("  focused element:      \(role)")
            }
            if let length = probe["selectionLength"] as? Int {
                print("  selection length:     \(length)")
            }
            if let code = probe["axErrorCode"] as? Int32 ?? (probe["axErrorCode"] as? Int).map(Int32.init) {
                print("  accessibility error:  \(code) \(Self.axErrorName(code))")
            }

            print("")
            if granted == false {
                print("""
                figless does not have Accessibility permission.

                System Settings > Privacy & Security > Accessibility. If Figless
                is already listed, the entry is stale — the permission is tied to
                the app's code signature, and it changed when the app was rebuilt.
                Select it, press the minus button to remove it, then add
                \(CLI.appPathForMessage()) again and make sure it is switched on.

                Then run `figless restart`.
                """)
            } else if known == false {
                print("Focus a terminal window and run this again.")
            } else {
                print("""
                The terminal is focused and figless has permission, but the
                terminal did not answer with a cursor rectangle. Please report
                this along with the lines above.
                """)
            }
            exit(1)
        }
    }

    static func appPathForMessage() -> String {
        locateApp()?.path ?? "Figless.app"
    }

    /// The AXError values worth naming; anything else is shown as a number.
    static func axErrorName(_ code: Int32) -> String {
        switch code {
        case 0: return "(success)"
        case -25200: return "(AXErrorFailure)"
        case -25201: return "(AXErrorIllegalArgument)"
        case -25202: return "(AXErrorInvalidUIElement)"
        case -25204: return "(AXErrorCannotComplete)"
        case -25205: return "(AXErrorAttributeUnsupported)"
        case -25206: return "(AXErrorActionUnsupported)"
        case -25211: return "(AXErrorNotImplemented)"
        case -25212: return "(AXErrorNoValue)"
        case -25204 - 1: return "(AXErrorAPIDisabled)"
        default: return ""
        }
    }

    static func preview() {
        guard ControlClient.isAppRunning else {
            fputs("figless: the app is not running. Start it with `figless start`.\n", stderr)
            exit(1)
        }
        guard let response = try? ControlClient.send(.preview), response.ok else {
            fputs("figless: could not open the preview window.\n", stderr)
            exit(1)
        }
        print("Opened the popup preview.")
    }

    // MARK: - settings

    static func setEnabled(_ enabled: Bool) {
        let store = SettingsStore()
        do {
            try store.set(SettingKey.enabled, to: enabled)
            if ControlClient.isAppRunning {
                _ = try? ControlClient.send(.reloadSettings)
            }
            print(enabled ? "Autocomplete enabled." : "Autocomplete disabled.")
        } catch {
            fputs("figless: could not write \(Paths.settingsFile.path): "
                  + "\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func settings(_ arguments: [String]) {
        let store = SettingsStore()
        guard let action = arguments.first else {
            print(store.jsonBlob())
            return
        }

        switch action {
        case "get":
            guard arguments.count >= 2 else {
                fputs("usage: figless settings get <key>\n", stderr)
                exit(2)
            }
            let value = store.value(arguments[1])
            print(value.map { "\($0)" } ?? "(unset)")

        case "set":
            guard arguments.count >= 3 else {
                fputs("usage: figless settings set <key> <value>\n", stderr)
                exit(2)
            }
            let raw = arguments[2]
            let parsed: Any = (try? JSONSerialization.jsonObject(
                with: Data(raw.utf8), options: [.fragmentsAllowed])) ?? raw
            do {
                try store.set(arguments[1], to: parsed)
                if ControlClient.isAppRunning { _ = try? ControlClient.send(.reloadSettings) }
                print("\(arguments[1]) = \(parsed)")
            } catch {
                fputs("figless: could not write settings: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

        case "unset":
            guard arguments.count >= 2 else {
                fputs("usage: figless settings unset <key>\n", stderr)
                exit(2)
            }
            try? store.set(arguments[1], to: nil)
            if ControlClient.isAppRunning { _ = try? ControlClient.send(.reloadSettings) }
            print("unset \(arguments[1])")

        case "path":
            print(Paths.settingsFile.path)

        default:
            fputs("usage: figless settings [get|set|unset|path]\n", stderr)
            exit(2)
        }
    }

    static func logs() {
        let url = Log.logFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("No log file. Logging is off by default; turn it on with:")
            print("  figless settings set \(SettingKey.verboseLogging) true")
            return
        }
        print(url.path)
    }

    // MARK: - helpers

    static func fetchDiagnostics() -> [String: Any]? {
        guard let response = try? ControlClient.send(.diagnostics),
              let json = response.json,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object
    }

    /// The CLI is a separate process from the app, so it cannot read the app's
    /// accessibility grant directly. Ask the app when it is running, and fall
    /// back to checking our own, which is what the user would be granting if
    /// they ran the CLI from a terminal.
    static func accessibilityGranted() -> Bool {
        if let diagnostics = fetchDiagnostics() {
            return diagnostics["accessibilityGranted"] as? Bool ?? false
        }
        return false
    }

    static func accessibilityDetail() -> String {
        guard ControlClient.isAppRunning else { return "app not running, cannot check" }
        return accessibilityGranted()
            ? ""
            : "the popup cannot be positioned without it — see `figless doctor`"
    }

    static func specDetail(_ store: SpecStore, filesOnDisk: Int? = nil) -> String {
        guard store.isInstalled else { return "not installed" }
        let onDisk = filesOnDisk ?? store.installedSpecFileCount()
        guard let metadata = store.metadata() else {
            return "\(onDisk) spec files, no store metadata"
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        // A completion can be backed by a nested file, so the file count sits a
        // little above the index count in a healthy store. It is only worth
        // spelling out when specs are actually missing.
        let counts = onDisk >= metadata.specCount
            ? "\(metadata.specCount) specs"
            : "\(onDisk) of \(metadata.specCount) specs on disk"
        return "\(counts), upstream \(metadata.version) "
            + "(\(metadata.revision.prefix(8))), installed \(formatter.string(from: metadata.installedAt))"
    }

    static func describe(_ status: ShellIntegration.Status) -> String {
        switch status {
        case .installed: return ShellIntegration.rcFile.path
        case .notInstalled: return "not in \(ShellIntegration.rcFile.path)"
        case .outdated: return "stale block in \(ShellIntegration.rcFile.path)"
        }
    }

    static func describe(_ status: LoginItem.Status) -> String {
        switch status {
        case .installed: return "yes, via \(LoginItem.plistFile.path)"
        case .notInstalled: return "no (`figless autostart on`)"
        case .outdated(let found): return "yes, but it starts \(found)"
        }
    }

    static func detectTerminal() -> String? {
        let env = ProcessInfo.processInfo.environment
        if env["ITERM_SESSION_ID"] != nil { return "iTerm2" }
        if env["TERM_PROGRAM"] == "Apple_Terminal" { return "Terminal.app" }
        return env["TERM_PROGRAM"]
    }

    static func locateApp() -> URL? {
        var candidates = [
            URL(fileURLWithPath: "/Applications/Figless.app"),
            Paths.home.appendingPathComponent("Applications/Figless.app"),
        ]
        // A checkout's build output, so `figless start` works during development.
        var directory = Paths.executableFile.deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(directory.appendingPathComponent("out/Figless.app"))
            directory = directory.deletingLastPathComponent()
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func locateScript(_ name: String) -> URL? {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("scripts/\(name)"))
        }
        if let app = locateApp() {
            candidates.append(app.appendingPathComponent("Contents/Resources/scripts/\(name)"))
        }
        var directory = Paths.executableFile.deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(directory.appendingPathComponent("scripts/\(name)"))
            directory = directory.deletingLastPathComponent()
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func line(_ label: String, _ ok: Bool, detail: String = "") {
        let mark = ok ? "ok  " : "FAIL"
        let padded = label.padding(toLength: max(label.count, 24), withPad: " ", startingAt: 0)
        if detail.isEmpty {
            print("  [\(mark)] \(padded)")
        } else {
            print("  [\(mark)] \(padded) \(detail)")
        }
    }

    static func usage() {
        print("""
        figless — Fig-style terminal autocomplete for macOS

        usage: figless <command>

          status                 short summary of how figless is doing
          doctor                 full diagnostic, with what to do about each problem
          enable | disable       turn autocomplete on or off
          start | stop | restart control the background app
          autostart [on|off]     start figless at login, or stop doing that
          install                add the shell integration to .zshrc
          uninstall [--purge]    remove it again (--purge also deletes config and data)
          update-specs [--rev R] install or refresh the completion spec collection
          preview                open the popup with sample data, for UI work
          caret                  report where figless thinks your cursor is
          settings [get|set|unset|path]
          logs                   where the log file is
          version
        """)
    }
}

CLI.main()
