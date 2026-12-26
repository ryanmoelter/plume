import Darwin
import Foundation

/// What the program in front of a terminal looks like from its tty. Ghostty
/// has no API that says which screen is active.
nonisolated enum TerminalForeground {
    /// The program using the terminal, or nil when that is the tab's own shell.
    /// `foreground` leads the tty's foreground process group.
    ///
    /// zsh and bash run `$(…)` in their own group, so the shell still leads it
    /// while a picker has the screen. A prompt helper can share the group too,
    /// but doesn't read the terminal.
    static func program(inFront foreground: pid_t) -> pid_t? {
        guard isTabShell(foreground) else { return foreground }
        return members(ofGroup: getpgid(foreground)).first { pid in
            pid != foreground && readsTerminal(pid) && executableName(of: pid).map { !isShell(named: $0) } ?? false
        }
    }

    /// Whether the tty hands keys straight to a program, as every full-screen
    /// one asks. So do a REPL and `ssh`, which draw on the normal screen.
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

    private static func members(ofGroup group: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return pids.prefix(max(0, Int(bytes)) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    /// Standard output and error don't count: a helper inherits them open for
    /// reading as well.
    private static func readsTerminal(_ pid: pid_t) -> Bool {
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * MemoryLayout<proc_fdinfo>.stride))
        return files.prefix(max(0, Int(bytes)) / MemoryLayout<proc_fdinfo>.stride).contains { file in
            guard file.proc_fdtype == UInt32(PROX_FDTYPE_VNODE), file.proc_fd != STDOUT_FILENO, file.proc_fd != STDERR_FILENO
            else { return false }
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
                  info.pfi.fi_openflags & UInt32(FREAD) != 0
            else { return false }
            return withUnsafeBytes(of: info.pvip.vip_path) { $0.starts(with: Array("/dev/tty".utf8)) }
        }
    }

    /// Names as `proc_pidpath` gives them. A shell written in Python, such as
    /// xonsh, can't be listed: it runs as `python`.
    private static let shellNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "nu", "dash", "ksh", "mksh", "csh", "tcsh", "elvish", "pwsh",
    ]

    static func isShell(
        named name: String,
        loginShell: String? = ProcessInfo.processInfo.environment["SHELL"]
    ) -> Bool {
        shellNames.contains(name) || name == loginShell.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().lastPathComponent }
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
