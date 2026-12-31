import ArchiveCommandLine
import Bytes
import FileBytes
import NativeArchives
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// `cat --exec CMD`: `/bin/sh -c CMD` once per entry, the entry's bytes on its standard input (GNU tar's
// `--to-command`). Here, not in a shared package: the only processes the libraries' clients start are this tool's per-entry
// command and its download (KeyDownload.swift). (The tests' `ExternalTool` waits for its output, this streams into the child.)

/// One run of the command for one entry: started with the entry's details in its environment, given its bytes, waited
/// for.
struct EntryCommand {
    let pid: pid_t
    /// The write end of the child's standard input, or -1 once closed.
    private var input: Int32
    /// Whether the child stopped reading (`EPIPE`): the rest of the entry isn't written, which isn't an error.
    private var inputClosedByChild = false

    /// Starts `/bin/sh -c command` with `environment` added to this process's.
    ///
    /// The child gets the default actions of `SIGPIPE`, `SIGINT`, and `SIGTERM` back and no blocked signals (unwrap
    /// ignores them, and an ignored signal is inherited across `execve`: a child's own `| head` would get errors instead
    /// of ending quietly, and ``stop()`` would be ignored), and only
    /// descriptors 0–2 (the archive's open files aren't leaked to it). It leads a process group of its own, so that
    /// ``stop()`` reaches what the shell runs too (a shell holds `SIGTERM` until its foreground command ends); unwrap
    /// ends it on Ctrl-C, whose cancellation ends the read.
    /// `environment`'s values are bytes (an entry's name needn't be UTF-8).
    init(_ command: String, environment: [(name: String, value: [UInt8])]) throws(EntryCommandError) {
        var pipeEnds: [Int32] = [-1, -1]
        // Unsafe: two descriptors written into the array's storage.
        guard unsafe pipe(&pipeEnds) == 0 else { throw EntryCommandError(message: "can't make a pipe: \(Self.errorText(errno))") }
        // Writes return `EPIPE` instead of raising the signal, whatever the process's disposition.
        #if canImport(Darwin)
        _ = fcntl(pipeEnds[1], F_SETNOSIGPIPE, 1)
        #endif // (Linux has no such flag: `unwrap` ignores the signal.)
        for end in pipeEnds {
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
        }

        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif
        // Unsafe: the spawn objects, initialized here and destroyed below.
        unsafe posix_spawn_file_actions_init(&actions)
        unsafe posix_spawnattr_init(&attributes)
        defer {
            unsafe posix_spawn_file_actions_destroy(&actions)
            unsafe posix_spawnattr_destroy(&attributes)
        }
        unsafe posix_spawn_file_actions_adddup2(&actions, pipeEnds[0], STDIN_FILENO)
        #if canImport(Darwin)
        unsafe posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO)
        unsafe posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO)
        let onlyThese = POSIX_SPAWN_CLOEXEC_DEFAULT
        #else
        let onlyThese: Int32 = 0 // The archive's files are opened with `O_CLOEXEC`, as Disk opens every file.
        #endif
        var defaults = sigset_t()
        unsafe sigemptyset(&defaults)
        // Ignored here and inherited across `execve`: `SIGPIPE` (unwrap sees `EPIPE`), `SIGINT` and `SIGTERM` (routed to
        // cancellation), so a child would ignore its own pipe's end and ``stop()``.
        for signalNumber in [SIGPIPE, SIGINT, SIGTERM] {
            unsafe sigaddset(&defaults, signalNumber)
        }
        unsafe posix_spawnattr_setsigdefault(&attributes, &defaults)
        var unblocked = sigset_t()
        unsafe sigemptyset(&unblocked)
        unsafe posix_spawnattr_setsigmask(&attributes, &unblocked)
        unsafe posix_spawnattr_setpgroup(&attributes, 0)
        unsafe posix_spawnattr_setflags(&attributes, Int16(Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_SETSIGMASK) | onlyThese | Int32(POSIX_SPAWN_SETPGROUP)))

        let added = Set(environment.map { Array($0.name.utf8) })
        var environmentLines = Self.inheritedEnvironment().filter { !added.contains(Array($0.prefix { $0 != UInt8(ascii: "=") })) }
        environmentLines += environment.map { Array("\($0.name)=".utf8) + $0.value }
        let arguments = ["/bin/sh", "-c", command].map { Array($0.utf8) }
        var pid: pid_t = 0
        // Unsafe: C string arrays that live for the call, `nil`-terminated.
        let result = unsafe Self.withCStrings(arguments) { argv in
            unsafe Self.withCStrings(environmentLines) { envp in
                unsafe posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv, envp)
            }
        }
        close(pipeEnds[0])
        guard result == 0 else {
            close(pipeEnds[1])
            throw EntryCommandError(message: "can't start /bin/sh: \(Self.errorText(result))")
        }
        self.pid = pid
        input = pipeEnds[1]
    }

    /// Gives `bytes` to the child; after it stops reading, the rest is dropped.
    mutating func write(_ bytes: RawSpan) throws(EntryCommandError) {
        guard input >= 0, !inputClosedByChild else { return }
        let errorNumber = FileIO.writeAll(input, bytes)
        if errorNumber == EPIPE {
            inputClosedByChild = true
        } else if errorNumber != 0 {
            throw EntryCommandError(message: "writing to the command: \(Self.errorText(errorNumber))")
        }
    }

    /// Ends the child (`SIGTERM`: a read that failed, a check that failed while it was being given the entry, a write
    /// that failed) and waits for it, so no child outlives unwrap or takes a cut-off entry as whole.
    mutating func stop() {
        // The group, before its input closes: what reads it mustn't see an end first.
        kill(-pid, SIGTERM)
        _ = finish()
    }

    /// Closes the child's input and waits for it.
    ///
    /// - Returns: Its exit status, or 128 plus the signal that ended it.
    mutating func finish() -> Int32 {
        if input >= 0 {
            close(input)
            input = -1
        }
        var status: Int32 = 0
        // Unsafe: the status written by `waitpid`.
        while unsafe waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let signal = status & 0x7F
        return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
    }

    /// Whether standard output's reader went away (a pipe or socket whose other end closed: `POLLHUP`).
    static var outputIsBroken: Bool {
        var descriptor = pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0)
        // Unsafe: one `pollfd`, written by `poll` within the call.
        guard unsafe poll(&descriptor, 1, 0) > 0 else { return false }
        return descriptor.revents & Int16(POLLHUP | POLLERR) != 0
    }

    /// This process's environment, a `NAME=value` each, as it is: values needn't be UTF-8.
    static func inheritedEnvironment() -> [[UInt8]] {
        var lines: [[UInt8]] = []
        // Unsafe: the C library's array of C strings, `nil` at its end. Safe: nothing here changes the environment.
        var next = unsafe environ
        while let line = unsafe next.pointee {
            unsafe lines.append([UInt8](UnsafeRawBufferPointer(start: line, count: strlen(line))))
            unsafe next += 1
        }
        return lines
    }

    static func withCStrings<R>(_ strings: [[UInt8]], _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
        // Unsafe: NUL-terminated copies, freed after `body`, which only reads them.
        var pointers: [UnsafeMutablePointer<CChar>?] = unsafe strings.map { bytes in
            let copy = UnsafeMutablePointer<CChar>.allocate(capacity: bytes.count + 1)
            for (index, byte) in bytes.enumerated() {
                unsafe copy[index] = CChar(bitPattern: byte)
            }
            unsafe copy[bytes.count] = 0
            return unsafe copy
        }
        unsafe pointers.append(nil)
        defer {
            for unsafe pointer in unsafe pointers {
                unsafe pointer?.deallocate()
            }
        }
        return unsafe body(pointers)
    }

    static func errorText(_ errorNumber: Int32) -> String {
        // Unsafe: `strerror`'s static message, copied at once.
        unsafe String(cString: strerror(errorNumber))
    }
}

struct EntryCommandError: Error {
    var message: String
}

/// What `cat` does with an entry's bytes: standard output, or each entry's own run of `--exec`'s command.
enum EntryDestination {
    case standardOutput
    case command(String, archive: String)
}
