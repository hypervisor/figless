import AppKit
import Foundation
import WebKit
import FiglessCore

/// Hosts the autocomplete UI in a `WKWebView` and carries the protobuf API
/// between it and the rest of the app.
///
/// The UI is the upstream Fig/Amazon autocomplete React app unchanged, so the
/// contract it expects is fixed:
///   * `window.ipc.postMessage(<base64 protobuf>)` for requests
///   * a `FigProtoMessageReceived` DOM event carrying base64 protobuf for
///     responses and notifications
///   * `fig.constants` present before the first script runs
///   * `spec:` and `fig:` resolvable as ordinary URLs
public final class WebviewController: NSObject {
    public struct Constants {
        public var version: String
        public var cliPath: String?
        public var bundlePath: String?
        public var themes: [String]
        public var environment: [String: String]

        public init(version: String, cliPath: String?, bundlePath: String?,
                    themes: [String], environment: [String: String]) {
            self.version = version
            self.cliPath = cliPath
            self.bundlePath = bundlePath
            self.themes = themes
            self.environment = environment
        }
    }

    public private(set) var webView: WKWebView!

    /// Called with each decoded request from the UI. The returned message is
    /// sent back with the same id.
    public var onRequest: ((Data) -> Void)?
    /// Fired once the page has finished loading.
    public var onReady: (() -> Void)?

    private let appRoot: URL
    private let specStore: SpecStore
    private let assetProvider: AssetProvider
    private let constants: Constants
    /// Whether the popup UI finished loading. Reported by `figless doctor`:
    /// a renderer that never loaded produces no suggestions at all.
    public private(set) var isLoaded = false
    private var pendingOutbound: [Data] = []

    private static let ipcHandlerName = "figless"
    private static let appScheme = "figless"

    public init(appRoot: URL,
                specStore: SpecStore,
                assetProvider: AssetProvider,
                constants: Constants) {
        self.appRoot = appRoot
        self.specStore = specStore
        self.assetProvider = assetProvider
        self.constants = constants
        super.init()
        buildWebView()
    }

    private func buildWebView() {
        let configuration = WKWebViewConfiguration()

        configuration.setURLSchemeHandler(
            AppSchemeHandler(root: appRoot), forURLScheme: Self.appScheme)
        configuration.setURLSchemeHandler(
            SpecSchemeHandler(store: specStore), forURLScheme: "spec")
        configuration.setURLSchemeHandler(
            AssetSchemeHandler(provider: assetProvider), forURLScheme: "fig")

        let controller = WKUserContentController()
        controller.add(self, name: Self.ipcHandlerName)
        controller.addUserScript(WKUserScript(
            source: bootstrapScript(),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        configuration.userContentController = controller

        // No persistent storage: the popup has nothing worth persisting and a
        // cache would only make spec updates take effect late.
        configuration.websiteDataStore = .nonPersistent()
        configuration.suppressesIncrementalRendering = false

        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Transparent so the popup's own rounded corners and CSS shadow show
        // against the terminal, matching what fig_desktop asked wry for.
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = false
        webView.autoresizingMask = [.width, .height]

        if ProcessInfo.processInfo.environment["FIGLESS_INSPECTOR"] != nil {
            if webView.responds(to: Selector(("setInspectable:"))) {
                webView.setValue(true, forKey: "inspectable")
            }
        }
    }

    public func load() {
        if let override = ProcessInfo.processInfo.environment["FIGLESS_AUTOCOMPLETE_URL"],
           let url = URL(string: override) {
            Log.info("loading autocomplete from \(url)")
            webView.load(URLRequest(url: url))
            return
        }
        let url = URL(string: "\(Self.appScheme)://localhost/index.html")!
        webView.load(URLRequest(url: url))
    }

    public func reload() {
        isLoaded = false
        load()
    }

    /// Send a `ServerOriginatedMessage` to the UI.
    public func send(_ payload: Data) {
        guard isLoaded else {
            pendingOutbound.append(payload)
            return
        }
        deliver(payload)
    }

    private func deliver(_ payload: Data) {
        let base64 = payload.base64EncodedString()
        let script = """
        document.dispatchEvent(new CustomEvent("FigProtoMessageReceived", { detail: "\(base64)" }));
        """
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript(script) { _, error in
                if let error {
                    Log.debug("delivering message failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Fire a `fig.<name>` DOM event the UI subscribes to (used for cache
    /// invalidation when the working directory changes).
    public func emit(event: String, payload: String) {
        let escapedName = Self.jsString(event)
        let escapedPayload = Self.jsString(payload)
        let script = """
        document.dispatchEvent(new CustomEvent("FigEvent", \
        { detail: JSON.stringify({ eventName: \(escapedName), payload: \(escapedPayload) }) }));
        """
        DispatchQueue.main.async { [weak self] in
            self?.webView.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    private static func jsString(_ value: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [value], options: [])
        guard let data, var s = String(data: data, encoding: .utf8) else { return "\"\"" }
        s.removeFirst()
        s.removeLast()
        return s
    }

    private func bootstrapScript() -> String {
        var payload: [String: Any] = [
            "version": constants.version,
            "home": Paths.home.path,
            "dataDir": Paths.dataDir.path,
            "configDir": Paths.configDir.path,
            "logsDir": Paths.logsDir.path,
            "user": NSUserName(),
            "themesFolder": Paths.themesDir.path,
            "themes": constants.themes,
            "os": "macos",
            "arch": Self.architecture,
            "env": constants.environment,
            "defaultPath": constants.environment["PATH"] ?? "",
            "newUriFormat": true,
            // The protobuf transport goes over the JS bridge, not an api:
            // scheme fetch: one hop fewer and no request/response pairing to
            // maintain in the scheme handler.
            "supportApiProto": false,
            "macosVersion": ProcessInfo.processInfo.operatingSystemVersionString,
        ]
        if let cli = constants.cliPath { payload["cli"] = cli }
        if let bundle = constants.bundlePath { payload["bundlePath"] = bundle }

        let json = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

        return """
        (function () {
          if (!window.fig) { window.fig = {}; }
          window.fig.quiet = true;
          window.fig.constants = \(json);
          window.ipc = {
            postMessage: function (message) {
              window.webkit.messageHandlers.\(Self.ipcHandlerName).postMessage(message);
            }
          };
        })();
        """
    }

    private static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}

extension WebviewController: WKScriptMessageHandler {
    public func userContentController(_ controller: WKUserContentController,
                                      didReceive message: WKScriptMessage) {
        guard message.name == Self.ipcHandlerName,
              let base64 = message.body as? String,
              let payload = Data(base64Encoded: base64)
        else {
            Log.warn("dropped malformed message from popup")
            return
        }
        onRequest?(payload)
    }
}

extension WebviewController: WKNavigationDelegate, WKUIDelegate {
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        Log.info("autocomplete UI loaded")
        let queued = pendingOutbound
        pendingOutbound.removeAll()
        queued.forEach(deliver)
        onReady?()
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Log.error("autocomplete UI navigation failed: \(error.localizedDescription)")
    }

    public func webView(_ webView: WKWebView,
                        didFailProvisionalNavigation navigation: WKNavigation!,
                        withError error: Error) {
        Log.error("autocomplete UI failed to load: \(error.localizedDescription)")
    }

    /// The popup only ever loads its own bundle. Anything else — including a
    /// spec that tries to navigate — is refused rather than followed.
    public func webView(_ webView: WKWebView,
                        decidePolicyFor navigationAction: WKNavigationAction,
                        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let allowed = [Self.appScheme, "spec", "fig", "about", "blob", "data"]
        if allowed.contains(url.scheme ?? "") {
            decisionHandler(.allow)
        } else {
            Log.warn("blocked navigation to \(url.scheme ?? "?"):")
            decisionHandler(.cancel)
        }
    }
}
