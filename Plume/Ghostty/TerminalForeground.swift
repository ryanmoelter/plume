import Darwin
import Foundation

/// What the program in front of a terminal looks like from its tty. Ghostty
/// has no API that says which screen is active.
nonisolated enum TerminalForeground {
    /// Whether `pid`, a tty's foreground process, is something other than the
    /// tab's own shell and reads keys itself, as every full-screen program
    /// does. So do a REPL and `ssh`, which draw on the normal screen.
    static func isRawProgram(pid: pid_t, tty: String) -> Bool {
        !isTabShell(pid) && isRaw(tty: tty)
    }

    static func isRaw(tty: String) -> Bool {
        let descriptor = open(tty, O_RDONLY | O_NOCTTY | O_NONBLOCK)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var settings = termios()
        guard tcgetattr(descriptor, &settings) == 0 else { return false }
        return settings.c_lflag & tcflag_t(ICANON) == 0
    }

    /// Ghostty starts a tab's shell under `login`, which leads the session. A
    /// program the shell `exec`s takes over that place, so its name counts too.
    static func isTabShell(_ pid: pid_t) -> Bool {
        let leader = getsid(pid)
        guard leader > 0, pid == leader || parent(of: pid) == leader else { return false }
        return executableName(of: pid).map { isShell(named: $0) } ?? false
    }

    private static let shellNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "nu", "dash", "ksh", "mksh", "csh", "tcsh", "elvish", "xonsh", "pwsh", "osh", "ysh",
    ]

    static func isShell(
        named name: String,
        loginShell: String? = ProcessInfo.processInfo.environment["SHELL"]
    ) -> Bool {
        shellNames.contains(name) || name == loginShell.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    static func executableName(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer)).lastPathComponent
    }

    static func parent(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&query, u_int(query.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}

/// Tells the title a command sets as it starts or ends from the ones a running
/// program keeps setting, each of which would cost a read of the screen.
nonisolated struct CommandBoundaries {
    private var program: pid_t?

    /// `program` is the foreground process, or nil when that is the tab's own
    /// shell. Only a program's first report counts.
    mutating func isBoundary(program: pid_t?) -> Bool {
        defer { self.program = program }
        return program == nil || program != self.program
    }
}
