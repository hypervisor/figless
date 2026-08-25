import Foundation
import FiglessCore

/// Runs the commands completion specs ask for.
///
/// Dynamic generators are the reason `git switch <tab>` can list your branches,
/// and they work by running a real command — `git branch --no-color`, `npm
/// run`, `docker ps`. Four things matter here:
///
///   * the command runs in the shell session's working directory and with the
///     environment that session reported, or `npm run` finds the wrong project
///   * it is resolved against the *session's* PATH, not the app's, or nothing
///     installed via Homebrew, nvm, pyenv or asdf is ever found
///   * it is killed on a deadline, so a hung `kubectl` cannot wedge the popup
///   * the whole process group goes, not just the direct child, or a generator
///     that pipes two commands together leaves an orphan behind
public final class ProcessRunner {
    public struct Result {
        public var stdout: String
        public var stderr: String
        public var exitCode: Int32
    }

    public enum RunError: Error, CustomStringConvertible {
        case notFound(String)
        case timedOut(String, TimeInterval)
        case cancelled
        case launchFailed(String, String)

        public var description: String {
            switch self {
            case .notFound(let exe): return "command not found: \(exe)"
            case .timedOut(let exe, let seconds):
                return "\(exe) did not finish within \(String(format: "%.1f", seconds))s"
            case .cancelled: return "cancelled"
            case .launchFailed(let exe, let reason): return "failed to run \(exe): \(reason)"
            }
        }
    }

    /// A handle the caller keeps so a newer keystroke can cancel older work.
    public final class Handle {
        private let lock = NSLock()
        private var pid: pid_t = 0
        private var cancelled = false
        private var finished = false

        public var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }

        /// - Returns: false if the work was cancelled before the child started,
        ///   in which case the caller must not spawn it.
        fileprivate func attach(pid: pid_t) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            self.pid = pid
            return true
        }

        fileprivate func markFinished() {
            lock.lock(); finished = true; pid = 0; lock.unlock()
        }

        public func cancel() {
            lock.lock()
            cancelled = true
            let target = finished ? 0 : pid
            lock.unlock()
            if target > 0 { Spawn.terminate(pid: target) }
        }
    }

    private let queue = DispatchQueue(label: "com.figless.generators",
                                      qos: .userInitiated,
                                      attributes: .concurrent)
    private let defaultTimeout: TimeInterval
    /// A generator that dumps a gigabyte is a bug, not a suggestion list.
    private let maxOutputBytes = 4 * 1024 * 1024

    public init(defaultTimeout: TimeInterval = 5.0) {
        self.defaultTimeout = defaultTimeout
    }

    @discardableResult
    public func run(executable: String,
                    arguments: [String],
                    workingDirectory: String?,
                    environment: [String: String],
                    timeout: TimeInterval? = nil,
                    completion: @escaping (Swift.Result<Result, RunError>) -> Void) -> Handle {
        let handle = Handle()
        let deadline = timeout ?? defaultTimeout

        queue.async { [weak self] in
            guard let self else { return }
            guard !handle.isCancelled else {
                completion(.failure(.cancelled))
                return
            }

            guard let resolved = Self.resolve(executable: executable, environment: environment) else {
                completion(.failure(.notFound(executable)))
                return
            }

            let child: Spawn.Child
            do {
                child = try Spawn.run(
                    executable: resolved.path,
                    arguments: arguments,
                    workingDirectory: workingDirectory.map(Self.expandTilde),
                    environment: environment
                )
            } catch {
                completion(.failure(.launchFailed(executable, "\(error)")))
                return
            }

            guard handle.attach(pid: child.pid) else {
                Spawn.terminate(pid: child.pid)
                close(child.stdout)
                close(child.stderr)
                Spawn.reap(pid: child.pid)
                completion(.failure(.cancelled))
                return
            }

            // Drain both pipes concurrently: filling either kernel buffer while
            // waiting on the other is the classic way to deadlock here.
            var outData = Data()
            var errData = Data()
            let group = DispatchGroup()
            let readers = DispatchQueue(label: "com.figless.generators.io", attributes: .concurrent)
            let limit = self.maxOutputBytes

            group.enter()
            readers.async {
                outData = Spawn.readAll(child.stdout, limit: limit)
                group.leave()
            }
            group.enter()
            readers.async {
                errData = Spawn.readAll(child.stderr, limit: limit)
                group.leave()
            }

            let exitCode = Spawn.wait(pid: child.pid, timeout: deadline)
            if exitCode == nil {
                Spawn.terminate(pid: child.pid)
                Spawn.reap(pid: child.pid)
            }
            // The pipes close when the child and everything it spawned exit,
            // which is what makes this return rather than hang after a kill.
            group.wait()
            handle.markFinished()

            if handle.isCancelled {
                completion(.failure(.cancelled))
                return
            }
            guard let exitCode else {
                completion(.failure(.timedOut(executable, deadline)))
                return
            }

            completion(.success(Result(
                stdout: String(decoding: outData, as: UTF8.self),
                stderr: String(decoding: errData, as: UTF8.self),
                exitCode: exitCode
            )))
        }

        return handle
    }

    // MARK: - Helpers

    static func expandTilde(_ path: String) -> String {
        Paths.expandingTilde(path)
    }

    /// Resolve a command against the session's PATH rather than the app's. The
    /// app is launched by launchd or Finder and has a minimal PATH, so without
    /// this, generators for anything not in /usr/bin would silently find
    /// nothing.
    static func resolve(executable: String, environment: [String: String]) -> URL? {
        let fm = FileManager.default

        if executable.contains("/") {
            let path = expandTilde(executable)
            return fm.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }

        let searchPath = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        for directory in searchPath.split(separator: ":") where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: expandTilde(String(directory)))
                .appendingPathComponent(executable)
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}
