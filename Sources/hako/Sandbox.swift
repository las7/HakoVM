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
    /// What hako wants the caller to know: limits of the share protection, clean-up
    /// done for a hako that died, or clean-up that waits for another sandbox.
    var notes: [String] = []

    static func failure(_ message: String, totalMs: Int = 0) -> RunResult {
        RunResult(exit: 125, totalMs: totalMs, error: message)
    }
}

enum Sandbox {
    static let defaultMaxOutput = 8 << 20

    /// Boot a fresh VM, run one command, tear down. With `stream`, output goes
    /// live to the host's stdout and stderr; otherwise it is captured into the
    /// result, at most `maxOutput` bytes per stream. With `tty` (which needs
    /// `stream`), the command gets a pseudo-terminal; the closure runs once the VM is up.
    static func run(
        spec: SandboxSpec, request: ExecRequest, commit: String? = nil, overwriteCommit: Bool = true,
        stream: Bool, raw: Bool = false, stdin: (any ReaderStream)? = nil, tty: (() throws -> TtyIO)? = nil,
        maxOutput: Int = defaultMaxOutput
    ) async throws -> RunResult {
        let total = Clock()
        if let commit { try CommitName.validate(commit) }
        let session = try await Session.start(spec)
        for n in session.notes { warn(n) }
        let out = BufferWriter(limit: maxOutput), err = BufferWriter(limit: maxOutput)
        var result = RunResult(exit: 0, bootMs: session.bootMs)
        result.notes = session.notes
        var outcome: ExecOutcome? = nil
        do {
            let tty = try tty?()
            outcome = try await session.exec(
                request,
                stdout: stream ? HandleWriter(.standardOutput, raw: raw, interactive: tty != nil) : out,
                stderr: stream ? HandleWriter(.standardError, raw: raw) : err,
                stdin: stdin, tty: tty)
        } catch {
            result.exit = 125
            result.error = String(describing: error)
        }
        if let o = outcome {
            result.exit = o.exit
            result.timedOut = o.timedOut
            if o.cancelled { result.error = "cancelled" }
        }
        // An interactive shell exits with its last command's status, not the
        // session's, so with a tty any exit that was not a timeout commits.
        // A VM stopped at the hypervisor never unmounted its disk, so it never commits.
        let dead = await session.dead
        let clean = !dead && (outcome.map { ($0.exit == 0 || tty != nil) && !$0.timedOut && !$0.cancelled } ?? false)
        if commit != nil && !clean && result.error == nil {
            result.error = dead ? "the sandbox stopped answering; not committing" : "command exited \(result.exit); not committing"
        }
        do {
            let report = try await session.stop(commit: clean ? commit : nil, overwrite: overwriteCommit, hurry: !clean)
            result.quarantinedSymlinks = report.quarantinedSymlinks
            result.restoredPaths = report.restoredPaths
            result.kept = report.kept
            result.committed = report.committed
            result.notes += report.notes
            for n in report.notes { warn(n) }
            if let e = report.commitError {
                result.error = e
                if result.exit == 0 { result.exit = 125 }
            }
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
