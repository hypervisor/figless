import Darwin
import Foundation

/// The CLI's connection to a running app.
///
/// Deliberately tiny: everything the CLI can ask for is either a fact about the
/// running app or a flag it could equally have written to `settings.json`. The
/// CLI never asks the app to do anything it could not do itself, so `figless`
/// keeps working when the app is not running.
public enum ControlRequest: String, Codable {
    case diagnostics
    case ping
    case reloadSpecs
    case reloadSettings
    case quit
    /// Show the popup with sample data, for working on the UI.
    case preview
    /// Report where the app currently thinks the terminal cursor is. The one
    /// thing `doctor` cannot work out for itself, and the usual reason a popup
    /// does not appear.
    case caret
}

public struct ControlResponse: Codable {
    public var ok: Bool
    public var message: String?
    /// Free-form payload; `diagnostics` fills this in.
    public var json: String?

    public init(ok: Bool, message: String? = nil, json: String? = nil) {
        self.ok = ok
        self.message = message
        self.json = json
    }
}

/// Blocking client for the control socket. Used only by the CLI, where a
/// synchronous round trip is exactly what is wanted.
public enum ControlClient {
    public enum ClientError: Error, CustomStringConvertible {
        case notRunning
        case timeout
        case malformed

        public var description: String {
            switch self {
            case .notRunning: return "figless is not running"
            case .timeout: return "figless did not respond"
            case .malformed: return "figless sent an unreadable response"
            }
        }
    }

    public static var isAppRunning: Bool {
        (try? send(.ping, timeout: 0.75)) != nil
    }

    public static func send(_ request: ControlRequest,
                            timeout: TimeInterval = 3.0) throws -> ControlResponse {
        let path = Paths.controlSocket.path
        guard FileManager.default.fileExists(atPath: path) else { throw ClientError.notRunning }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.notRunning }
        defer { close(fd) }

        guard let address = UnixSocketAddress(path: path) else { throw ClientError.notRunning }
        let connected = address.withSockaddr { sa, length in
            Darwin.connect(fd, sa, length)
        }
        guard connected == 0 else { throw ClientError.notRunning }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var payload = Data(request.rawValue.utf8)
        payload.append(0x0A)
        let sent: Int = payload.withUnsafeBytes { raw in
            Darwin.send(fd, raw.baseAddress, raw.count, 0)
        }
        guard sent == payload.count else { throw ClientError.timeout }

        var inbox = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while !inbox.contains(0x0A) {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            if n > 0 {
                inbox.append(contentsOf: buffer[0..<n])
                continue
            }
            if n == 0 { break }
            throw ClientError.timeout
        }

        guard let newline = inbox.firstIndex(of: 0x0A) else { throw ClientError.malformed }
        let line = inbox[inbox.startIndex..<newline]
        guard let response = try? JSONDecoder().decode(ControlResponse.self, from: Data(line)) else {
            throw ClientError.malformed
        }
        return response
    }
}
