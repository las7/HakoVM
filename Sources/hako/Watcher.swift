import ArgumentParser
import Darwin
import Foundation
import HakoCore

/// Finishes the share clean-up of a hako process that ends without doing it:
/// killed, crashed, or ended by its own watchdog. A process that registers
/// writable shares starts one watcher. It waits for that process to exit, gives
/// Virtualization.framework a moment to take the VM down, and runs
/// `ShareRegistry.reap`. When the process stopped its sandboxes itself, there is
/// nothing left to do.
enum ShareWatcher {
    private static let started = NSLockBox(false)

    static func ensureStarted() {
        let first = started.withLock { s -> Bool in
            if s { return false }
            s = true
            return true
        }
        guard first, let start = ShareRegistry.processStart(getpid()) else { return }
        // The watcher is started through a short-lived middle process, so that it is
        // not a child of the process it watches: whatever kills that process's tree
        // (a tool timeout, say) does not find it.
        // Reaped off the boot path; it exits as soon as the watcher is started.
        if let middle = spawn(["_watch-shares", "--detach", String(getpid()), String(start)]) {
            DispatchQueue.global().async {
                var status: Int32 = 0
                while waitpid(middle, &status, 0) < 0 && errno == EINTR {}
            }
        }
    }

    /// Starts `hako <args>` in its own session, with /dev/null for standard input
    /// and output and no other inherited descriptors: it must not hold open a pipe
    /// that a caller waits on.
    @discardableResult
    static func spawn(_ args: [String]) -> pid_t? {
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [0, 1, 2] { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, exe, &actions, &attr, &argv, environ) == 0 ? pid : nil
    }
}

struct WatchShares: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "_watch-shares", shouldDisplay: false)
    @Flag var detach = false
    @Argument var pid: Int32
    @Argument var start: UInt64

    func run() throws {
        if detach {
            ShareWatcher.spawn(["_watch-shares", String(pid), String(start)])
            return
        }
        if ShareRegistry.processStart(pid) == start {
            let kq = kqueue()
            var ev = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                            fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
            if kevent(kq, &ev, 1, nil, 0, nil) == 0 {          // fails with ESRCH when it is already gone
                var out = kevent()
                while kevent(kq, nil, 0, &out, 1, nil) < 0 && errno == EINTR {}
            }
            close(kq)
        }
        sleep(2)
        ShareRegistry.reap(dir: Env.sharesDir.path, quarantine: Env.quarantineDir.path)
    }
}
