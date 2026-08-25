import AppKit
import Foundation
import FiglessCore

/// Serves the `fig://` scheme: the icons shown beside each suggestion.
///
/// Ported from `crates/fig_desktop/src/protocol/icons.rs`, including the macOS
/// behaviour of `icon_lookup` in `platform/macos.rs`: a path-based icon comes
/// from the OS first (so an `.app`, a `.png` or a project folder looks the way
/// it does in Finder) and only falls back to the bundled Fig glyphs.
///
/// Three URL shapes, all resolved locally:
///   fig://icon?type=<name>       a named glyph from the bundled set
///   fig://path/<absolute path>   the OS icon for a file or folder
///   fig://template?color=RRGGBB  the template glyph tinted, optionally badged
public final class AssetProvider {
    public struct Asset {
        public let data: Data
        public let mimeType: String
    }

    private let iconsDirectory: URL
    private let cache = NSCache<NSString, NSData>()
    private let renderSize = CGSize(width: 32, height: 32)

    /// Named glyphs shipped in the app bundle. Matches the upstream list; any
    /// other name falls through to an OS icon lookup by file type.
    public static let bundledNames: Set<String> = [
        "alert", "android", "apple", "asterisk", "aws", "azure", "box", "carrot",
        "characters", "command", "commandkey", "commit", "cpu", "database",
        "discord", "docker", "file", "firebase", "flag", "folder", "gcloud",
        "gear", "git", "github", "gitlab", "gradle", "heroku", "invite",
        "kubernetes", "netlify", "node", "npm", "okteto", "option", "package",
        "slack", "string", "symlink", "template", "twitter", "vercel", "yarn",
    ]

    private static let defaultIcon = "template"

    public init(iconsDirectory: URL) {
        self.iconsDirectory = iconsDirectory
        cache.countLimit = 512
    }

    public func asset(for url: URL) -> Asset {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return fallback()
        }
        let query = components.queryItems ?? []
        func param(_ name: String) -> String? {
            query.first { $0.name == name }?.value
        }

        switch components.host {
        case "template":
            return template(colorHex: param("color"))

        case "icon", "asset":
            guard let name = param("asset") ?? param("type") else { return fallback() }
            return named(name)

        case "path":
            let raw = components.percentEncodedPath.removingPercentEncoding ?? components.path
            return forPath(expandingTilde(raw))

        default:
            return fallback()
        }
    }

    // MARK: - Named glyphs

    private func named(_ name: String) -> Asset {
        if let data = bundledIcon(name) {
            return Asset(data: data, mimeType: "image/png")
        }
        // Not one of ours: ask the OS for an icon for that file type, which is
        // how upstream resolved e.g. `fig://icon?type=py`.
        if let data = osIconForFileType(name) {
            return Asset(data: data, mimeType: "image/png")
        }
        return fallback()
    }

    private func bundledIcon(_ name: String) -> Data? {
        guard Self.bundledNames.contains(name) else { return nil }
        let key = "bundled:\(name)" as NSString
        if let cached = cache.object(forKey: key) { return cached as Data }
        let url = iconsDirectory.appendingPathComponent("\(name).png")
        guard let data = try? Data(contentsOf: url) else { return nil }
        cache.setObject(data as NSData, forKey: key)
        return data
    }

    // MARK: - Path icons

    private func forPath(_ path: String) -> Asset {
        let key = "path:\(path)" as NSString
        if let cached = cache.object(forKey: key) {
            return Asset(data: cached as Data, mimeType: "image/png")
        }

        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)

        var data: Data?
        if exists {
            data = png(from: NSWorkspace.shared.icon(forFile: path))
        } else if path.hasSuffix("/") {
            // A directory the user is part-way through typing. `/bin` always
            // exists and carries the standard folder icon, which is the trick
            // upstream used here too.
            data = png(from: NSWorkspace.shared.icon(forFile: "/bin"))
        } else {
            let ext = (path as NSString).pathExtension
            if !ext.isEmpty { data = osIconForFileType(ext) }
        }

        if data == nil {
            data = bundledIcon(isDirectory.boolValue || path.hasSuffix("/") ? "folder" : "file")
        }

        guard let data else { return fallback() }
        cache.setObject(data as NSData, forKey: key)
        return Asset(data: data, mimeType: "image/png")
    }

    private func osIconForFileType(_ ext: String) -> Data? {
        let key = "type:\(ext)" as NSString
        if let cached = cache.object(forKey: key) { return cached as Data }
        let icon = NSWorkspace.shared.icon(for: .init(filenameExtension: ext) ?? .data)
        guard let data = png(from: icon) else { return nil }
        cache.setObject(data as NSData, forKey: key)
        return data
    }

    // MARK: - Template tinting

    /// Multiply-tint the template glyph, matching upstream's `scale_u8`
    /// (`a * b / 256` per channel) so a given colour produces the same shade
    /// Fig produced.
    private func template(colorHex: String?) -> Asset {
        let key = "template:\(colorHex ?? "-")" as NSString
        if let cached = cache.object(forKey: key) {
            return Asset(data: cached as Data, mimeType: "image/png")
        }

        guard let base = bundledIcon("template"),
              let rgb = Self.parseHexRGB(colorHex ?? ""),
              let source = NSBitmapImageRep(data: base)
        else {
            return Asset(data: bundledIcon("template") ?? Data(), mimeType: "image/png")
        }

        guard let tinted = Self.multiplyTint(source, rgb: rgb),
              let data = tinted.representation(using: .png, properties: [:])
        else {
            return Asset(data: base, mimeType: "image/png")
        }

        cache.setObject(data as NSData, forKey: key)
        return Asset(data: data, mimeType: "image/png")
    }

    static func parseHexRGB(_ s: String) -> (UInt8, UInt8, UInt8)? {
        guard s.count == 6 else { return nil }
        let chars = Array(s)
        func byte(_ i: Int) -> UInt8? { UInt8(String(chars[i...(i + 1)]), radix: 16) }
        guard let r = byte(0), let g = byte(2), let b = byte(4) else { return nil }
        return (r, g, b)
    }

    static func scale(_ a: UInt8, _ b: UInt8) -> UInt8 {
        UInt8((UInt16(a) * UInt16(b)) / 256)
    }

    private static func multiplyTint(_ source: NSBitmapImageRep,
                                     rgb: (UInt8, UInt8, UInt8)) -> NSBitmapImageRep? {
        guard let output = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: source.pixelsWide,
            pixelsHigh: source.pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: source.pixelsWide * 4,
            bitsPerPixel: 32
        ) else { return nil }

        for y in 0..<source.pixelsHigh {
            for x in 0..<source.pixelsWide {
                guard let pixel = source.colorAt(x: x, y: y) else { continue }
                let converted = pixel.usingColorSpace(.deviceRGB) ?? pixel
                let r = UInt8(max(0, min(255, converted.redComponent * 255)))
                let g = UInt8(max(0, min(255, converted.greenComponent * 255)))
                let b = UInt8(max(0, min(255, converted.blueComponent * 255)))
                output.setColor(
                    NSColor(
                        deviceRed: CGFloat(scale(r, rgb.0)) / 255,
                        green: CGFloat(scale(g, rgb.1)) / 255,
                        blue: CGFloat(scale(b, rgb.2)) / 255,
                        alpha: converted.alphaComponent
                    ),
                    atX: x, y: y
                )
            }
        }
        return output
    }

    // MARK: - Helpers

    private func fallback() -> Asset {
        Asset(data: bundledIcon(Self.defaultIcon) ?? Data(), mimeType: "image/png")
    }

    private func expandingTilde(_ path: String) -> String {
        Paths.expandingTilde(path)
    }

    private func png(from image: NSImage) -> Data? {
        // Render at 2x so the popup stays crisp on Retina, then let the page
        // scale it down to the row height.
        let pixelSize = CGSize(width: renderSize.width * 2, height: renderSize.height * 2)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(pixelSize.width),
            pixelsHigh: Int(pixelSize.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(origin: .zero, size: pixelSize),
                   from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        return rep.representation(using: .png, properties: [:])
    }
}
