#if os(macOS)
    public import Darwin

    /// A running program, to read from, send signals to, and wait for. One thread, the caller's, reads what it writes.
    ///
    /// It's `posix_spawn`ed, so that descriptors other tests have open aren't inherited.
    public final class Program {
        public struct Failure: Error { public var call: String, code: Int32 }

        public struct Result: Sendable {
            public var outputBytes: [UInt8] = [], errorBytes: [UInt8] = []
            /// Negative for a signal; ``Program/hung`` for a program that had to be stopped.
            public var exitCode: Int32 = 0

            public var output: String { String(decoding: outputBytes, as: UTF8.self) }
            public var errors: String { String(decoding: errorBytes, as: UTF8.self) }
        }

        /// More than any real one.
        public static let hung: Int32 = -999

        public let identifier: pid_t
        /// Its output, its errors, and its input; -1 for one that's closed.
        private var entries: [pollfd]
        private var pieces: [[UInt8]] = [[], []]
        private var input: ArraySlice<UInt8>
        private let timeout: Int32
        private var isOver = false

        /// - Parameters:
        ///   - environment: What it gets besides `PATH` and `TMPDIR`.
        ///   - isWholeEnvironment: Whether it gets that alone.
        ///   - input: What it reads, written as this reads what it writes; `nil` for `/dev/null`.
        ///   - directory: Where it runs; `nil` for where this does.
        ///   - timeout: How long it may go without a byte in or out before it hangs.
        public init(
            _ path: String, _ arguments: [String], environment: [String: String] = [:], isWholeEnvironment: Bool = false, input: [UInt8]? = nil, directory: String? = nil,
            timeout: Duration = .seconds(20)
        ) throws(Failure) {
            var output: [Int32] = [-1, -1], errors: [Int32] = [-1, -1], standardInput: [Int32] = [-1, -1]
            // Unsafe, all of this: C's calls. Safe: each is given what it takes, for as long as it lasts, and the texts are freed after the last call.
            guard unsafe pipe(&output) == 0, unsafe pipe(&errors) == 0, unsafe input == nil || pipe(&standardInput) == 0 else { throw Failure(call: "pipe", code: errno) }
            var actions = unsafe posix_spawn_file_actions_t(bitPattern: 0), attributes = unsafe posix_spawnattr_t(bitPattern: 0)
            unsafe posix_spawn_file_actions_init(&actions)
            unsafe posix_spawnattr_init(&attributes)
            defer {
                unsafe posix_spawn_file_actions_destroy(&actions)
                unsafe posix_spawnattr_destroy(&attributes)
            }
            if input == nil {
                unsafe posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            } else {
                unsafe posix_spawn_file_actions_adddup2(&actions, standardInput[0], 0)
            }
            unsafe posix_spawn_file_actions_adddup2(&actions, output[1], 1)
            unsafe posix_spawn_file_actions_adddup2(&actions, errors[1], 2)
            if let directory { unsafe posix_spawn_file_actions_addchdir(&actions, directory) }
            unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
            var signals = sigset_t()
            unsafe sigemptyset(&signals)
            unsafe posix_spawnattr_setsigmask(&attributes, &signals)
            unsafe sigfillset(&signals)
            unsafe posix_spawnattr_setsigdefault(&attributes, &signals)
            var defaults: [String: String] = [:]
            if !isWholeEnvironment { defaults = ["PATH": "/usr/bin:/bin", "TMPDIR": unsafe getenv("TMPDIR").map { unsafe String(cString: $0) } ?? "/tmp"] }
            let environment = defaults.merging(environment) { $1 }
            var argumentPointers = unsafe ([path] + arguments).map { unsafe strdup($0) } + [nil]
            var environmentPointers = unsafe environment.map { unsafe strdup("\($0)=\($1)") } + [nil]
            defer { for unsafe pointer in unsafe argumentPointers + environmentPointers { unsafe free(pointer) } }
            var identifier: pid_t = 0
            let code = unsafe posix_spawn(&identifier, path, &actions, &attributes, &argumentPointers, &environmentPointers)
            for descriptor in [output[1], errors[1], standardInput[0]] where descriptor >= 0 { close(descriptor) }
            guard code == 0 else {
                for descriptor in [output[0], errors[0], standardInput[1]] where descriptor >= 0 { close(descriptor) }
                throw Failure(call: "posix_spawn", code: code)
            }
            if input != nil {
                _ = fcntl(standardInput[1], F_SETFL, O_NONBLOCK)
                _ = fcntl(standardInput[1], F_SETNOSIGPIPE, 1)
            }
            self.identifier = identifier
            self.input = (input ?? [])[...]
            self.timeout = Int32(clamping: Int(timeout / .milliseconds(1)))
            entries = [output[0], errors[0]].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) } + [pollfd(fd: standardInput[1], events: Int16(POLLOUT), revents: 0)]
        }

        /// Runs one to its end. (The parameters are those of a program that's started.)
        public static func run(
            _ path: String, _ arguments: [String], environment: [String: String] = [:], isWholeEnvironment: Bool = false, input: [UInt8]? = nil, directory: String? = nil,
            timeout: Duration = .seconds(20)
        ) throws(Failure) -> Result {
            try Program(path, arguments, environment: environment, isWholeEnvironment: isWholeEnvironment, input: input, directory: directory, timeout: timeout).finish()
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

        /// Whether there may be more to read.
        private var isOpen: Bool { entries[0].fd >= 0 || entries[1].fd >= 0 }

        private func closeEntry(_ index: Int) {
            guard entries[index].fd >= 0 else { return }
            close(entries[index].fd)
            entries[index].fd = -1
        }

        /// Takes in more of what it writes, and gives it more of its input.
        ///
        /// - Returns: `false` at the end of all, or when nothing has come or gone for as long as it may take.
        private func read() -> Bool {
            // Unsafe: C's list of descriptors, bytes to write, and room to read into. Safe: all are given with their sizes.
            guard isOpen else { return false }
            var count: Int32
            repeat { count = unsafe poll(&entries, 3, timeout) } while count < 0 && errno == EINTR
            guard count > 0 else { return false }
            if entries[2].fd >= 0, entries[2].revents != 0 {
                let count = input.withUnsafeBytes { unsafe write(entries[2].fd, $0.baseAddress, $0.count) }
                if count > 0 { input = input.dropFirst(count) }
                // (Who has stopped reading has had enough.)
                if input.isEmpty || count < 0 && errno != EAGAIN { closeEntry(2) }
            }
            for index in 0..<2 where entries[index].fd >= 0 && entries[index].revents != 0 {
                let bytes = unsafe [UInt8](unsafeUninitializedCapacity: 64 << 10) { buffer, count in unsafe count = max(Darwin.read(entries[index].fd, buffer.baseAddress, 64 << 10), 0) }
                pieces[index] += bytes
                if bytes.isEmpty { closeEntry(index) }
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
            if isOpen { return stop() }
            return end()
        }

        private func stop() -> Result {
            kill(identifier, SIGKILL)
            for index in 0..<2 { closeEntry(index) }
            var result = end()
            result.exitCode = Self.hung
            return result
        }

        private func end() -> Result {
            closeEntry(2)
            var state: Int32 = 0
            // Unsafe: C writes the state. Safe: it's of the type it takes.
            while unsafe waitpid(identifier, &state, 0) < 0, errno == EINTR {}
            isOver = true
            return Result(outputBytes: pieces[0], errorBytes: pieces[1], exitCode: state & 0x7F == 0 ? state >> 8 & 0xFF : -(state & 0x7F))
        }
    }
#endif
