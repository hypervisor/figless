import Foundation
import Testing
@testable import FiglessCore

/// The spec store turns part of a command line into a file path, so it is
/// reachable with whatever the user types. Everything here is about not letting
/// that escape the store.
@Suite("Spec store")
struct SpecStoreTests {
    let root: URL
    let bundled: URL
    let local: URL
    let store: SpecStore

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("figless-specs-\(UUID().uuidString)")
        bundled = root.appendingPathComponent("bundled")
        local = root.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        store = SpecStore(bundledRoot: bundled, localRoot: local)
    }

    private func writeSpec(_ relative: String, in directory: URL, contents: String) throws {
        let url = directory.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    private func request(_ path: String) -> SpecStore.Response {
        store.handle(url: URL(string: "spec://localhost\(path)")!)
    }

    // MARK: - serving

    @Test("serves a bundled spec")
    func servesBundled() throws {
        try writeSpec("git.js", in: bundled, contents: "export default {}")
        let response = request("/git.js")
        #expect(response.statusCode == 200)
        #expect(String(decoding: response.data, as: UTF8.self) == "export default {}")
        #expect(response.mimeType == "application/javascript")
    }

    @Test("a local spec wins over the bundled one")
    func localOverridesBundled() throws {
        try writeSpec("git.js", in: bundled, contents: "bundled")
        try writeSpec("git.js", in: local, contents: "mine")
        #expect(String(decoding: request("/git.js").data, as: UTF8.self) == "mine")
    }

    @Test("serves a scoped spec")
    func servesScoped() throws {
        try writeSpec("@scope/tool.js", in: bundled, contents: "scoped")
        #expect(String(decoding: request("/@scope/tool.js").data, as: UTF8.self) == "scoped")
    }

    @Test("a missing spec is a 404, not a crash")
    func missingSpec() {
        #expect(request("/nope.js").statusCode == 404)
    }

    // MARK: - path traversal
    //
    // The name comes from the command line, so `../../..` in a spec name is
    // reachable by typing it.

    @Test("refuses to escape the spec roots", arguments: [
        "/../../../../etc/passwd",
        "/..%2F..%2Fetc%2Fpasswd",
        "/foo/../../etc/passwd",
        "/./../secret",
        "/~/.ssh/id_rsa",
        "//etc/passwd",
        "/",
        "",
    ])
    func rejectsTraversal(path: String) {
        let response = request(path)
        #expect(response.statusCode == 404 || response.statusCode == 200 && response.data.isEmpty,
                "'\(path)' must not resolve to a file")
    }

    @Test("sanitize rejects the dangerous shapes", arguments: [
        "../etc/passwd", "a/../../b", "./x", "~/x", "", "/", "//",
    ])
    func sanitizeRejects(path: String) {
        #expect(SpecStore.sanitize(path) == nil)
    }

    @Test("sanitize accepts ordinary spec names", arguments: [
        "git.js", "/git.js", "@scope/tool.js", "aws/s3.js", "index.json",
    ])
    func sanitizeAccepts(path: String) {
        #expect(SpecStore.sanitize(path) != nil)
    }

    @Test("a null byte in the name is rejected")
    func rejectsNullByte() {
        #expect(SpecStore.sanitize("git\0.js") == nil)
    }

    // MARK: - index

    @Test("the index merges local specs into the bundled list")
    func indexMerges() throws {
        try writeSpec("index.json", in: bundled, contents: #"""
        {"completions":["git","npm"],"diffVersionedCompletions":["az"]}
        """#)
        try writeSpec("mycli.js", in: local, contents: "export default {}")
        try writeSpec("@work/deploy.js", in: local, contents: "export default {}")

        let response = request("/index.json")
        let parsed = try JSONSerialization.jsonObject(with: response.data) as? [String: Any]
        let completions = parsed?["completions"] as? [String] ?? []

        #expect(completions.contains("git"))
        #expect(completions.contains("npm"))
        #expect(completions.contains("mycli"))
        #expect(completions.contains("@work/deploy"))
        #expect((parsed?["diffVersionedCompletions"] as? [String]) == ["az"])
    }

    @Test("the index is well-formed even with nothing installed")
    func indexWithNothingInstalled() throws {
        let parsed = try JSONSerialization.jsonObject(with: request("/index.json").data) as? [String: Any]
        #expect((parsed?["completions"] as? [String])?.isEmpty == true)
    }

    @Test("a local spec directory with index.js registers under the directory name")
    func localDirectorySpec() throws {
        try writeSpec("bigtool/index.js", in: local, contents: "export default {}")
        let names = SpecStore.discoverLocalSpecs(in: local)
        #expect(names.contains("bigtool"))
    }

    // MARK: - is the store actually usable

    @Test("an index with no spec files is installed but not usable")
    func indexWithoutSpecsIsNotUsable() throws {
        // Exactly what a compile that failed for every spec leaves behind: the
        // index is generated from the source tree, so it lists everything while
        // nothing was emitted.
        try writeSpec("index.json", in: bundled,
                      contents: #"{"completions":["git","npm"],"diffVersionedCompletions":[]}"#)
        try writeSpec("index.js", in: bundled, contents: "// store entry point")
        try writeSpec("dynamic/index.js", in: bundled, contents: "// generator runtime")

        #expect(store.isInstalled)
        #expect(store.installedSpecFileCount() == 0)
        #expect(store.isUsable == false)
    }

    @Test("spec files are counted, including nested ones")
    func countsSpecFiles() throws {
        try writeSpec("index.json", in: bundled, contents: #"{"completions":[],"diffVersionedCompletions":[]}"#)
        try writeSpec("index.js", in: bundled, contents: "// store entry point")
        try writeSpec("dynamic/index.js", in: bundled, contents: "// generator runtime")
        try writeSpec("git.js", in: bundled, contents: "export default {}")
        try writeSpec("az/index.js", in: bundled, contents: "export default {}")
        try writeSpec("gcloud/domains.js", in: bundled, contents: "export default {}")
        try writeSpec("@scope/tool.js", in: bundled, contents: "export default {}")
        try writeSpec("index.d.ts", in: bundled, contents: "// types")

        // git, az/index, gcloud/domains, @scope/tool — not the root entry
        // point, not the generator runtime, not the type declarations.
        #expect(store.installedSpecFileCount() == 4)
        #expect(store.isUsable)
    }

    @Test("a missing store counts nothing rather than failing")
    func missingStoreCountsZero() throws {
        let absent = SpecStore(
            bundledRoot: root.appendingPathComponent("does-not-exist"),
            localRoot: local
        )
        #expect(absent.isInstalled == false)
        #expect(absent.installedSpecFileCount() == 0)
        #expect(absent.isUsable == false)
    }

    @Test("the index is cached until invalidated")
    func indexCaching() throws {
        try writeSpec("index.json", in: bundled, contents: #"{"completions":["a"],"diffVersionedCompletions":[]}"#)
        _ = request("/index.json")

        try writeSpec("index.json", in: bundled, contents: #"{"completions":["a","b"],"diffVersionedCompletions":[]}"#)
        let cached = try JSONSerialization.jsonObject(with: request("/index.json").data) as? [String: Any]
        #expect((cached?["completions"] as? [String]) == ["a"])

        store.invalidateIndex()
        let fresh = try JSONSerialization.jsonObject(with: request("/index.json").data) as? [String: Any]
        #expect((fresh?["completions"] as? [String]) == ["a", "b"])
    }
}
