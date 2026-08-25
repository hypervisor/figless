import Foundation
import FiglessCore
import FiglessProto

/// One connected zsh session.
public final class ShellSession {
    public let id: String
    public private(set) var hello: ShellMessage.Hello
    public let connection: UnixSocketServer.Connection

    public private(set) var buffer: String = ""
    public private(set) var cursor: Int = 0
    public private(set) var cwd: String
    public private(set) var alias: String?
    /// True between `preexec` and the next prompt: a command is running, so
    /// there is no line to complete.
    public private(set) var isRunningCommand = false
    public private(set) var lastEditSerial = 0
    /// The prompt line the shell is currently editing. Echoed back on any edit
    /// so the shell can discard one computed for a line it has moved past.
    public private(set) var generation = 0
    public private(set) var lastActivity = Date()

    /// Whether the shell currently thinks the popup is up.
    var shellBelievesVisible = false

    init(hello: ShellMessage.Hello, connection: UnixSocketServer.Connection) {
        self.id = hello.sessionID
        self.hello = hello
        self.connection = connection
        self.cwd = hello.cwd
    }

    func apply(_ edit: ShellMessage.Edit) -> Bool {
        // Out-of-order delivery cannot happen on a stream socket, but a
        // reconnect resets the counter, so only reject a strictly older serial
        // from the same run.
        if edit.serial != 0 && edit.serial < lastEditSerial { return false }
        lastEditSerial = edit.serial
        generation = edit.generation
        buffer = edit.buffer
        cursor = max(0, min(edit.cursor, edit.buffer.count))
        if let cwd = edit.cwd, !cwd.isEmpty { self.cwd = cwd }
        isRunningCommand = false
        lastActivity = Date()
        return true
    }

    func apply(_ prompt: ShellMessage.Prompt) {
        if !prompt.cwd.isEmpty { cwd = prompt.cwd }
        if let alias = prompt.alias { self.alias = alias }
        isRunningCommand = false
        buffer = ""
        cursor = 0
        lastActivity = Date()
    }

    func markRunningCommand() {
        isRunningCommand = true
        buffer = ""
        cursor = 0
        lastActivity = Date()
    }

    public func send(_ message: HostMessage) {
        connection.send(line: message.shellLine())
    }

    /// Tell the shell whether the popup is up, but only when it changes: this
    /// message flips a key binding on the shell side.
    func setVisible(_ visible: Bool) {
        guard visible != shellBelievesVisible else { return }
        shellBelievesVisible = visible
        send(.visible(visible))
    }

    public var shellContext: FigCommon_ShellContext {
        var context = FigCommon_ShellContext()
        context.pid = hello.pid
        context.ttys = hello.tty
        context.processName = "zsh"
        context.currentWorkingDirectory = cwd
        context.sessionID = id
        if let terminal = hello.terminal { context.terminal = terminal }
        context.hostname = hello.hostname
        context.shellPath = hello.shellPath
        context.shellIntegrationVersion = hello.integrationVersion
        context.preexec = isRunningCommand
        if let alias { context.alias = alias }
        return context
    }
}

/// Every connected shell, and which one the popup is currently following.
public final class ShellSessionRegistry {
    private var sessions: [String: ShellSession] = [:]
    private var byConnection: [Int: String] = [:]

    /// The session the popup is tracking. Set from terminal focus, and from
    /// edit activity when focus information is unavailable.
    public private(set) var activeSessionID: String?

    public var onActiveSessionChanged: ((ShellSession?) -> Void)?

    public init() {}

    public var all: [ShellSession] { Array(sessions.values) }
    public var count: Int { sessions.count }

    public var active: ShellSession? {
        guard let id = activeSessionID else { return nil }
        return sessions[id]
    }

    public func session(id: String) -> ShellSession? { sessions[id] }

    public func session(forConnection connectionID: Int) -> ShellSession? {
        guard let id = byConnection[connectionID] else { return nil }
        return sessions[id]
    }

    @discardableResult
    public func register(hello: ShellMessage.Hello,
                         connection: UnixSocketServer.Connection) -> ShellSession {
        // A reconnect from the same session replaces the old entry.
        if let existing = sessions[hello.sessionID], existing.connection.id != connection.id {
            byConnection.removeValue(forKey: existing.connection.id)
        }
        let session = ShellSession(hello: hello, connection: connection)
        sessions[hello.sessionID] = session
        byConnection[connection.id] = hello.sessionID
        if activeSessionID == nil { setActive(hello.sessionID) }
        Log.info("session \(hello.sessionID) connected (pid \(hello.pid), \(hello.terminal ?? "unknown terminal"))")
        return session
    }

    public func remove(connectionID: Int) {
        guard let id = byConnection.removeValue(forKey: connectionID) else { return }
        sessions.removeValue(forKey: id)
        Log.info("session \(id) disconnected")
        if activeSessionID == id {
            setActive(sessions.values.max(by: { $0.lastActivity < $1.lastActivity })?.id)
        }
    }

    public func setActive(_ id: String?) {
        guard activeSessionID != id else { return }
        if let previous = activeSessionID, let session = sessions[previous] {
            session.setVisible(false)
        }
        activeSessionID = id
        onActiveSessionChanged?(id.flatMap { sessions[$0] })
    }

    /// Find the session belonging to a terminal window, using whatever
    /// identifiers the terminal exposes.
    public func session(terminalSessionID: String?, tty: String?, pid: Int32?) -> ShellSession? {
        if let terminalSessionID, !terminalSessionID.isEmpty {
            if let match = sessions.values.first(where: { $0.hello.terminalSessionID == terminalSessionID }) {
                return match
            }
        }
        if let tty, !tty.isEmpty {
            if let match = sessions.values.first(where: { $0.hello.tty == tty }) {
                return match
            }
        }
        if let pid {
            if let match = sessions.values.first(where: { $0.hello.pid == pid }) {
                return match
            }
        }
        return nil
    }
}
