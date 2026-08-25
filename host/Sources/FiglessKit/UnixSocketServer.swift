import Darwin
import Dispatch
import Foundation
import FiglessCore

/// A line-oriented unix domain socket server.
///
/// Plain POSIX sockets with `DispatchSource` rather than Network.framework: the
/// peers are zsh functions writing newline-terminated JSON, the traffic is a
/// handful of small messages per keystroke, and an idle listener costs nothing
/// because there is no polling anywhere in here.
public final class UnixSocketServer {
    public final class Connection {
        public let id: Int
        private let fd: Int32
        private let queue: DispatchQueue
        private var readSource: DispatchSourceRead?
        private var inbox = Data()
        private var closed = false
        private let writeLock = NSLock()

        /// Called on the server queue for each complete line.
        public var onLine: ((Data) -> Void)?
        public var onClose: (() -> Void)?

        init(id: Int, fd: Int32, queue: DispatchQueue) {
            self.id = id
            self.fd = fd
            self.queue = queue
        }

        func start() {
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.readAvailable() }
            source.setCancelHandler { [fd] in Darwin.close(fd) }
            readSource = source
            source.resume()
        }

        private func readAvailable() {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n > 0 {
                    inbox.append(contentsOf: buffer[0..<n])
                    drainLines()
                    if n < buffer.count { return }
                    continue
                }
                if n == 0 { close(); return }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                close()
                return
            }
        }

        private func drainLines() {
            while let idx = inbox.firstIndex(of: 0x0A) {
                let line = inbox[inbox.startIndex..<idx]
                inbox = inbox[inbox.index(after: idx)...]
                if !line.isEmpty { onLine?(Data(line)) }
            }
            // A peer that never sends a newline must not be able to grow this
            // without bound.
            if inbox.count > 4 * 1024 * 1024 {
                Log.warn("connection \(id): dropping oversized partial message")
                inbox.removeAll(keepingCapacity: false)
            }
        }

        /// Non-blocking write. A shell that has stopped reading is disconnected
        /// rather than allowed to back up the app.
        @discardableResult
        public func send(_ data: Data) -> Bool {
            writeLock.lock()
            defer { writeLock.unlock() }
            guard !closed else { return false }

            var remaining = data
            while !remaining.isEmpty {
                let written: Int = remaining.withUnsafeBytes { raw in
                    Darwin.send(fd, raw.baseAddress, raw.count, 0)
                }
                if written > 0 {
                    remaining = remaining.dropFirst(written)
                    continue
                }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    Log.warn("connection \(id): send buffer full, dropping peer")
                }
                queue.async { [weak self] in self?.close() }
                return false
            }
            return true
        }

        @discardableResult
        public func send(line: String) -> Bool {
            send(Data((line + "\n").utf8))
        }

        public func close() {
            writeLock.lock()
            let alreadyClosed = closed
            closed = true
            writeLock.unlock()
            guard !alreadyClosed else { return }
            readSource?.cancel()
            readSource = nil
            onClose?()
        }
    }

    private let path: String
    private let queue: DispatchQueue
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var nextID = 0
    private var connections: [Int: Connection] = [:]

    /// Called on the server queue when a shell connects.
    public var onConnect: ((Connection) -> Void)?

    public init(path: String, label: String) {
        self.path = path
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    public enum StartError: Error, CustomStringConvertible {
        case pathTooLong(String)
        case inUse(String)
        case systemCall(String, Int32)

        public var description: String {
            switch self {
            case .pathTooLong(let p):
                return "socket path is too long for sun_path (104 bytes): \(p)"
            case .inUse(let p):
                return "another figless instance is already listening on \(p)"
            case .systemCall(let call, let code):
                return "\(call) failed: \(String(cString: strerror(code))) (\(code))"
            }
        }
    }

    public func start() throws {
        guard path.utf8.count < 104 else { throw StartError.pathTooLong(path) }

        // A leftover socket file from a crash is not the same as a live one.
        // Probe it before unlinking so two running apps cannot fight.
        if FileManager.default.fileExists(atPath: path) {
            if probeIsAlive() { throw StartError.inUse(path) }
            try? FileManager.default.removeItem(atPath: path)
        }
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.systemCall("socket", errno) }

        guard let address = UnixSocketAddress(path: path) else {
            Darwin.close(fd)
            throw StartError.pathTooLong(path)
        }
        let bindResult = address.withSockaddr { sa, length in Darwin.bind(fd, sa, length) }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw StartError.systemCall("bind", errno)
        }

        // Only this user may talk to the app.
        chmod(path, 0o600)

        guard Darwin.listen(fd, 64) == 0 else {
            Darwin.close(fd)
            throw StartError.systemCall("listen", errno)
        }
        setNonBlocking(fd)
        listenFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending() }
        source.setCancelHandler { Darwin.close(fd) }
        acceptSource = source
        source.resume()
        Log.info("listening on \(path)")
    }

    private func probeIsAlive() -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        guard let address = UnixSocketAddress(path: path) else { return false }
        return address.withSockaddr { sa, length in Darwin.connect(fd, sa, length) } == 0
    }

    private func acceptPending() {
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                return
            }
            setNonBlocking(clientFD)
            // Small writes should go out immediately; a keystroke verdict
            // waiting on Nagle would be visible as input lag.
            var one: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

            nextID += 1
            let connection = Connection(id: nextID, fd: clientFD, queue: queue)
            connections[connection.id] = connection
            let id = connection.id
            let existingOnClose = connection.onClose
            connection.onClose = { [weak self] in
                existingOnClose?()
                self?.queue.async { self?.connections.removeValue(forKey: id) }
            }
            onConnect?(connection)
            connection.start()
        }
    }

    private func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    public func broadcast(_ line: String) {
        queue.async { [weak self] in
            self?.connections.values.forEach { $0.send(line: line) }
        }
    }

    public func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        queue.sync {
            connections.values.forEach { $0.close() }
            connections.removeAll()
        }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Run `body` on the server's queue.
    public func perform(_ body: @escaping () -> Void) {
        queue.async(execute: body)
    }
}
