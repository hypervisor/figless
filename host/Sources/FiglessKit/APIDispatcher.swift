import AppKit
import Foundation
import FiglessCore
import FiglessProto

/// Handles `ClientOriginatedMessage`s from the popup.
///
/// The message set is the upstream one minus everything unrelated to
/// completion, so the popup's own request layer works untouched while auth,
/// telemetry, install and update simply do not exist to be called.
public final class APIDispatcher {
    /// Everything the dispatcher needs from the rest of the app, as closures so
    /// this stays testable without a window server.
    public struct Environment {
        public var positionWindow: (CGSize?, CGSize?, Bool) -> AutocompleteWindowController.Geometry
        public var insertText: (String?, InsertionTranslator.Edit) -> Bool
        public var setInterceptKeystrokes: (Bool, Bool, String?) -> Void
        public var activeSessionCWD: () -> String?
        public var sessionEnvironment: (String?) -> [String: String]
        public var focusWindow: (Fig_FocusAction) -> Void

        public init(
            positionWindow: @escaping (CGSize?, CGSize?, Bool) -> AutocompleteWindowController.Geometry,
            insertText: @escaping (String?, InsertionTranslator.Edit) -> Bool,
            setInterceptKeystrokes: @escaping (Bool, Bool, String?) -> Void,
            activeSessionCWD: @escaping () -> String?,
            sessionEnvironment: @escaping (String?) -> [String: String],
            focusWindow: @escaping (Fig_FocusAction) -> Void
        ) {
            self.positionWindow = positionWindow
            self.insertText = insertText
            self.setInterceptKeystrokes = setInterceptKeystrokes
            self.activeSessionCWD = activeSessionCWD
            self.sessionEnvironment = sessionEnvironment
            self.focusWindow = focusWindow
        }
    }

    private let settings: SettingsStore
    private let state: SettingsStore
    private let notifications: NotificationBus
    private let processRunner: ProcessRunner
    private let history: HistoryStore
    private let environment: Environment

    /// Generator runs keyed by the popup's request id, so a superseded
    /// keystroke's work can be cancelled when the popup stops caring.
    private let runsLock = NSLock()
    private var activeRuns: [Int64: ProcessRunner.Handle] = [:]

    public var send: ((Data) -> Void)?

    public init(settings: SettingsStore,
                state: SettingsStore,
                notifications: NotificationBus,
                processRunner: ProcessRunner,
                history: HistoryStore,
                environment: Environment) {
        self.settings = settings
        self.state = state
        self.notifications = notifications
        self.processRunner = processRunner
        self.history = history
        self.environment = environment
    }

    public func handle(_ payload: Data) {
        guard let request = try? Fig_ClientOriginatedMessage(serializedBytes: payload) else {
            Log.warn("could not decode request from popup")
            return
        }
        let id = request.hasID ? request.id : 0

        guard let submessage = request.submessage else {
            respond(id: id, with: .error("empty request"))
            return
        }

        switch submessage {
        case .pingRequest:
            respond(id: id, with: .pingResponse(Fig_PingResponse()))

        case .positionWindowRequest(let req):
            let size = req.hasSize ? CGSize(width: CGFloat(req.size.width),
                                            height: CGFloat(req.size.height)) : nil
            let anchor = req.hasAnchor ? CGSize(width: CGFloat(req.anchor.x),
                                                height: CGFloat(req.anchor.y)) : nil
            let geometry = environment.positionWindow(size, anchor, req.dryrun)
            var response = Fig_PositionWindowResponse()
            response.isAbove = geometry.isAbove
            response.isClipped = geometry.isClipped
            respond(id: id, with: .positionWindowResponse(response))

        case .insertTextRequest(let req):
            handleInsert(req, id: id)

        case .updateApplicationPropertiesRequest(let req):
            environment.setInterceptKeystrokes(
                req.interceptBoundKeystrokes,
                req.interceptGlobalKeystrokes,
                req.hasCurrentTerminalSessionID ? req.currentTerminalSessionID : nil
            )
            respond(id: id, with: .success(true))

        case .notificationRequest(let req):
            let type = req.hasType ? req.type : .all
            if req.subscribe {
                notifications.subscribe(type, requestID: id)
            } else {
                notifications.unsubscribe(type)
            }
            respond(id: id, with: .success(true))

        case .getSettingsPropertyRequest(let req):
            var response = Fig_GetSettingsPropertyResponse()
            if req.hasKey, !req.key.isEmpty {
                response.jsonBlob = Self.jsonValue(settings.value(req.key))
                response.isDefault = settings.value(req.key) == nil
            } else {
                response.jsonBlob = settings.jsonBlob()
                response.isDefault = false
            }
            respond(id: id, with: .getSettingsPropertyResponse(response))

        case .updateSettingsPropertyRequest(let req):
            do {
                try settings.set(req.key, to: Self.decodeJSON(req.hasValue ? req.value : nil))
                respond(id: id, with: .success(true))
            } catch {
                respond(id: id, with: .error("could not write settings: \(error.localizedDescription)"))
            }

        case .getLocalStateRequest(let req):
            var response = Fig_GetLocalStateResponse()
            if req.hasKey, !req.key.isEmpty {
                response.jsonBlob = Self.jsonValue(state.value(req.key))
            } else {
                response.jsonBlob = state.jsonBlob()
            }
            respond(id: id, with: .getLocalStateResponse(response))

        case .updateLocalStateRequest(let req):
            do {
                try state.set(req.key, to: Self.decodeJSON(req.hasValue ? req.value : nil))
                respond(id: id, with: .success(true))
            } catch {
                respond(id: id, with: .error("could not write state: \(error.localizedDescription)"))
            }

        case .readFileRequest(let req):
            let url = FileSystemAPI.resolve(req.path, sessionCWD: environment.activeSessionCWD())
            do {
                let response = try FileSystemAPI.read(url, binary: req.isBinaryFile)
                respond(id: id, with: .readFileResponse(response))
            } catch {
                respond(id: id, with: .error("could not read \(url.path)"))
            }

        case .writeFileRequest(let req):
            let url = FileSystemAPI.resolve(req.path, sessionCWD: environment.activeSessionCWD())
            do {
                try FileSystemAPI.write(url,
                                        text: req.data.flatMap { if case .text(let t) = $0 { return t } else { return nil } },
                                        binary: req.data.flatMap { if case .binary(let b) = $0 { return b } else { return nil } },
                                        append: false)
                respond(id: id, with: .success(true))
            } catch {
                respond(id: id, with: .error("could not write \(url.path)"))
            }

        case .appendToFileRequest(let req):
            let url = FileSystemAPI.resolve(req.path, sessionCWD: environment.activeSessionCWD())
            do {
                try FileSystemAPI.write(url,
                                        text: req.data.flatMap { if case .text(let t) = $0 { return t } else { return nil } },
                                        binary: req.data.flatMap { if case .binary(let b) = $0 { return b } else { return nil } },
                                        append: true)
                respond(id: id, with: .success(true))
            } catch {
                respond(id: id, with: .error("could not append to \(url.path)"))
            }

        case .contentsOfDirectoryRequest(let req):
            let url = FileSystemAPI.resolve(req.directory, sessionCWD: environment.activeSessionCWD())
            do {
                let response = try FileSystemAPI.contentsOfDirectory(url)
                respond(id: id, with: .contentsOfDirectoryResponse(response))
            } catch {
                respond(id: id, with: .error("could not list \(url.path)"))
            }

        case .destinationOfSymbolicLinkRequest(let req):
            let cwd = environment.activeSessionCWD()
            let url = FileSystemAPI.resolve(req.path, sessionCWD: cwd)
            do {
                let response = try FileSystemAPI.destinationOfSymbolicLink(url, sessionCWD: cwd)
                respond(id: id, with: .destinationOfSymbolicLinkResponse(response))
            } catch {
                respond(id: id, with: .error("not a symlink: \(url.path)"))
            }

        case .createDirectoryRequest(let req):
            let url = FileSystemAPI.resolve(req.path, sessionCWD: environment.activeSessionCWD())
            do {
                try FileSystemAPI.createDirectory(url, recursive: req.recursive)
                respond(id: id, with: .success(true))
            } catch {
                respond(id: id, with: .error("could not create \(url.path)"))
            }

        case .runProcessRequest(let req):
            handleRunProcess(req, id: id)

        case .historyQueryRequest(let req):
            let env = environment.sessionEnvironment(nil)
            let rows = history.query(sql: req.query, environment: env)
            var response = Fig_HistoryQueryResponse()
            response.jsonArray = Self.jsonArray(rows)
            respond(id: id, with: .historyQueryResponse(response))

        case .getPlatformInfoRequest:
            var response = Fig_GetPlatformInfoResponse()
            response.os = .macos
            respond(id: id, with: .getPlatformInfoResponse(response))

        case .windowFocusRequest(let req):
            environment.focusWindow(req.hasType ? req.type : .returnFocus)
            respond(id: id, with: .success(true))

        case .openInExternalApplicationRequest(let req):
            handleOpenExternal(req.hasURL ? req.url : "", id: id)

        case .dragWindowRequest:
            // The popup is anchored to the caret; there is nothing to drag.
            respond(id: id, with: .success(true))
        }
    }

    // MARK: - Handlers

    private func handleInsert(_ request: Fig_InsertTextRequest, id: Int64) {
        let sessionID = request.hasTerminalSessionID ? request.terminalSessionID : nil

        let edit: InsertionTranslator.Edit
        switch request.type {
        case .text(let text):
            edit = InsertionTranslator.decode(text)
        case .update(let update):
            edit = InsertionTranslator.fromTextUpdate(
                insertion: update.hasInsertion ? update.insertion : "",
                deletion: update.hasDeletion ? Int(update.deletion) : 0,
                offset: update.hasOffset ? Int(update.offset) : 0
            )
        case .none:
            respond(id: id, with: .error("insert request had no text"))
            return
        }

        if environment.insertText(sessionID, edit) {
            respond(id: id, with: .success(true))
        } else {
            respond(id: id, with: .error("no shell session to insert into"))
        }
    }

    private func handleRunProcess(_ request: Fig_RunProcessRequest, id: Int64) {
        let sessionID = request.hasTerminalSessionID ? request.terminalSessionID : nil
        var env = environment.sessionEnvironment(sessionID)
        for variable in request.env where variable.hasValue {
            env[variable.key] = variable.value
        }

        let cwd = request.hasWorkingDirectory && !request.workingDirectory.isEmpty
            ? request.workingDirectory
            : environment.activeSessionCWD()
        if let cwd { env["PWD"] = cwd }

        let timeout: TimeInterval?
        if request.hasTimeout {
            timeout = TimeInterval(request.timeout.secs)
                + TimeInterval(request.timeout.nanos) / 1_000_000_000
        } else {
            let configured = settings.double(SettingKey.scriptTimeout, default: 0)
            timeout = configured > 0 ? configured : nil
        }

        let handle = processRunner.run(
            executable: request.executable,
            arguments: request.arguments,
            workingDirectory: cwd,
            environment: env,
            timeout: timeout
        ) { [weak self] result in
            guard let self else { return }
            self.runsLock.lock()
            self.activeRuns.removeValue(forKey: id)
            self.runsLock.unlock()

            switch result {
            case .success(let output):
                var response = Fig_RunProcessResponse()
                response.stdout = output.stdout
                response.stderr = output.stderr
                response.exitCode = output.exitCode
                self.respond(id: id, with: .runProcessResponse(response))

            case .failure(.cancelled):
                // Nothing is waiting on a cancelled run.
                break

            case .failure(let error):
                // A generator that cannot run is a normal outcome — the tool
                // may simply not be installed — so it comes back as a non-zero
                // exit rather than an error the popup has to special-case.
                Log.debug("generator failed: \(error.description)")
                var response = Fig_RunProcessResponse()
                response.stdout = ""
                response.stderr = error.description
                response.exitCode = 127
                self.respond(id: id, with: .runProcessResponse(response))
            }
        }

        runsLock.lock()
        activeRuns[id] = handle
        runsLock.unlock()
    }

    /// Cancel in-flight generator work, e.g. when the buffer changed and the
    /// results would be stale anyway.
    public func cancelActiveRuns() {
        runsLock.lock()
        let handles = Array(activeRuns.values)
        activeRuns.removeAll()
        runsLock.unlock()
        handles.forEach { $0.cancel() }
    }

    private func handleOpenExternal(_ urlString: String, id: Int64) {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased() else {
            respond(id: id, with: .error("invalid url"))
            return
        }
        // A completion spec is arbitrary JavaScript from the spec collection.
        // Let it open documentation; do not let it hand `file:` or a custom
        // scheme to LaunchServices.
        guard ["http", "https", "mailto"].contains(scheme) else {
            Log.warn("refused to open \(scheme): url from popup")
            respond(id: id, with: .error("scheme not allowed"))
            return
        }
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        respond(id: id, with: .success(true))
    }

    // MARK: - Plumbing

    private func respond(id: Int64, with submessage: Fig_ServerOriginatedMessage.OneOf_Submessage) {
        var message = Fig_ServerOriginatedMessage()
        message.id = id
        message.submessage = submessage
        guard let data = try? message.serializedData() else {
            Log.error("failed to serialize response for \(id)")
            return
        }
        send?(data)
    }

    static func jsonValue(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "null" }
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              var string = String(data: data, encoding: .utf8)
        else { return "null" }
        string.removeFirst()
        string.removeLast()
        return string
    }

    static func decodeJSON(_ raw: String?) -> Any? {
        guard let raw, !raw.isEmpty else { return nil }
        guard let data = raw.data(using: .utf8) else { return nil }
        if let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return value is NSNull ? nil : value
        }
        return raw
    }

    static func jsonArray(_ rows: [[String: Any]]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: rows, options: []),
              let string = String(data: data, encoding: .utf8)
        else { return "[]" }
        return string
    }
}
