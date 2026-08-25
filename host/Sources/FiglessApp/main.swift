import AppKit
import Foundation
import FiglessCore
import FiglessKit

/// The figless background app.
///
/// It has no Dock icon, no menu bar item, no windows other than the popup, and
/// nothing to click. `NSApplication.ActivationPolicy.accessory` is what makes
/// that true: the process can own a floating panel without ever becoming the
/// active application, so showing a suggestion list never moves focus out of
/// the terminal.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var service: AutocompleteService!
    private var controlServer: ControlServer!
    private var previewController: PopupPreviewController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        do {
            try Paths.ensureDirectories()
        } catch {
            fail("could not create \(Paths.dataDir.path): \(error.localizedDescription)")
        }

        let resources = Self.resourceRoots()

        service = AutocompleteService(configuration: .init(
            version: FiglessVersion.current,
            appBundleRoot: resources.autocomplete,
            iconsDirectory: resources.icons,
            cliPath: Self.locateCLI(),
            bundlePath: Bundle.main.bundlePath
        ))

        do {
            try service.start()
        } catch let error as UnixSocketServer.StartError {
            fail("could not start: \(error.description)")
        } catch {
            fail("could not start: \(error.localizedDescription)")
        }

        controlServer = ControlServer { [weak self] request in
            self?.handleControl(request) ?? ControlResponse(ok: false, message: "not ready")
        }
        try? controlServer.start()

        if CommandLine.arguments.contains("--preview") {
            startPreview()
        }

        if !CaretTracker.hasAccessibilityPermission {
            // Ask once at launch. Without it there is no cursor position and
            // therefore nowhere to put the popup, so this is not optional —
            // but it is a prompt, not a blocker: everything else still runs.
            Log.info("requesting accessibility permission")
            CaretTracker.requestAccessibilityPermission()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        service?.stop()
        controlServer?.stop()
    }

    private func handleControl(_ request: ControlRequest) -> ControlResponse {
        switch request {
        case .ping:
            return ControlResponse(ok: true, message: "pong")

        case .diagnostics:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let json = (try? encoder.encode(service.diagnostics))
                .flatMap { String(data: $0, encoding: .utf8) }
            return ControlResponse(ok: true, json: json)

        case .reloadSpecs:
            service.specStore.invalidateIndex()
            return ControlResponse(ok: true, message: "spec index reloaded")

        case .reloadSettings:
            service.settings.reload()
            return ControlResponse(ok: true, message: "settings reloaded")

        case .caret:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let json = (try? encoder.encode(service.probeCaret()))
                .flatMap { String(data: $0, encoding: .utf8) }
            return ControlResponse(ok: true, json: json)

        case .preview:
            startPreview()
            return ControlResponse(ok: true, message: "preview window opened")

        case .quit:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
            return ControlResponse(ok: true, message: "stopping")
        }
    }

    private func startPreview() {
        if previewController == nil {
            previewController = PopupPreviewController(
                appRoot: Self.resourceRoots().autocomplete,
                iconsDirectory: Self.resourceRoots().icons,
                specStore: service.specStore
            )
        }
        previewController?.show()
    }

    /// Where the built UI and the icon set live.
    ///
    /// Inside a bundle they are Resources; during development they are the
    /// checkout, so `swift run figless-app` works without assembling a bundle
    /// first.
    static func resourceRoots() -> (autocomplete: URL, icons: URL) {
        if let resources = Bundle.main.resourceURL {
            let autocomplete = resources.appendingPathComponent("autocomplete", isDirectory: true)
            if FileManager.default.fileExists(atPath: autocomplete.appendingPathComponent("index.html").path) {
                return (autocomplete, resources.appendingPathComponent("icons", isDirectory: true))
            }
        }

        if let override = ProcessInfo.processInfo.environment["FIGLESS_RESOURCES"] {
            let root = URL(fileURLWithPath: override, isDirectory: true)
            return (root.appendingPathComponent("autocomplete", isDirectory: true),
                    root.appendingPathComponent("icons", isDirectory: true))
        }

        // Walk up from the executable to the repository root.
        var candidate = URL(fileURLWithPath: CommandLine.arguments[0])
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
        for _ in 0..<6 {
            let dist = candidate.appendingPathComponent("packages/autocomplete/dist", isDirectory: true)
            if FileManager.default.fileExists(atPath: dist.appendingPathComponent("index.html").path) {
                return (dist, candidate.appendingPathComponent("assets/icons", isDirectory: true))
            }
            candidate = candidate.deletingLastPathComponent()
        }

        return (URL(fileURLWithPath: "/nonexistent"), URL(fileURLWithPath: "/nonexistent"))
    }

    static func locateCLI() -> String? {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/figless").path,
            Paths.home.appendingPathComponent(".local/bin/figless").path,
            "/opt/homebrew/bin/figless",
            "/usr/local/bin/figless",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func fail(_ message: String) -> Never {
        Log.error(message)
        FileHandle.standardError.write(Data("figless: \(message)\n".utf8))
        exit(1)
    }
}

let delegate = AppDelegate()
let app = NSApplication.shared
app.delegate = delegate
app.run()
