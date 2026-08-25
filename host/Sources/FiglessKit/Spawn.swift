import Darwin
import Dispatch
import Foundation
import FiglessCore

/// A thin `posix_spawn` wrapper for running completion generators.
///
/// Foundation's `Process` cannot put a child in its own process group on macOS
/// without reaching into private KVC, and inheriting figless's group would mean
/// a timeout kill could signal the app itself. `posix_spawn` states the
/// intention directly: `POSIX_SPAWN_SETPGROUP` with pgroup 0 makes the child a
/// group leader, so `killpg` on it takes down the whole pipeline and nothing
/// else.
enum Spawn {
    struct Child {
        let pid: pid_t
        let stdout: Int32
        let stderr: Int32
    }

    enum SpawnError: Error, CustomStringConvertible {
        case pipeFailed(Int32)
        case spawnFailed(Int32)

        var description: String {
            switch self {
            case .pipeFailed(let code):
                return "pipe() failed: \(String(cString: strerror(code)))"
            case .spawnFailed(let code):
                return "posix_spawn failed: \(String(cString: strerror(code)))"
            }
        }
    }

    static func run(executable: String,
                    arguments: [String],
                    workingDirectory: String?,
                    environment: [String: String]) throws -> Child {
        var outPipe: [Int32] = [0, 0]
        var errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0 else { throw SpawnError.pipeFailed(errno) }
        guard pipe(&errPipe) == 0 else {
            close(outPipe[0]); close(outPipe[1])
            throw SpawnError.pipeFailed(errno)
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        // A generator must never be able to read the user's terminal.
        posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], 2)
        posix_spawn_file_actions_addclose(&fileActions, outPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, outPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[1])

        if let workingDirectory, !workingDirectory.isEmpty {
            posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory)
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
        argv.append(nil)
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            argv.forEach { $0.map { free($0) } }
            envp.forEach { $0.map { free($0) } }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &fileActions, &attributes, argv, envp)

        close(outPipe[1])
        close(errPipe[1])

        guard result == 0 else {
            close(outPipe[0])
            close(errPipe[0])
            throw SpawnError.spawnFailed(result)
        }

        return Child(pid: pid, stdout: outPipe[0], stderr: errPipe[0])
    }

    /// SIGTERM the child's process group, then SIGKILL what is left.
    static func terminate(pid: pid_t) {
        guard pid > 0 else { return }
        if killpg(pid, SIGTERM) != 0 { kill(pid, SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            if killpg(pid, SIGKILL) != 0 { kill(pid, SIGKILL) }
        }
    }

    /// Read a file descriptor to EOF, keeping at most `limit` bytes.
    static func readAll(_ fd: Int32, limit: Int) -> Data {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                if collected.count < limit {
                    collected.append(contentsOf: buffer[0..<n])
                }
                continue
            }
            if n < 0 && errno == EINTR { continue }
            break
        }
        close(fd)
        return collected
    }

    /// Wait for the child, giving up after `timeout`.
    /// - Returns: the exit status, or nil if it timed out.
    static func wait(pid: pid_t, timeout: TimeInterval) -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        var status: Int32 = 0

        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return exitCode(from: status) }
            if result < 0 {
                if errno == EINTR { continue }
                // Already reaped, or never ours.
                return 0
            }
            if Date() >= deadline { return nil }
            // 2ms is short enough that a fast generator is not held up and long
            // enough that a slow one does not spin a core.
            usleep(2000)
        }
    }

    /// Reap a child that was killed, so it does not linger as a zombie.
    static func reap(pid: pid_t) {
        var status: Int32 = 0
        for _ in 0..<100 {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid || (result < 0 && errno != EINTR) { return }
            usleep(2000)
        }
    }

    private static func exitCode(from status: Int32) -> Int32 {
        // WIFEXITED / WEXITSTATUS, which are macros and so unavailable in Swift.
        if status & 0x7F == 0 { return (status >> 8) & 0xFF }
        // Killed by a signal: report it the way a shell would.
        return 128 + (status & 0x7F)
    }
}
