import Darwin
import Foundation

/// Builds a `sockaddr_un` for a filesystem path.
///
/// Its own type because filling `sun_path` in place trips Swift's exclusivity
/// checking — the pointer to the tuple and the `MemoryLayout` query of the same
/// tuple overlap — and because both the app and the CLI need it.
public struct UnixSocketAddress {
    /// `sun_path` is a fixed 104-byte buffer; a longer path cannot be bound.
    public static let maxPathLength = 104

    public let storage: sockaddr_un

    public init?(path: String) {
        guard path.utf8.count < Self.maxPathLength else { return nil }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        storage = addr
    }

    /// Call `body` with the address as a `sockaddr *` and its length.
    public func withSockaddr<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var copy = storage
        return withUnsafePointer(to: &copy) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                body(sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
