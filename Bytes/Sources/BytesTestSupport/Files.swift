public import Foundation
import Synchronization

/// A fresh temporary directory, for one test's files.
///
/// Remove it with ``remove()``, explicitly (`defer { directory.remove() }` on the line after), not in its owner's `deinit`: Swift
/// may end an object's life after its last use, before the files in it are used. (A suite that's a class can: the suite lives as
/// long as its test runs.) One that several tests read is a ``fixture(prefix:_:)``. `Tools/check` fails for what a test leaves.
public final class TemporaryDirectory: Sendable {
    /// The directory.
    public let url: URL

    /// Where directories are made: the one `EXPERIMENTS_TEST_DIRECTORY` names (an existing directory, on another disk
    /// say: the suites then run on it), or the user's temporary directory. (`TMPDIR` doesn't move that one on Darwin.)
    public static let root: URL = ProcessInfo.processInfo.environment["EXPERIMENTS_TEST_DIRECTORY"]
        .map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory

    /// Makes a directory in ``root``, or in `parent`.
    ///
    /// - Parameter prefix: The start of its name (a test target's, say); a UUID follows.
    /// - Parameter parent: The directory to make it in: ``root`` if `nil`.
    /// - Parameter indexed: Whether Spotlight may index it: by default it's named `….noindex`, so indexing what a
    ///   test writes doesn't load the machine.
    /// - Parameter resolvingSymbolicLinks: Whether ``url`` is the directory's real path, with every symbolic link
    ///   resolved: `/private/var/folders/…` rather than `/var/folders/…`, for tests comparing it with paths the file
    ///   system reports (`realpath`, `F_GETPATH`, an app's open panel).
    /// - Throws: What creating it throws.
    public init(prefix: String = "BytesTests", in parent: URL? = nil, indexed: Bool = false, resolvingSymbolicLinks: Bool = false) throws {
        let url = (parent ?? Self.root)
            .appending(path: "\(prefix)-\(UUID().uuidString)\(indexed ? "" : ".noindex")")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // Not `URL.resolvingSymlinksInPath()`: it takes `/private` off the paths it resolves, giving `/var/…` back.
        self.url = resolvingSymbolicLinks ? Self.realPath(url) : url
        // Under `LifetimeChecks`, the test's record keeps it (and checks it) until the test ends.
        Self.lifetimeRecord?.add(self)
    }

    /// `url`'s path with every symbolic link resolved, by `realpath(3)`; `url` itself if that fails.
    private static func realPath(_ url: URL) -> URL {
        // Unsafe: `realpath` with no buffer allocates the result, freed below. Safe: the path argument is a C string
        // valid for the call; the result is read once, as a C string, then freed.
        guard let resolved = unsafe realpath(url.path(percentEncoded: false), nil) else { return url }
        defer { unsafe free(resolved) }
        return URL(filePath: unsafe String(cString: resolved), directoryHint: .isDirectory)
    }

    /// `name` in the directory.
    ///
    /// - Parameter name: A path relative to the directory.
    /// - Returns: Its URL.
    public func path(_ name: String) -> URL { url.appending(path: name) }

    /// Removes the directory and everything in it, including locked files (`uchg`), read-only files and directories, and
    /// ones whose ACLs deny deleting (extracted archives have all of them): if removing fails, drops the flags and the ACLs
    /// and makes everything writable, then tries again.
    ///
    /// Under `BytesTesting`'s `LifetimeChecks` trait, anything this process still has open in the directory is
    /// reported first: a descriptor that outlived its use.
    public func remove() {
        if let record = Self.lifetimeRecord {
            record.check(self, when: "when the directory was removed")
            record.removed(self)
        }
        Self.removeTree(at: url)
    }

    /// The directories ``fixture(prefix:_:)`` made, removed when the process exits.
    private static let fixtures = Mutex<[TemporaryDirectory]>([])

    /// Makes something that several tests read and none changes (keys, a source tree, the archives made of it), in a directory of
    /// its own that's removed when the process exits. It initializes a `static let`, so it's made once:
    ///
    /// ```swift
    /// static let keys = TemporaryDirectory.fixture { try SigningKeys(in: $0) }
    /// ```
    ///
    /// The directory belongs to no test's lifetime record (`LifetimeChecks`): the test that happens to make it first would be held to
    /// account for the files other tests, running in parallel, have open in it.
    ///
    /// - Parameter prefix: The start of the directory's name.
    /// - Parameter body: Makes it, in the directory given.
    /// - Returns: What `body` returned or threw, or why there's no directory.
    public static func fixture<T>(prefix: String = "BytesTests", _ body: (TemporaryDirectory) throws -> T) -> Result<T, any Error> {
        $lifetimeRecord.withValue(nil) {
            Result {
                let directory = try TemporaryDirectory(prefix: prefix)
                let isFirst = fixtures.withLock { list in
                    list.append(directory)
                    return list.count == 1
                }
                if isFirst {
                    atexit { TemporaryDirectory.fixtures.withLock { list in list.forEach { $0.remove() } } }
                }
                return try body(directory)
            }
        }
    }

    /// Removes `url` and everything in it, as ``remove()`` does, for a directory that outlives one owner (a benchmark
    /// executable's output, removed before each row and at its end). Does nothing if there's no such directory.
    ///
    /// The flags, ACLs, and permissions change only after removing failed: walking a large tree for them takes seconds, and
    /// few trees need it.
    ///
    /// - Parameter url: The directory.
    public static func removeTree(at url: URL) {
        if (try? FileManager.default.removeItem(at: url)) != nil { return }
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return }
        _ = try? ExternalTool.run("/usr/bin/chflags", ["-R", "nouchg,nouappnd", path])
        // (Not `chmod -R -N`: it opens what it changes, and waits for ever at a named pipe.)
        _ = try? ExternalTool.run("/usr/bin/find", [path, "(", "-type", "f", "-o", "-type", "d", ")", "-exec", "/bin/chmod", "-N", "{}", "+"])
        // (All three: a folder its owner may not list, as a cancelled extraction can leave one, keeps what's in it.)
        _ = try? ExternalTool.run("/bin/chmod", ["-R", "u+rwx", path])
        // (Not `FileManager` again: it names what it removes by its whole path, which can be longer than `PATH_MAX` in a deep tree.)
        _ = try? ExternalTool.run("/bin/rm", ["-rf", path])
    }
}

/// Running a command-line tool (a reference implementation, `openssl`, `zip`, `aa`) from a test.
public enum ExternalTool {
    /// A tool that exited with a nonzero status.
    public struct Failure: Error, CustomStringConvertible {
        /// The command line and what it printed.
        public var description: String

        /// A failure described by `description`.
        ///
        /// - Parameter description: The command line and what it printed.
        public init(description: String) {
            self.description = description
        }
    }

    /// Where `name` is installed: Homebrew's prefix (`HOMEBREW_PREFIX`, else `/opt/homebrew`), then `/usr/local`,
    /// then the system's `/usr/bin`, `/bin`, `/usr/sbin`, and `/sbin`. So Homebrew's OpenSSL wins over the system's
    /// LibreSSL, and a newer `xz` or `zstd` over none. BytesTesting's `.tools(…)` skips a test when this finds nothing;
    /// for the system's own copy, ``systemTool(_:)`` and `.systemTools(…)`.
    ///
    /// ```swift
    /// let openssl = ExternalTool.locate("openssl")
    /// @Test(.enabled(if: openssl != nil)) func crossCheck() throws { … }
    /// ```
    ///
    /// - Parameter name: The tool's file name.
    /// - Returns: Its absolute path, or `nil` if it isn't in any of them.
    public static func locate(_ name: String) -> String? {
        let homebrew = ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"].flatMap { $0.isEmpty ? nil : $0 } ?? "/opt/homebrew"
        return ["\(homebrew)/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].lazy
            .map { "\($0)/\(name)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The system's own copy of `name` (`/usr/bin`, `/bin`, `/usr/sbin`, `/sbin`), never Homebrew's: for tests that
    /// compare with what the OS ships (`ditto`, `aa`, `bsdtar`, `unzip`), where a newer Homebrew tool would answer
    /// differently.
    ///
    /// - Parameter name: The tool's file name.
    /// - Returns: Its absolute path, or `nil` if the system has none.
    public static func systemTool(_ name: String) -> String? {
        ["/usr/bin", "/bin", "/usr/sbin", "/sbin"].lazy
            .map { "\($0)/\(name)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// For Apple's bsdtar, tar, cpio: no `._` entries. In a process macOS tracks for provenance (one started from a downloaded terminal), every
    /// file made has an extended attribute, and these tools would archive it as an entry of its own.
    public static let withoutMacMetadata = ["COPYFILE_DISABLE": "1"]

    /// Runs `executable` with `arguments` and waits for it.
    ///
    /// - Parameters:
    ///   - executable: The tool's absolute path.
    ///   - arguments: Its arguments.
    ///   - directory: The working directory, or `nil` for this process's.
    ///   - input: Bytes for its standard input, or `nil` for none (the null device).
    ///   - environment: Variables added to this process's.
    /// - Returns: Its standard output and standard error, interleaved, as UTF-8.
    /// - Throws: ``Failure`` (with that output) if it exits with a nonzero status; what launching it throws.
    @discardableResult
    public static func run(
        _ executable: String, _ arguments: [String], in directory: URL? = nil, input: [UInt8]? = nil, environment: [String: String] = [:]
    ) throws -> String {
        let pipe = Pipe()
        let process = try launch(executable, arguments, in: directory, input: input, environment: environment, output: pipe, errors: pipe)
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(description: "\(executable) \(arguments.joined(separator: " ")): \(output)")
        }
        return output
    }

    /// Runs `executable` with `arguments`, waits for it, and returns what it wrote to its standard output: for
    /// tools whose output is data (a reference encoder's stream, a key, a certificate).
    ///
    /// ```swift
    /// let compressed = try ExternalTool.output(xz, ["-9", "--stdout"], input: data)
    /// ```
    ///
    /// - Parameters:
    ///   - executable: The tool's absolute path.
    ///   - arguments: Its arguments.
    ///   - directory: The working directory, or `nil` for this process's.
    ///   - input: Bytes for its standard input, or `nil` for none (the null device).
    ///   - environment: Variables added to this process's.
    /// - Returns: Its standard output's bytes. Its standard error is kept only for a failure's description.
    /// - Throws: ``Failure`` (with its standard error) if it exits with a nonzero status; what launching it throws.
    public static func output(
        _ executable: String, _ arguments: [String], in directory: URL? = nil, input: [UInt8]? = nil, environment: [String: String] = [:]
    ) throws -> [UInt8] {
        let output = Pipe(), errors = Pipe()
        let process = try launch(executable, arguments, in: directory, input: input, environment: environment, output: output, errors: errors)
        // Both pipes read to the end before waiting, so neither fills and blocks the tool: standard error on another
        // thread, handed back through the semaphore's ordering.
        let errorText = ErrorText()
        let done = DispatchSemaphore(value: 0)
        let reader = errors.fileHandleForReading
        Thread.detachNewThread {
            errorText.set(String(decoding: reader.readDataToEndOfFile(), as: UTF8.self))
            done.signal()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        done.wait()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(description: "\(executable) \(arguments.joined(separator: " ")): \(errorText.get())")
        }
        return [UInt8](data)
    }

    /// Standard error's text, written by the reading thread before it signals and read after the wait.
    private final class ErrorText: Sendable {
        private let text = Mutex("")
        func set(_ value: String) { text.withLock { $0 = value } }
        func get() -> String { text.withLock { $0 } }
    }

    /// Starts `executable`, writing `input` (if any) to its standard input from another thread: a tool that writes as
    /// it reads would block on a full output pipe. With no input, its standard input is the null device.
    private static func launch(
        _ executable: String, _ arguments: [String], in directory: URL?, input: [UInt8]?, environment: [String: String], output: Pipe, errors: Pipe
    ) throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        if !environment.isEmpty { process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
        process.standardOutput = output
        process.standardError = errors
        let inputPipe = input.map { _ in Pipe() }
        // No input: the null device, so a tool that reads its standard input sees its end rather than waiting on the
        // test runner's.
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        try process.run()
        if let inputPipe, let input {
            let writer = inputPipe.fileHandleForWriting
            // A tool may exit without reading all of its input (a decoder stopping at damage): writing on then is
            // `EPIPE`, which by default raises `SIGPIPE` and ends the test process. Darwin turns that off for this
            // descriptor alone; elsewhere the signal is ignored (the process-wide setting servers set too).
            #if canImport(Darwin)
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            #else
            signal(SIGPIPE, SIG_IGN)
            #endif
            Thread.detachNewThread {
                // The throwing write: the closed pipe is an error to drop, not an exception.
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }
        return process
    }
}
