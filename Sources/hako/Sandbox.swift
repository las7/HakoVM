import Containerization
import Foundation
import HakoCore

/// Result of one sandboxed command. This is the `--json` object; fields are only ever added.
struct RunResult: Codable, Sendable {
    /// The command's exit code. 124 when it was killed at the timeout, 125 when hako could not run it.
    var exit: Int32
    var stdout: String = ""
    var stderr: String = ""
    var timedOut: Bool = false
    var bootMs: Int = 0
    var totalMs: Int = 0
    var committed: String? = nil
    /// Links the guest left in a writable share that pointed outside it. Removed.
    var quarantinedSymlinks: [String] = []
    /// Protected paths in a writable share that the guest changed. Put back.
    var restoredPaths: [String] = []
    var kept: String? = nil
    /// True when the stream exceeded the output limit and its middle was dropped.
    var stdoutTruncated: Bool = false
    var stderrTruncated: Bool = false
    /// Set when hako itself failed. The guest command did not produce this.
    var error: String? = nil

    static func failure(_ message: String, totalMs: Int = 0) -> RunResult {
        RunResult(exit: 125, totalMs: totalMs, error: message)
    }
}

enum Sandbox {
    static let defaultMaxOutput = 8 << 20

    /// Boot a fresh VM, run one command, tear down. With `stream`, output goes
    /// live to the host's stdout and stderr; otherwise it is captured into the
    /// result, at most `maxOutput` bytes per stream.
    static func run(
        spec: SandboxSpec, request: ExecRequest, commit: String? = nil, overwriteCommit: Bool = true,
        stream: Bool, raw: Bool = false, stdin: (any ReaderStream)? = nil, maxOutput: Int = defaultMaxOutput
    ) async throws -> RunResult {
        let total = Clock()
        if let commit { try CommitName.validate(commit) }
        let session = try await Session.start(spec)
        let out = BufferWriter(limit: maxOutput), err = BufferWriter(limit: maxOutput)
        var result = RunResult(exit: 0, bootMs: session.bootMs)
        var outcome: ExecOutcome? = nil
        do {
            outcome = try await session.exec(
                request,
                stdout: stream ? HandleWriter(.standardOutput, raw: raw) : out,
                stderr: stream ? HandleWriter(.standardError, raw: raw) : err,
                stdin: stdin)
        } catch {
            result.exit = 125
            result.error = String(describing: error)
        }
        if let o = outcome {
            result.exit = o.exit
            result.timedOut = o.timedOut
            if o.cancelled { result.error = "cancelled" }
        }
        let clean = outcome.map { $0.exit == 0 && !$0.timedOut && !$0.cancelled } ?? false
        if commit != nil && !clean && result.error == nil {
            result.error = "command exited \(result.exit); not committing"
        }
        do {
            let report = try await session.stop(commit: clean ? commit : nil, overwrite: overwriteCommit, hurry: !clean)
            result.quarantinedSymlinks = report.quarantinedSymlinks
            result.restoredPaths = report.restoredPaths
            result.kept = report.kept
            result.committed = report.committed
        } catch {
            result.error = String(describing: error)
            if result.exit == 0 { result.exit = 125 }
        }
        result.stdout = out.buffer.text
        result.stderr = err.buffer.text
        result.stdoutTruncated = out.buffer.truncated
        result.stderrTruncated = err.buffer.truncated
        result.totalMs = Int(total.ms)
        trace("done")
        return result
    }
}

extension Sandbox {
    /// The 0.3 entry point, kept so the existing MCP server builds unchanged.
    /// It goes away with the MCP rewrite in the next change.
    static func run(
        opts: CommonOptions, cwd: String, command: [String], env: [String] = [],
        timeout: Int?, commit: String?, stream: Bool
    ) async throws -> RunResult {
        try await run(spec: try opts.spec(), request: ExecRequest(argv: command, cwd: cwd, env: env, timeout: timeout),
                      commit: commit, stream: stream)
    }
}
