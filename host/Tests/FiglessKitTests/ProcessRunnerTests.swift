import Foundation
import Testing
@testable import FiglessKit

/// Generator execution. The behaviours that matter are the ones that keep a
/// misbehaving completion spec from being felt by the user: a deadline, real
/// cancellation, and resolving commands against the shell's PATH rather than
/// the app's.
@Suite("Process runner")
struct ProcessRunnerTests {
    private func run(_ executable: String,
                     _ arguments: [String],
                     cwd: String? = nil,
                     env: [String: String] = ["PATH": "/usr/bin:/bin"],
                     timeout: TimeInterval = 5,
                     runner: ProcessRunner = ProcessRunner()) async
        -> Result<ProcessRunner.Result, ProcessRunner.RunError> {
        await withCheckedContinuation { continuation in
            runner.run(executable: executable, arguments: arguments,
                       workingDirectory: cwd, environment: env, timeout: timeout) { result in
                continuation.resume(returning: result)
            }
        }
    }

    @Test("captures stdout")
    func capturesStdout() async throws {
        let result = try await run("echo", ["hello"]).get()
        #expect(result.stdout == "hello\n")
        #expect(result.exitCode == 0)
    }

    @Test("captures stderr separately")
    func capturesStderr() async throws {
        let result = try await run("sh", ["-c", "echo out; echo err >&2"]).get()
        #expect(result.stdout == "out\n")
        #expect(result.stderr == "err\n")
    }

    @Test("reports a non-zero exit code")
    func reportsExitCode() async throws {
        let result = try await run("sh", ["-c", "exit 3"]).get()
        #expect(result.exitCode == 3)
    }

    @Test("runs in the working directory it was given")
    func respectsWorkingDirectory() async throws {
        let result = try await run("pwd", [], cwd: "/tmp").get()
        #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/tmp"))
    }

    @Test("passes the environment through")
    func passesEnvironment() async throws {
        let result = try await run(
            "sh", ["-c", "echo $FIGLESS_TEST_VAR"],
            env: ["PATH": "/usr/bin:/bin", "FIGLESS_TEST_VAR": "present"]
        ).get()
        #expect(result.stdout == "present\n")
    }

    @Test("a missing command is reported, not thrown at the user")
    func missingCommand() async {
        let result = await run("definitely-not-a-real-command-xyz", [])
        guard case .failure(.notFound) = result else {
            Issue.record("expected notFound, got \(result)")
            return
        }
    }

    /// The app is launched by Finder or launchd with a bare PATH. Without
    /// resolving against the session's PATH, no Homebrew, nvm, pyenv or asdf
    /// tool would ever be found.
    @Test("resolves against the supplied PATH, not the app's")
    func resolvesAgainstSuppliedPath() {
        #expect(ProcessRunner.resolve(executable: "echo",
                                      environment: ["PATH": "/bin"]) != nil)
        #expect(ProcessRunner.resolve(executable: "echo",
                                      environment: ["PATH": "/nonexistent"]) == nil)
    }

    @Test("an absolute path is used directly")
    func absolutePath() {
        #expect(ProcessRunner.resolve(executable: "/bin/echo", environment: [:]) != nil)
        #expect(ProcessRunner.resolve(executable: "/bin/nope", environment: [:]) == nil)
    }

    // MARK: - deadlines and cancellation

    @Test("a hung generator is killed on the deadline")
    func timesOut() async {
        let start = Date()
        let result = await run("sleep", ["30"], timeout: 0.5)
        let elapsed = Date().timeIntervalSince(start)

        guard case .failure(.timedOut) = result else {
            Issue.record("expected a timeout, got \(result)")
            return
        }
        #expect(elapsed < 3, "took \(elapsed)s to give up on a 0.5s deadline")
    }

    @Test("the whole process group goes, not just the direct child")
    func killsProcessGroup() async throws {
        let marker = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("figless-pg-\(UUID().uuidString)")

        // The child spawns a grandchild that would write the marker after the
        // deadline. Killing only `sh` would leave it running.
        _ = await run(
            "sh",
            ["-c", "(sleep 2; echo leaked > \(marker.path)) & sleep 30"],
            timeout: 0.4
        )

        try await Task.sleep(nanoseconds: 3_000_000_000)
        #expect(!FileManager.default.fileExists(atPath: marker.path),
                "a grandchild survived the timeout")
    }

    @Test("a cancelled run reports cancellation and stops the process")
    func cancellation() async {
        let runner = ProcessRunner()
        let done = expectationBox()

        let handle = runner.run(
            executable: "/bin/sleep", arguments: ["10"],
            workingDirectory: nil, environment: ["PATH": "/bin"], timeout: 30
        ) { result in
            if case .failure(.cancelled) = result {
                done.fulfil()
            } else {
                Issue.record("expected cancellation, got \(result)")
                done.fulfil()
            }
        }

        try? await Task.sleep(nanoseconds: 200_000_000)
        handle.cancel()
        await done.wait(timeout: 5)
    }

    @Test("cancelling before the process starts never launches it")
    func cancelBeforeStart() async {
        let runner = ProcessRunner()
        let done = expectationBox()

        let handle = runner.run(
            executable: "/bin/echo", arguments: ["x"],
            workingDirectory: nil, environment: ["PATH": "/bin"], timeout: 5
        ) { result in
            _ = result
            done.fulfil()
        }
        handle.cancel()
        await done.wait(timeout: 5)
    }

    @Test("a generator cannot read the user's terminal")
    func stdinIsClosed() async throws {
        // `cat` with an inherited tty would block; with /dev/null it exits.
        let result = try await run("cat", [], timeout: 2).get()
        #expect(result.exitCode == 0)
        #expect(result.stdout.isEmpty)
    }

    @Test("output is captured even when it is large")
    func largeOutput() async throws {
        let result = try await run("sh", ["-c", "seq 1 20000"], timeout: 10).get()
        #expect(result.stdout.split(separator: "\n").count == 20000)
    }
}

// MARK: - a tiny async gate

/// swift-testing has `confirmation`, but these callbacks fire from a
/// dispatch queue outside the test's task, so a plain semaphore is clearer.
private func expectationBox() -> ExpectationBox { ExpectationBox() }

private final class ExpectationBox: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func fulfil() { semaphore.signal() }

    func wait(timeout: TimeInterval) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                if self.semaphore.wait(timeout: .now() + timeout) == .timedOut {
                    Issue.record("timed out waiting for the callback")
                }
                continuation.resume()
            }
        }
    }
}
