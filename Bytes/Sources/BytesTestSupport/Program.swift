#if os(macOS)
    public import Darwin

    /// A running program, to read from, send signals to, and wait for. One thread, the caller's, reads what it writes.
    ///
    /// It's `posix_spawn`ed, so that descriptors other tests have open aren't inherited.
    public final class Program {
        public struct Failure: Error { public var call: String, code: Int32 }

        public struct Result: Sendable {
            public var output = "", errors = ""
            /// Negative for a signal; ``Program/hung`` for a program that had to be stopped.
            public var exitCode: Int32 = 0
        }

        /// More than any real one.
        public static let hung: Int32 = -999

        public let identifier: pid_t
        private var entries: [pollfd]
        private var pieces: [[UInt8]] = [[], []]
        private var isOver = false

        /// - Parameter environment: What it gets besides `PATH` and `TMPDIR`.
        public init(_ path: String, _ arguments: [String], environment: [String: String] = [:]) throws(Failure) {
            var output: [Int32] = [-1, -1], errors: [Int32] = [-1, -1]
            // Unsafe, all of this: C's calls. Safe: each is given what it takes, for as long as it lasts, and the texts are freed after the last call.
            guard unsafe pipe(&output) == 0, unsafe pipe(&errors) == 0 else { throw Failure(call: "pipe", code: errno) }
            var actions = unsafe posix_spawn_file_actions_t(bitPattern: 0), attributes = unsafe posix_spawnattr_t(bitPattern: 0)
            unsafe posix_spawn_file_actions_init(&actions)
            unsafe posix_spawnattr_init(&attributes)
            defer {
                unsafe posix_spawn_file_actions_destroy(&actions)
                unsafe posix_spawnattr_destroy(&attributes)
            }
            unsafe posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            unsafe posix_spawn_file_actions_adddup2(&actions, output[1], 1)
            unsafe posix_spawn_file_actions_adddup2(&actions, errors[1], 2)
            unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
            var signals = sigset_t()
            unsafe sigemptyset(&signals)
            unsafe posix_spawnattr_setsigmask(&attributes, &signals)
            unsafe sigfillset(&signals)
            unsafe posix_spawnattr_setsigdefault(&attributes, &signals)
            let environment = ["PATH": "/usr/bin:/bin", "TMPDIR": unsafe getenv("TMPDIR").map { unsafe String(cString: $0) } ?? "/tmp"].merging(environment) { $1 }
            var argumentPointers = unsafe ([path] + arguments).map { unsafe strdup($0) } + [nil]
            var environmentPointers = unsafe environment.map { unsafe strdup("\($0)=\($1)") } + [nil]
            defer { for unsafe pointer in unsafe argumentPointers + environmentPointers { unsafe free(pointer) } }
            var identifier: pid_t = 0
            let code = unsafe posix_spawn(&identifier, path, &actions, &attributes, &argumentPointers, &environmentPointers)
            close(output[1])
            close(errors[1])
            guard code == 0 else {
                close(output[0])
                close(errors[0])
                throw Failure(call: "posix_spawn", code: code)
            }
            self.identifier = identifier
            entries = [output[0], errors[0]].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        }

        /// Runs one to its end.
        public static func run(_ path: String, _ arguments: [String], environment: [String: String] = [:]) throws(Failure) -> Result {
            try Program(path, arguments, environment: environment).finish()
        }

        /// A package's own program, which is beside its test bundle (`….xctest/Contents/MacOS/…`).
        ///
        /// - Parameter image: The bundle's `#dsohandle`.
        public static func built(_ name: String, beside image: UnsafeRawPointer) -> String? {
            var info = unsafe Dl_info()
            // Unsafe: asks for the image at an address, and copies its path. Safe: the path is the loader's, and ends in a zero.
            guard unsafe dladdr(image, &info) != 0, let bundle = unsafe info.dli_fname else { return nil }
            let path = unsafe "/" + String(cString: bundle).split(separator: "/").dropLast(4).joined(separator: "/") + "/\(name)"
            return unsafe access(path, X_OK) == 0 ? path : nil
        }

        /// One that wasn't waited for is stopped.
        deinit { if !isOver { _ = stop() } }

        private func text(_ index: Int) -> String { String(decoding: pieces[index], as: UTF8.self) }

        /// Takes in more of what it writes.
        ///
        /// - Returns: `false` at the end of all, or when nothing has come for 20 seconds.
        private func read() -> Bool {
            // Unsafe: C's list of descriptors, and room to read into. Safe: both are given with their sizes.
            guard entries.contains(where: { $0.fd >= 0 }), unsafe poll(&entries, 2, 20000) > 0 else { return false }
            for index in 0..<2 where entries[index].fd >= 0 && entries[index].revents != 0 {
                let bytes = unsafe [UInt8](unsafeUninitializedCapacity: 64 << 10) { buffer, count in unsafe count = max(Darwin.read(entries[index].fd, buffer.baseAddress, 64 << 10), 0) }
                pieces[index] += bytes
                if bytes.isEmpty {
                    close(entries[index].fd)
                    entries[index].fd = -1
                }
            }
            return true
        }

        /// Reads until its output, or what it says of errors, has `text`, so many times.
        ///
        /// - Returns: Whether that came, within 20 seconds.
        public func wait(for text: String, count: Int = 1, inErrors: Bool = false) -> Bool {
            let start = ContinuousClock.now
            while self.text(inErrors ? 1 : 0).ranges(of: text).count < count { guard ContinuousClock.now - start < .seconds(20), read() else { return false } }
            return true
        }

        public func send(_ signal: Int32) { kill(identifier, signal) }

        /// Waits for its end.
        public func finish() -> Result {
            while read() {}
            // It has something open still, and says nothing: it hangs.
            if entries.contains(where: { $0.fd >= 0 }) { return stop() }
            return end()
        }

        private func stop() -> Result {
            kill(identifier, SIGKILL)
            for index in 0..<2 where entries[index].fd >= 0 {
                close(entries[index].fd)
                entries[index].fd = -1
            }
            var result = end()
            result.exitCode = Self.hung
            return result
        }

        private func end() -> Result {
            var state: Int32 = 0
            // Unsafe: C writes the state. Safe: it's of the type it takes.
            while unsafe waitpid(identifier, &state, 0) < 0, errno == EINTR {}
            isOver = true
            return Result(output: text(0), errors: text(1), exitCode: state & 0x7F == 0 ? state >> 8 & 0xFF : -(state & 0x7F))
        }
    }
#endif
