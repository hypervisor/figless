import Foundation
import FiglessCore
import FiglessProto

/// Filesystem access on behalf of the popup.
///
/// Completion specs read files constantly — `package.json` for npm scripts,
/// `.git/HEAD`, `Cargo.toml`, a directory listing for path completion. The
/// popup asks for them through the API rather than reaching into the machine
/// itself, so everything funnels through here.
enum FileSystemAPI {
    /// Resolve a `Fig_FilePath` the way the UI expects: relative paths are
    /// resolved against `relativeTo`, and `~` expands when asked.
    static func resolve(_ filePath: Fig_FilePath, sessionCWD: String?) -> URL {
        var path = filePath.path

        // The UI sends `~`-prefixed paths without always setting the flag, so
        // expand either way.
        path = Paths.expandingTilde(path)

        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }

        let base = filePath.hasRelativeTo && !filePath.relativeTo.isEmpty
            ? filePath.relativeTo
            : (sessionCWD ?? FileManager.default.currentDirectoryPath)
        return URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent(path)
            .standardizedFileURL
    }

    static func read(_ url: URL, binary: Bool) throws -> Fig_ReadFileResponse {
        let data = try Data(contentsOf: url)
        var response = Fig_ReadFileResponse()
        if binary {
            response.data = data
        } else {
            response.text = String(decoding: data, as: UTF8.self)
        }
        return response
    }

    static func contentsOfDirectory(_ url: URL) throws -> Fig_ContentsOfDirectoryResponse {
        let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
        var response = Fig_ContentsOfDirectoryResponse()
        // Mark directories with a trailing slash: the UI uses that to decide
        // between the folder and file icon and whether to keep completing.
        response.fileNames = names.map { name in
            var isDirectory: ObjCBool = false
            let child = url.appendingPathComponent(name).path
            if FileManager.default.fileExists(atPath: child, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return name + "/"
            }
            return name
        }
        return response
    }

    static func destinationOfSymbolicLink(_ url: URL,
                                          sessionCWD: String?) throws -> Fig_DestinationOfSymbolicLinkResponse {
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
        var response = Fig_DestinationOfSymbolicLinkResponse()
        var filePath = Fig_FilePath()
        filePath.path = destination
        if !destination.hasPrefix("/") {
            filePath.relativeTo = url.deletingLastPathComponent().path
        }
        response.destination = filePath
        return response
    }

    static func write(_ url: URL, text: String?, binary: Data?, append: Bool) throws {
        let data = binary ?? Data((text ?? "").utf8)
        if append, FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
    }

    static func createDirectory(_ url: URL, recursive: Bool) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: recursive)
    }
}
