import Foundation
import WebKit
import FiglessCore

/// Shared response plumbing for the custom schemes.
///
/// Every response carries `Access-Control-Allow-Origin: *`. The popup is served
/// from `figless://localhost` and dynamically imports specs from
/// `spec://localhost`, which WebKit treats as a cross-origin module load; it
/// needs the header even though both ends are handled in this process.
enum SchemeResponder {
    static func respond(_ task: WKURLSchemeTask,
                        data: Data,
                        mimeType: String,
                        statusCode: Int = 200,
                        extraHeaders: [String: String] = [:]) {
        guard let url = task.request.url else { return }
        var headers = [
            "Content-Type": mimeType,
            "Content-Length": String(data.count),
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store",
        ]
        headers.merge(extraHeaders) { _, new in new }

        guard let response = HTTPURLResponse(
            url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers
        ) else { return }

        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    static func fail(_ task: WKURLSchemeTask, reason: String) {
        task.didFailWithError(NSError(
            domain: "com.figless.scheme",
            code: NSURLErrorResourceUnavailable,
            userInfo: [NSLocalizedDescriptionKey: reason]
        ))
    }
}

/// Serves the built autocomplete bundle: `figless://localhost/index.html`.
final class AppSchemeHandler: NSObject, WKURLSchemeHandler {
    private let root: URL

    init(root: URL) {
        self.root = root.standardizedFileURL
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            SchemeResponder.fail(task, reason: "no url")
            return
        }

        var relative = url.path
        if relative.isEmpty || relative == "/" { relative = "/index.html" }
        let candidate = root.appendingPathComponent(relative).standardizedFileURL

        // The bundle directory is the only thing this scheme can reach.
        guard candidate.path.hasPrefix(root.path + "/") || candidate.path == root.path else {
            Log.warn("blocked app asset outside bundle: \(relative)")
            SchemeResponder.fail(task, reason: "forbidden")
            return
        }

        guard let data = try? Data(contentsOf: candidate) else {
            SchemeResponder.fail(task, reason: "not found: \(relative)")
            return
        }

        SchemeResponder.respond(task, data: data, mimeType: Self.mimeType(for: candidate))
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "map": return "application/json"
        default: return "application/octet-stream"
        }
    }
}

/// Serves `spec://localhost/<name>.js` and `spec://localhost/index.json` from
/// the local spec store. Reads happen off the main thread: a spec is up to a
/// few hundred kilobytes and the popup must not stutter while one loads.
final class SpecSchemeHandler: NSObject, WKURLSchemeHandler {
    private let store: SpecStore
    private let queue = DispatchQueue(label: "com.figless.spec", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var active = Set<ObjectIdentifier>()

    init(store: SpecStore) {
        self.store = store
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            SchemeResponder.fail(task, reason: "no url")
            return
        }

        let key = ObjectIdentifier(task)
        lock.lock(); active.insert(key); lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            let response = self.store.handle(url: url)

            // WKURLSchemeTask throws if it is completed after being stopped.
            self.lock.lock()
            let stillActive = self.active.remove(key) != nil
            self.lock.unlock()
            guard stillActive else { return }

            DispatchQueue.main.async {
                if response.statusCode == 404 {
                    SchemeResponder.fail(task, reason: "spec not found")
                } else {
                    SchemeResponder.respond(task, data: response.data, mimeType: response.mimeType)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        lock.lock()
        active.remove(ObjectIdentifier(task))
        lock.unlock()
    }
}

/// Serves `fig://icon?type=…`, `fig://path/…` and `fig://template?color=…`.
final class AssetSchemeHandler: NSObject, WKURLSchemeHandler {
    private let provider: AssetProvider
    private let queue = DispatchQueue(label: "com.figless.assets", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var active = Set<ObjectIdentifier>()

    init(provider: AssetProvider) {
        self.provider = provider
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            SchemeResponder.fail(task, reason: "no url")
            return
        }

        let key = ObjectIdentifier(task)
        lock.lock(); active.insert(key); lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            // NSWorkspace icon lookup must happen on the main thread.
            DispatchQueue.main.async {
                let asset = self.provider.asset(for: url)

                self.lock.lock()
                let stillActive = self.active.remove(key) != nil
                self.lock.unlock()
                guard stillActive else { return }

                SchemeResponder.respond(
                    task,
                    data: asset.data,
                    mimeType: asset.mimeType,
                    extraHeaders: ["Cache-Control": "max-age=120"]
                )
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        lock.lock()
        active.remove(ObjectIdentifier(task))
        lock.unlock()
    }
}
