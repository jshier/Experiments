import ArgumentParser
import BytesAsync
import Dispatch
import FileBytes
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `--fetch-wkms-key`'s download, by the system's own `curl`: the one thing this tool asks of the network, for which `URLSession` had every launch load
/// Foundation, and an HTTP client of our own would double the program.
package enum KeyDownload {
    /// The most bytes taken: a PEM key is a few hundred.
    package static let limit = 64 << 10

    /// `curl`'s arguments. The address is the archive's, a stranger's: HTTPS only, through redirects too, no reading of brackets in it, and no way for it to
    /// be taken for an option.
    package static func arguments(for address: String) -> [String] {
        [
            // First, or `~/.curlrc` is read.
            "--disable", "--silent", "--show-error", "--fail", "--globoff", "--location", "--proto", "=https", "--max-time", "30", "--max-filesize", "\(limit)",
            "--url", address,
        ]
    }

    /// Whether this is fetched at all, and shown: an HTTPS URL as it's to be written, in ASCII without spaces and controls (which a terminal would obey), and not
    /// endless.
    private static func isAllowed(_ address: String) -> Bool {
        address.lowercased().hasPrefix("https://") && address.utf8.count <= 2_048 && address.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    /// The small text file at `address`.
    ///
    /// - Parameter program: What downloads it (tests have their own).
    package static func text(at address: String, program: String = "/usr/bin/curl") async throws -> String {
        guard isAllowed(address) else { throw ValidationError("The archive's key URL is missing or not HTTPS.") }
        // An ignored `SIGCHLD`, inherited from the parent, would have the system take the child's status before it's asked for.
        signal(SIGCHLD, SIG_DFL)
        let child = Child()
        let result = await withTaskCancellationHandler {
            await perform(on: .global(qos: .userInitiated)) { run(program, arguments(for: address), child) }
        } onCancel: {
            child.stop()
        }
        try Task.checkCancellation()
        switch result {
        case let .success(bytes):
            guard !bytes.isEmpty, let text = String(validating: bytes, as: UTF8.self) else { throw ValidationError("\(address): not a key") }
            return text
        case let .failure(failure):
            // (What went wrong with the transfer, `curl` has said itself.)
            throw ValidationError("\(address): \(failure.message)")
        }
    }

    /// The process: its identifier once it runs, -1 once it's been waited for or is not to begin.
    private final class Child: Sendable {
        let identifier = Mutex<pid_t>(0)

        /// Ends it, or keeps it from beginning. By `SIGKILL`: it inherits that this tool ignores the others.
        func stop() {
            identifier.withLock { identifier in
                if identifier > 0 { kill(identifier, SIGKILL) } else { identifier = -1 }
            }
        }
    }

    /// Runs `program` to its end: what it wrote to standard output.
    private static func run(_ program: String, _ arguments: [String], _ child: Child) -> Result<[UInt8], EntryCommandError> {
        var ends: [Int32] = [-1, -1]
        // Unsafe: two descriptors written into the array's storage.
        guard unsafe pipe(&ends) == 0 else { return .failure(EntryCommandError(message: "can't make a pipe: \(EntryCommand.errorText(errno))")) }
        defer { close(ends[0]) }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }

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
        unsafe posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        unsafe posix_spawn_file_actions_adddup2(&actions, ends[1], STDOUT_FILENO)
        #if canImport(Darwin)
        // Only these three: another download's pipe, made and not marked yet, would stay open for as long as this one runs.
        unsafe posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO)
        unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        #endif

        let (pid, started) = child.identifier.withLock { identifier -> (pid_t, Int32) in
            guard identifier == 0 else { return (-1, ECANCELED) }
            // Unsafe: C string arrays that live for the call, `nil`-terminated, and the C library's environment.
            let started = unsafe EntryCommand.withCStrings(([program] + arguments).map { Array($0.utf8) }) { argv in
                unsafe posix_spawn(&identifier, program, &actions, &attributes, argv, environ)
            }
            return (identifier, started)
        }
        close(ends[1])
        guard started == 0 else { return .failure(EntryCommandError(message: "can't start \(program): \(EntryCommand.errorText(started))")) }

        var bytes: [UInt8] = []
        var failure: FileError?
        do throws(FileError) { try FileIO.readAll(ends[0], limit: limit, into: &bytes) } catch { failure = error }
        // (More than a key has: whoever sends it needn't go on.)
        if failure != nil { child.stop() }
        var status: Int32 = 0
        // Unsafe: the status written by `waitid` and `waitpid`. First without the lock and without taking it, so that a cancellation can end the process; then with
        // the lock, so that nobody signals one that's gone.
        var information = unsafe siginfo_t()
        while unsafe waitid(P_PID, id_t(pid), &information, WEXITED | WNOWAIT) < 0, errno == EINTR {}
        let waited = child.identifier.withLock { identifier in
            var waited: pid_t
            repeat { waited = unsafe waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
            identifier = -1
            return waited
        }
        if let failure { return .failure(EntryCommandError(message: failure == .limitExceeded ? "too large for a key" : EntryCommand.errorText(failure.errorNumber))) }
        // (A status that nobody told isn't success.)
        guard waited == pid, status == 0 else { return .failure(EntryCommandError(message: "can't be downloaded")) }
        return .success(bytes)
    }
}
