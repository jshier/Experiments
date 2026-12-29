import ArchiveCommandLine
import Bytes
import BytesAsync
import BytesTesting
import BytesTestSupport
import Disk
import FileBytes
import Foundation
import NativeArchives
import Synchronization
import Testing

/// Archives read side by side (`unwrap test A B C…`): how many at once (``ReadingAdmission``), and what they print in the command
/// line's order (``OrderedOutput``).
@Suite struct ReadingAdmissionTests {
    static func options(cores: Int, memory: Int = 64 << 30, decoders: Int? = nil) -> ArchiveOptions {
        var options = ArchiveOptions(resources: SystemResources(coreLevels: [.init(.performance, count: cores)], memory: memory))
        options.decoders = decoders
        return options
    }

    /// One share, and another for every 16 MiB; all of them for a large archive and for one of a set's files.
    @Test func sharesGoByTheSizeOnDisk() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let admission = ReadingAdmission(options: Self.options(cores: 8))
        #expect(admission.shares == 8)
        func share(_ name: String, _ size: Int) throws -> Int {
            let url = directory.url.appending(path: name)
            try Data().write(to: url)
            // A hole: nothing written.
            #expect(truncate(url.path(percentEncoded: false), off_t(size)) == 0)
            return admission.share(of: FilePath(url.path(percentEncoded: false)))
        }
        #expect(try share("empty.zip", 0) == 1)
        #expect(try share("small.zip", (16 << 20) - 1) == 1)
        #expect(try share("middle.zip", 40 << 20) == 3)
        #expect(try share("large.zip", 1 << 30) == 8)
        // A `.rar` is a volume by its name only when numbered; by itself, any other is a whole archive.
        #expect(try share("small.rar", 10) == 1)
        #expect(try share("SMALL2.RAR", 10) == 1)
        #expect(try share("old.r00", 10) == 8)
        #expect(try share("old.rar", 10) == 8)
        #expect(try share("set.part1.rar", 10) == 8)
        #expect(try share("numbered.7z.001", 10) == 8)
        // Every other format's name, by itself.
        for name in ["a.7z", "a.cab", "a.sit", "a.sitx", "a.cpt", "a.lzh", "a.hqx", "a.bin", "a.tar.gz", "a.tar", "a.xar", "a.pkg", "a.aea", "a.exe", "a.dat", "a.1"] {
            #expect(try share(name, 10) == 1, "\(name)")
        }
        #expect(try share("split.z01", 10) == 8)
        #expect(try share("split.zip", 10) == 8)
        #expect(admission.share(of: FilePath("/nonexistent/a.zip")) == 1)
        // `--decoders`, but never more than the cores.
        #expect(ReadingAdmission(options: Self.options(cores: 8, decoders: 3)).shares == 3)
        #expect(ReadingAdmission(options: Self.options(cores: 8, decoders: 1)).shares == 1)
        #expect(ReadingAdmission(options: Self.options(cores: 8, decoders: 4_096)).shares == 8)
    }

    /// A large archive waits for the small ones before it, and those after it wait for it.
    @Test(.ownThreads(timeLimit: .minutes(1))) func aLargeArchiveIsReadAlone() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let large = directory.url.appending(path: "large.zip").path(percentEncoded: false)
        try Data().write(to: URL(filePath: large))
        #expect(truncate(large, 1 << 30) == 0)
        let admission = ReadingAdmission(options: Self.options(cores: 4))
        let paths = ["a", "b", "c", large, "d", "e", large, "f"].map { FilePath($0) }
        let running = Mutex((all: 0, large: 0)), order = Mutex<[Int]>([])
        await withTaskGroup(of: Void.self) { group in
            for (index, path) in paths.enumerated() {
                let shares = await admission.admit(path), isLarge = path.string == large
                #expect(shares == (isLarge ? 4 : 1))
                order.withLock { $0.append(index) }
                running.withLock {
                    $0.all += 1
                    $0.large += isLarge ? 1 : 0
                    #expect($0.large == 0 || $0.all == 1, "archive \(index) beside a large one")
                }
                group.addTask {
                    for _ in 0..<20 {
                        await Task.yield()
                    }
                    running.withLock {
                        $0.all -= 1
                        $0.large -= isLarge ? 1 : 0
                    }
                    admission.release(shares)
                }
            }
        }
        #expect(order.withLock { $0 } == Array(paths.indices))
    }

    /// A machine of 1 GiB takes two ZIPs at once, whatever its cores: 256 MiB each, within half of it.
    @Test(.ownThreads(timeLimit: .minutes(1))) func memoryLimitsHowManyAreRead() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let url = directory.url.appending(path: "a.tar")
        try UnwrapExecutable.manyEntryTar(count: 1).write(to: url)
        let archive = try Archive.open(FilePath(url.path(percentEncoded: false)))
        defer { archive.close() }
        let admission = ReadingAdmission(options: Self.options(cores: 16, memory: 1 << 30))
        // The first to enter stays until a second does: there's room for two. A third would be seen.
        let counts = Watched((inside: 0, entered: 0)), most = Mutex(0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await admission.withMemory(for: archive) { () async throws(ArchiveError) in
                        let inside = counts.update {
                            $0.inside += 1
                            $0.entered += 1
                            return $0.inside
                        }
                        most.withLock { $0 = max($0, inside) }
                        await counts.until { $0.entered >= 2 }
                        await Task.yield()
                        counts.update { $0.inside -= 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(most.withLock { $0 } == 2)
    }

    // MARK: Output

    /// What a test's parts wrote, in order: `!` before what went to standard error.
    final class Written: Sendable {
        let text = Mutex<[String]>([])

        func output(_ count: Int) -> OrderedOutput {
            OrderedOutput(count: count) { [self] bytes, toError in
                let line = (toError ? "!" : "") + String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
                text.withLock { $0.append(line) }
            }
        }

        var lines: [String] { text.withLock { $0 } }
    }

    /// The first writes at once; those behind it once it has ended, each part's two outputs in the order they came.
    @Test func partsAreWrittenInTheirOrder() {
        let written = Written(), output = written.output(4)
        func print(_ part: Int, _ line: String, toError: Bool = false) {
            Console.$place.withValue(output.place(part)) { toError ? Console.error(line) : Console.out(line) }
        }
        print(2, "2a", toError: true)
        print(2, "2b")
        print(2, "2c", toError: true)
        output.place(2).end()
        print(1, "1a")
        print(0, "0a")
        #expect(written.lines == ["0a"])
        print(0, "0b", toError: true)
        output.place(0).end()
        // Part 1 goes on, directly; part 2 still waits.
        #expect(written.lines == ["0a", "!0b", "1a"])
        print(1, "1b")
        print(3, "3a")
        #expect(written.lines == ["0a", "!0b", "1a", "1b"])
        // An interrupted part's notes aren't written.
        output.place(3).discard()
        output.place(3).end()
        output.place(1).end()
        #expect(written.lines == ["0a", "!0b", "1a", "1b", "!2a", "2b", "!2c"])
    }

    /// A part's turn (to ask for a password) comes once all before it are written, and its children print where it does.
    @Test(.ownThreads(timeLimit: .minutes(1))) func aTurnComesAfterWhatsBeforeIt() async {
        let written = Written(), output = written.output(8)
        await withTaskGroup(of: Void.self) { group in
            for index in (0..<8).reversed() {
                group.addTask {
                    await Console.$place.withValue(output.place(index)) {
                        defer { output.place(index).end() }
                        Console.out("\(index) opened")
                        guard index % 2 == 1 else { return await Task.yield() }
                        await Console.place?.waitForTurn()
                        let before = written.lines
                        #expect(before == (0...index).flatMap { $0 % 2 == 1 && $0 < index ? ["\($0) opened", "!\($0) asked"] : ["\($0) opened"] })
                        async let child: Void = Console.error("\(index) asked")
                        await child
                    }
                }
            }
        }
        #expect(written.lines.count == 12)
    }

    // MARK: The tool

    /// Whatever ends first, `test` prints what it prints one archive at a time, in the same order on both outputs together, with
    /// the same status: a slow archive first, then damaged, missing, and unknown ones, notes, and one that takes the machine.
    @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("zip") != nil, "needs unwrap and zip"), .timeLimit(.minutes(2)))
    func printsAsInTurn() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (good, bad) = try UnwrapExecutable.goodAndDamagedZips(in: directory.url)
        try Data(count: 48 << 20).write(to: directory.url.appending(path: "zeros"))
        _ = try ExternalTool.run(#require(ExternalTool.systemTool("zip")), ["-q", "-X", "slow.zip", "zeros"], in: directory.url)
        try Data("no archive".utf8).write(to: directory.url.appending(path: "unknown.bin"))
        // Large on disk (a hole), and no archive: it's read alone.
        let hole = directory.url.appending(path: "hole.bin").path(percentEncoded: false)
        try Data().write(to: URL(filePath: hole))
        #expect(truncate(hole, 4 << 30) == 0)
        let slow = directory.url.appending(path: "slow.zip").path(percentEncoded: false)
        let copies = try (0..<20).map { index in
            let copy = directory.url.appending(path: "copy-\(index).zip")
            try FileManager.default.copyItem(at: URL(filePath: index % 3 == 0 ? bad : good), to: copy)
            return copy.path(percentEncoded: false)
        }
        let archives = [slow, bad, directory.url.appending(path: "missing.zip").path(percentEncoded: false), good]
            + [directory.url.appending(path: "unknown.bin").path(percentEncoded: false), hole] + copies
        let environment = try ["UNWRAP": #require(UnwrapExecutable.path)]
        func run(_ options: String) throws -> UnwrapExecutable.Result {
            let list = archives.map { "'\($0)'" }.joined(separator: " ")
            return try UnwrapExecutable.shell("\"$UNWRAP\" test -v \(options) \(list) 2>&1", environment)
        }
        let inTurn = try run("--decoders 1"), together = try run(""), three = try run("--decoders 3")
        #expect(inTurn.status == 1 && inTurn.output.contains("bad.zip") && inTurn.output.contains("missing.zip"), "\(inTurn.output)")
        #expect(together.output == inTurn.output)
        #expect(together.status == 1)
        #expect(three.output == inTurn.output)
        let intact = try UnwrapExecutable.run(["test", slow, good, good], closedOutput: false)
        #expect(intact.status == 0 && intact.output.isEmpty && intact.errors.isEmpty, "\(intact.errors)")
    }

    #if os(macOS)
        /// Ctrl-C while the first archive is still read: status 130, and what a later one that was done had found is printed.
        /// (Two shares: the pipe at the end is opened once the damaged ZIP is done, which is how the test knows.)
        @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("bzip2") != nil && ExternalTool.systemTool("zip") != nil, "needs unwrap, bzip2, and zip"), .timeLimit(.minutes(1)))
        func anInterruptPrintsWhatWasFound() throws {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let bad = try UnwrapExecutable.goodAndDamagedZips(in: directory.url).bad
            // 900 KB of zeros in 45 bytes, over and over: 90 GB in a few MB.
            try Data(count: 900_000).write(to: directory.url.appending(path: "zeros"))
            _ = try ExternalTool.run(#require(ExternalTool.systemTool("bzip2")), ["zeros"], in: directory.url)
            let stream = try [UInt8](Data(contentsOf: directory.url.appending(path: "zeros.bz2")))
            let endless = directory.url.appending(path: "endless.bz2"), pipe = directory.url.appending(path: "pipe").path(percentEncoded: false)
            try Data([[UInt8]](repeating: stream, count: 100_000).joined()).write(to: endless)
            #expect(mkfifo(pipe, 0o600) == 0)
            let program = try Program(#require(UnwrapExecutable.path), ["test", "-v", "--decoders", "2", endless.path(percentEncoded: false), bad, pipe])
            // Returns once unwrap opens it.
            let writer = open(pipe, O_WRONLY | O_CLOEXEC)
            #expect(writer >= 0)
            program.send(SIGINT)
            close(writer)
            let result = program.finish()
            #expect(result.exitCode == 130)
            #expect(result.errors.contains("unwrap: bad.zip: "), "\(result.errors)")
            #expect(!result.errors.contains("endless.bz2"), "\(result.errors)")
        }

        /// Passwords are asked for in the command line's order, each once what's before it is printed, on a terminal of the test's
        /// (`script`'s, which takes a pipe for a keyboard but not a FIFO).
        @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("zip") != nil && access("/usr/bin/script", X_OK) == 0, "needs unwrap, zip, and script"), .timeLimit(.minutes(1)))
        func passwordsAreAskedForInOrder() throws {
            let directory = try TemporaryDirectory(), zip = try #require(ExternalTool.systemTool("zip"))
            defer { directory.remove() }
            let bad = try UnwrapExecutable.goodAndDamagedZips(in: directory.url).bad
            for name in ["first", "second"] {
                _ = try ExternalTool.run(zip, ["-q", "-X", "-P", name, "\(name).zip", "a.txt"], in: directory.url)
            }
            let typed = directory.url.appending(path: "typed").path(percentEncoded: false)
            #expect(mkfifo(typed, 0o600) == 0)
            let keyboard = open(typed, O_RDWR | O_CLOEXEC)
            #expect(keyboard >= 0)
            let program = try Program(
                "/bin/sh", ["-c", "cat typed | /usr/bin/script -q /dev/null \"$UNWRAP\" test '\(bad)' first.zip bad.zip second.zip"],
                environment: ["UNWRAP": #require(UnwrapExecutable.path)], directory: directory.url.path(percentEncoded: false)
            )
            for name in ["first", "second"] {
                #expect(program.wait(for: "Password for \(name).zip: "))
                #expect(FileIO.writeAll(keyboard, Array("\(name)\n".utf8).span.bytes) == 0)
            }
            // (`cat` ends.)
            close(keyboard)
            let result = program.finish()
            #expect(result.exitCode == 1)
            // Each is looked for after the one before it.
            var rest = result.output[...]
            for expected in ["unwrap: bad.zip: ", "Password for first.zip: ", "unwrap: bad.zip: ", "Password for second.zip: "] {
                let found = try #require(rest.firstRange(of: expected), "\(expected) in \(result.output)")
                rest = rest[found.upperBound...]
            }
            #expect(!rest.contains("unwrap: "), "\(result.output)")
        }
    #endif
}
