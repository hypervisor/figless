import Foundation
import FiglessCore

/// Answers `figless status` and friends from the running app.
public final class ControlServer {
    private var server: UnixSocketServer?
    private let handler: (ControlRequest) -> ControlResponse

    public init(handler: @escaping (ControlRequest) -> ControlResponse) {
        self.handler = handler
    }

    public func start() throws {
        let server = UnixSocketServer(path: Paths.controlSocket.path, label: "com.figless.control")
        server.onConnect = { [weak self] connection in
            connection.onLine = { [weak self, weak connection] line in
                guard let self, let connection else { return }
                let name = String(decoding: line, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                guard let request = ControlRequest(rawValue: name) else {
                    self.reply(ControlResponse(ok: false, message: "unknown command '\(name)'"),
                               on: connection)
                    return
                }

                // The handler touches app state, so it runs on the main thread
                // and the reply comes back out here.
                DispatchQueue.main.async {
                    let response = self.handler(request)
                    self.reply(response, on: connection)
                }
            }
        }
        try server.start()
        self.server = server
    }

    private func reply(_ response: ControlResponse, on connection: UnixSocketServer.Connection) {
        guard let data = try? JSONEncoder().encode(response),
              let line = String(data: data, encoding: .utf8)
        else {
            connection.send(line: #"{"ok":false,"message":"encoding failed"}"#)
            connection.close()
            return
        }
        connection.send(line: line)
        // One request per connection: the CLI is not a long-lived peer.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            connection.close()
        }
    }

    public func stop() {
        server?.stop()
        server = nil
    }
}
