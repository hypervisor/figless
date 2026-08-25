import Foundation


/// Serves the `spec://` scheme from disk.
///
/// Upstream this handler fetched every spec from Amazon's CDN over https, with
/// an index request on first use. figless has no remote spec source: the whole
/// compiled `withfig/autocomplete` collection is installed locally, so an
/// offline machine completes exactly as well as an online one and no keystroke
/// can cause a network request.
///
/// Two roots, checked in order:
///   1. `~/.config/figless/specs`  — the user's own specs, for private CLIs
///   2. `~/.local/share/figless/specs` — the installed upstream collection
public final class SpecStore {
    public struct Response {
        public let data: Data
        public let mimeType: String
        public let statusCode: Int
    }

    public struct Metadata: Codable {
        /// Upstream git revision the store was built from.
        public var revision: String
        /// Upstream package version, e.g. "2.692.3".
        public var version: String
        public var installedAt: Date
        public var specCount: Int

        public init(revision: String, version: String, installedAt: Date, specCount: Int) {
            self.revision = revision
            self.version = version
            self.installedAt = installedAt
            self.specCount = specCount
        }
    }

    private let bundledRoot: URL
    private let localRoot: URL
    private let indexLock = NSLock()
    private var cachedIndex: Data?

    public init(bundledRoot: URL = Paths.specStoreDir, localRoot: URL = Paths.localSpecsDir) {
        self.bundledRoot = bundledRoot
        self.localRoot = localRoot
    }

    public var isInstalled: Bool {
        FileManager.default.fileExists(atPath: bundledRoot.appendingPathComponent("index.json").path)
    }

    /// Compiled spec files actually present in the installed store.
    ///
    /// `index.json` is generated from the upstream source tree, so it lists
    /// every completion even when the compile emitted no specs at all. A store
    /// in that state reports a perfectly healthy `specCount` and completes
    /// nothing, so counting the files is the only way to tell the two apart.
    ///
    /// The store's own entry point and the `dynamic/` generator runtime are not
    /// specs. Everything else is, including nested files like `az/index.js`.
    public func installedSpecFileCount() -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: bundledRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        let dynamicRoot = bundledRoot.appendingPathComponent("dynamic").standardizedFileURL.path
        var count = 0
        for case let url as URL in enumerator {
            guard url.pathExtension == "js" else { continue }
            let parent = url.deletingLastPathComponent().standardizedFileURL.path
            if parent == bundledRoot.standardizedFileURL.path,
               url.lastPathComponent == "index.js" { continue }
            if parent == dynamicRoot { continue }
            count += 1
        }
        return count
    }

    /// An index on its own completes nothing, so "installed" is not the same as
    /// "usable". `figless doctor` reports on this rather than on `isInstalled`.
    public var isUsable: Bool {
        isInstalled && installedSpecFileCount() > 0
    }

    public func metadata() -> Metadata? {
        guard let data = try? Data(contentsOf: Paths.specStoreMetaFile) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Metadata.self, from: data)
    }

    public func writeMetadata(_ metadata: Metadata) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(metadata).write(to: Paths.specStoreMetaFile, options: .atomic)
    }

    public func invalidateIndex() {
        indexLock.lock()
        cachedIndex = nil
        indexLock.unlock()
    }

    public func handle(url: URL) -> Response {
        let path = url.path
        if path == "/index.json" || path == "index.json" {
            return Response(data: index(), mimeType: "application/json", statusCode: 200)
        }

        guard let relative = Self.sanitize(path) else {
            Log.warn("rejected spec path: \(path)")
            return notFound()
        }

        for root in [localRoot, bundledRoot] {
            let candidate = root.appendingPathComponent(relative)
            if let data = try? Data(contentsOf: candidate) {
                return Response(data: data, mimeType: Self.mimeType(for: relative), statusCode: 200)
            }
        }
        return notFound()
    }

    /// Reject anything that could escape the spec roots. Spec names come from
    /// the command line the user is typing, so this is reachable with hostile
    /// input, e.g. `../../../../etc/passwd --`.
    static func sanitize(_ path: String) -> String? {
        var trimmed = path
        while trimmed.hasPrefix("/") { trimmed.removeFirst() }
        guard !trimmed.isEmpty else { return nil }

        let decoded = trimmed.removingPercentEncoding ?? trimmed
        guard !decoded.contains("\0") else { return nil }

        let components = decoded.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else { return nil }
        for component in components {
            if component.isEmpty || component == "." || component == ".." { return nil }
            if component.hasPrefix("~") { return nil }
        }
        return components.joined(separator: "/")
    }

    static func mimeType(for path: String) -> String {
        if path.hasSuffix(".json") { return "application/json" }
        if path.hasSuffix(".css") { return "text/css" }
        return "application/javascript"
    }

    private func notFound() -> Response {
        Response(data: Data("not found".utf8), mimeType: "text/plain", statusCode: 404)
    }

    /// The merged spec index: the installed collection plus whatever the user
    /// dropped in their own spec directory.
    private func index() -> Data {
        indexLock.lock()
        if let cached = cachedIndex {
            indexLock.unlock()
            return cached
        }
        indexLock.unlock()

        var completions = Set<String>()
        var diffVersioned = Set<String>()

        if let data = try? Data(contentsOf: bundledRoot.appendingPathComponent("index.json")),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            completions.formUnion(object["completions"] as? [String] ?? [])
            diffVersioned.formUnion(object["diffVersionedCompletions"] as? [String] ?? [])
        }

        completions.formUnion(Self.discoverLocalSpecs(in: localRoot))

        let merged: [String: Any] = [
            "completions": completions.sorted(),
            "diffVersionedCompletions": diffVersioned.sorted(),
        ]
        let data = (try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys]))
            ?? Data(#"{"completions":[],"diffVersionedCompletions":[]}"#.utf8)

        indexLock.lock()
        cachedIndex = data
        indexLock.unlock()
        return data
    }

    /// Local specs are just `.js` files; `foo.js` provides completions for
    /// `foo`, and `@scope/tool.js` for `@scope/tool`.
    public static func discoverLocalSpecs(in root: URL) -> [String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var names: [String] = []
        let rootPath = root.standardizedFileURL.path
        for case let url as URL in enumerator {
            guard url.pathExtension == "js" else { continue }
            var relative = url.standardizedFileURL.path
            guard relative.hasPrefix(rootPath) else { continue }
            relative.removeFirst(rootPath.count)
            while relative.hasPrefix("/") { relative.removeFirst() }
            relative.removeLast(3) // ".js"
            if relative.hasSuffix("/index") { relative.removeLast(6) }
            if !relative.isEmpty { names.append(relative) }
        }
        return names
    }
}
