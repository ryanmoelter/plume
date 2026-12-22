import Darwin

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

    /// Ghostty starts a tab's shell under `login`, which leads the session.
    static func isTabShell(_ pid: pid_t) -> Bool {
        let leader = getsid(pid)
        return leader > 0 && (pid == leader || parent(of: pid) == leader)
    }

    static func parent(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&query, u_int(query.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}
