import ArchiveCommandLine
import Bytes
import BytesTestSupport
import FileBytes
import Foundation
import Testing
import UnwrapCommand

/// `unwrap`'s command line: the split at `--` and its rules (`NativeArchives/ARCHITECTURE.md`, section 3),
/// the default subcommand's trap, the renames, `-r`'s ranges, and standard output's writes.
struct UnwrapCommandLineTests {
    // MARK: The split

    struct SplitCase: Sendable, CustomTestStringConvertible {
        var arguments: [String]
        var parsed: [String]
        var selectors: [String]
        var testDescription: String { arguments.joined(separator: " ") }
    }

    /// Rules 1–4, each case argument-parser's own answer for the native declaration (the plan's probe).
    static let splitCases: [SplitCase] = [
        // No terminator: everything parsed.
        SplitCase(arguments: ["list", "a.zip"], parsed: ["list", "a.zip"], selectors: []),
        SplitCase(arguments: [], parsed: [], selectors: []),
        // Rule 2: only the exact two bytes `--`.
        SplitCase(arguments: ["list", "--password=--", "a"], parsed: ["list", "--password=--", "a"], selectors: []),
        SplitCase(arguments: ["list", "-p--", "a"], parsed: ["list", "-p--", "a"], selectors: []),
        SplitCase(arguments: ["list", "---", "a"], parsed: ["list", "---", "a"], selectors: []),
        // Rule 3: everything after the first, as given, later `--`s included.
        SplitCase(arguments: ["list", "A", "-l", "B", "--", "*.json", "-l"], parsed: ["list", "A", "-l", "B"], selectors: ["*.json", "-l"]),
        SplitCase(arguments: ["cat", "a", "--", "x", "--", "y"], parsed: ["cat", "a"], selectors: ["x", "--", "y"]),
        SplitCase(arguments: ["list", "a", "--"], parsed: ["list", "a"], selectors: []),
        SplitCase(arguments: ["--", "--help"], parsed: [], selectors: ["--help"]),
        SplitCase(arguments: ["--", "-h"], parsed: [], selectors: ["-h"]),
        SplitCase(arguments: ["--", "---completion"], parsed: [], selectors: ["---completion"]),
        // Rule 4: an option left without its value is argument-parser's to refuse.
        SplitCase(arguments: ["list", "--password", "--", "x"], parsed: ["list", "--password"], selectors: ["x"]),
        // Rule 1: completion requests aren't split.
        SplitCase(arguments: ["---completion", "list", "--", "a"], parsed: ["---completion", "list", "--", "a"], selectors: []),
        // `help cat` has nothing to split.
        SplitCase(arguments: ["help", "cat"], parsed: ["help", "cat"], selectors: []),
    ]

    @Test(arguments: splitCases)
    func splitsAtTheFirstTerminator(_ test: SplitCase) {
        let split = CommandLineSplit(test.arguments)
        #expect(split.arguments == test.parsed)
        #expect(split.selectors == test.selectors)
    }

    // MARK: Parsing through the split

    /// The parse of the one command named answers as argument-parser's parse from the root does: the same command, or
    /// the same message (help, usage, version, completions) and exit status.
    @Test(arguments: splitCases.map(\.arguments) + [
        ["a.zip"], ["-v", "a.zip", "b.zip"], ["expand", "a.zip", "-q"], ["expand", "list"], ["a.zip", "list"], ["a.zip", "--password", "list"],
        ["expand"], ["-v"], ["--nope", "a.zip"], ["a.zip", "--nope"], ["-v", "list", "a.zip"], ["expandd", "a.zip"], ["List", "a.zip"],
        ["--version"], ["expand", "--version"], ["list", "--version"], ["-h"], ["--help"], ["a.zip", "--help"], ["expand", "-h"], ["help"], ["help", "extract"],
        ["help", "nope"], ["extract", "help"], ["expand", "help"], ["list", "help", "a.zip"], ["--help-hidden"], ["--generate-completion-script", "zsh"],
        ["list", "--generate-completion-script", "zsh"], ["--experimental-dump-help"], ["extract", "a.zip"], ["extract", "-d", "out", "a.zip"],
        ["extract", "--writers", "0", "-d", "out", "a.zip"], ["test", "a.zip"], ["test"], ["cat", "a.zip", "-r", "0-10"], ["cat", "a.zip", "-r", "x"],
        ["info", "a.aea"], ["info"], ["decrypt", "a.aea", "-o", "-"], ["decrypt", "a.aea", "--existing", "nope"], [""], ["-"], ["", "list"],
    ])
    func theCommandNamedParsesAsFromTheRoot(_ arguments: [String]) {
        func answer(_ parse: () throws -> Any) -> String {
            do {
                var text = ""
                try dump(parse(), to: &text)
                return text
            } catch {
                let failure = Unwrap.failure(for: error)
                return "exit \(failure.status): \(failure.message)"
            }
        }
        let split = CommandLineSplit(arguments)
        #expect(answer { try Unwrap.parsed(arguments) } == answer { try Unwrap.parsedFromRoot(split) })
    }

    @Test func selectorsReachTheirSubcommand() throws {
        let list = try #require(Unwrap.parsed(["list", "A", "-l", "B", "--", "*.json", "-l"]) as? Unwrap.List)
        #expect(list.archives == ["A", "B"])
        #expect(list.selectors == ["*.json", "-l"])
        for name in ["extract", "test", "cat"] {
            let arguments = [name] + (name == "extract" ? ["-d", "out"] : []) + ["a.zip", "--", "x/**", "--"]
            let command = try Unwrap.parsed(arguments)
            let selectors = switch command {
            case let command as Unwrap.Extract: command.selectors
            case let command as Unwrap.Test: command.selectors
            case let command as Unwrap.Cat: command.selectors
            default: [String]()
            }
            #expect(selectors == ["x/**", "--"], "\(name)")
        }
        // Without a terminator, none.
        let plain = try #require(Unwrap.parsed(["test", "a.zip"]) as? Unwrap.Test)
        #expect(plain.selectors.isEmpty)
    }

    /// Rule 5: a subcommand without selectors takes them as more archives, as `.remaining` would natively.
    @Test func selectorsAreMoreArchivesWhereThereAreNone() throws {
        let odd = try #require(Unwrap.parsed(["--", "-odd.zip"]) as? Unwrap.Expand)
        #expect(odd.archives == ["-odd.zip"])
        let help = try #require(Unwrap.parsed(["--", "--help"]) as? Unwrap.Expand)
        #expect(help.archives == ["--help"])
        let short = try #require(Unwrap.parsed(["--", "-h"]) as? Unwrap.Expand)
        #expect(short.archives == ["-h"])
        let completion = try #require(Unwrap.parsed(["--", "---completion"]) as? Unwrap.Expand)
        #expect(completion.archives == ["---completion"])
        let expand = try #require(Unwrap.parsed(["expand", "a.zip", "--", "b.zip"]) as? Unwrap.Expand)
        #expect(expand.archives == ["a.zip", "b.zip"])
        let info = try #require(Unwrap.parsed(["info", "a.aea", "--", "-b.aea"]) as? Unwrap.Info)
        #expect(info.archives == ["a.aea", "-b.aea"])
        let decrypt = try #require(Unwrap.parsed(["decrypt", "--", "-x.aea"]) as? Unwrap.Decrypt)
        #expect(decrypt.archive == "-x.aea")
        #expect(throws: (any Error).self) { _ = try Unwrap.parsed(["decrypt", "a.aea", "--", "b.aea"]) }
    }

    @Test func optionValuesThatLookLikeTerminators() throws {
        // `--opt=--` is a value; `--opt --` leaves the option without one ("Missing value"), as natively.
        let list = try #require(Unwrap.parsed(["list", "--password=--", "a"]) as? Unwrap.List)
        #expect(list.archives == ["a"])
        do {
            _ = try Unwrap.parsed(["list", "--password", "--", "x"])
            Issue.record("parsed an option without its value")
        } catch {
            let failure = Unwrap.failure(for: error)
            #expect(failure.message.contains("Missing value"), "\(failure.message)")
            #expect(failure.status == 64)
        }
        // A real option's value glued to it is a value too, never a terminator (`--key=--` gives the key `--`).
        let glued = try #require(Unwrap.parsed(["test", "--key=--", "a.aea", "--", "x"]) as? Unwrap.Test)
        #expect(glued.archives == ["a.aea"])
        #expect(glued.selectors == ["x"])
    }

    /// argument-parser's entry points, shadowed, split and bind as `main()` does (issue: they once saw no split).
    @Test func parseAsRootSplitsToo() throws {
        let list = try #require(Unwrap.parseAsRoot(["list", "a.zip", "--", "x"]) as? Unwrap.List)
        #expect(list.selectors == ["x"])
        let named = try #require(Unwrap.parseAsRoot(["expand", "list"]) as? Unwrap.Expand)
        #expect(named.archives == ["list"])
        #expect(throws: (any Error).self) { _ = try Unwrap.parseAsRoot(["-v", "list", "a"]) }
    }

    /// `help cat` and `cat --help` are argument-parser's help command, not archives for the default subcommand.
    @Test(arguments: [["help", "cat"], ["cat", "--help"], ["cat", "-h"], ["--help"]])
    func helpForASubcommand(_ arguments: [String]) throws {
        let help = try Unwrap.parsed(arguments)
        #expect(String(describing: type(of: help)) == "HelpCommand")
    }

    // MARK: The default subcommand's trap

    struct TrapCase: Sendable, CustomTestStringConvertible {
        var arguments: [String]
        var name: String
        var hint: String
        var testDescription: String { arguments.joined(separator: " ") }
    }

    /// The hint moves the options actually given before the subcommand after it.
    static let trapCases: [TrapCase] = [
        TrapCase(arguments: ["-v", "list", "X.aea"], name: "list", hint: "Options go after the subcommand: `unwrap list -v …`"),
        TrapCase(arguments: ["--decoders", "4", "list", "X"], name: "list", hint: "Options go after the subcommand: `unwrap list --decoders 4 …`"),
        TrapCase(arguments: ["-q", "test", "a.zip"], name: "test", hint: "Options go after the subcommand: `unwrap test -q …`"),
        TrapCase(arguments: ["--password", "a b", "-v", "extract", "a"], name: "extract", hint: "Options go after the subcommand: `unwrap extract --password 'a b' -v …`"),
        TrapCase(arguments: ["-v", "help"], name: "help", hint: "Help takes no options: `unwrap help [<subcommand>]`"),
    ]

    @Test(arguments: trapCases)
    func optionsBeforeASubcommandAreRefused(_ test: TrapCase) {
        do {
            _ = try Unwrap.parsed(test.arguments)
            Issue.record("\(test.arguments) parsed")
        } catch {
            let failure = Unwrap.failure(for: error)
            #expect(failure.status == 64)
            #expect(failure.message.contains(test.hint), "\(failure.message)")
            #expect(failure.message.contains("to expand a file named \(test.name), `unwrap expand \(test.name)`"), "\(failure.message)")
        }
    }

    @Test func expandingAFileNamedLikeASubcommand() throws {
        let named = try #require(Unwrap.parsed(["expand", "list"]) as? Unwrap.Expand)
        #expect(named.archives == ["list"])
        let namedWithOption = try #require(Unwrap.parsed(["expand", "-v", "list"]) as? Unwrap.Expand)
        #expect(namedWithOption.archives == ["list"])
        let afterTerminator = try #require(Unwrap.parsed(["--", "list"]) as? Unwrap.Expand)
        #expect(afterTerminator.archives == ["list"])
        let optionThenTerminator = try #require(Unwrap.parsed(["-v", "--", "test"]) as? Unwrap.Expand)
        #expect(optionThenTerminator.archives == ["test"])
        let pathLike = try #require(Unwrap.parsed(["-v", "./list"]) as? Unwrap.Expand)
        #expect(pathLike.archives == ["./list"])
        // A later archive named like a subcommand isn't the trap's.
        let later = try #require(Unwrap.parsed(["-v", "a.zip", "list"]) as? Unwrap.Expand)
        #expect(later.archives == ["a.zip", "list"])
    }

    // MARK: Renames

    /// Today's spellings are gone (`compare-cli` passes `-t` only to versions before the subcommands).
    @Test(arguments: [
        ["-t", "a.zip"], ["-l", "a.zip"], ["--info", "a.zip"], ["--overwrite", "-d", "o", "a.zip"],
        ["--decode-threads", "2", "a.zip"], ["--writer-threads", "2", "a.zip"],
        ["--input", "map", "a.zip"], ["--recipient-priv", "k", "a.aea"], ["--sign-pub", "k", "a.aea"],
        ["--fcs-key", "k", "a.aea"], ["--fetch-key", "a.aea"], ["--untrusted-chain", "a.aea"],
        ["decrypt", "--range-offset", "1", "a.aea"], ["test", "-t", "a.zip"],
    ])
    func oldSpellingsAreRefused(_ arguments: [String]) {
        #expect(throws: (any Error).self) { _ = try Unwrap.parsed(arguments) }
    }

    @Test(arguments: [
        ["test", "a.zip"], ["test", "--authenticate", "a.aea"], ["list", "-l", "a.zip"], ["info", "a.zip"],
        ["extract", "-d", "o", "--existing", "replace", "a.zip"], ["extract", "-d", "o", "--existing", "skip", "--duplicates", "first", "a.zip"],
        ["expand", "--no-quarantine", "a.zip"], ["--no-dates", "a.zip"], ["extract", "-d", "o", "--no-dates", "a.zip"], ["a.zip", "--quarantine"], ["--decoders", "2", "--writers", "3", "a.zip"],
        ["--read-mode", "map", "a.zip"], ["list", "--recipient-key-file", "k", "a.aea"], ["test", "--signer-key-file", "k", "a.aea"],
        ["decrypt", "--wkms-key-file", "k", "a.aea"], ["decrypt", "--fetch-wkms-key", "a.aea"], ["info", "--no-trust-evaluation", "a.aea"],
        ["decrypt", "-o", "out", "-r", "0:4K", "a.aea"], ["extract", "-d", "o", "--keep-going", "--owners", "--special-bits", "--archive-utility", "a"],
        ["cat", "-r", ":32", "-a", "a.zip", "--", "x"], ["cat", "--paths-from", "-", "-0", "a.zip"], ["cat", "--exec", "wc -c", "a.zip"],
        ["test", "--no-verify", "a.zip"], ["list", "--password-file", "-", "a.zip"], ["decrypt", "-o", "-", "a.aea"],
    ])
    func newSpellingsParse(_ arguments: [String]) throws {
        _ = try Unwrap.parsed(arguments)
    }

    @Test(arguments: [
        ["-v", "-q", "a.zip"], ["test", "--authenticate", "--no-verify", "a.aea"], ["extract", "a.zip"],
        ["list", "--password-file", "-", "--key-file", "-", "a"], ["list", "--password", "p", "--password-file", "f", "a"],
        ["decrypt", "--existing", "replace", "a.aea"], ["decrypt", "-o", "-", "--existing", "skip", "a.aea"], ["cat", "-0", "a.zip"], ["list"], ["expand"], ["decrypt"],
        ["list", "-d", "o", "a.zip"], ["test", "-o", "f", "a.zip"], ["info", "-l", "a.zip"],
    ])
    func combinationsAreRefused(_ arguments: [String]) {
        #expect(throws: (any Error).self) { _ = try Unwrap.parsed(arguments) }
    }

    // MARK: Ranges

    @Test func rangesParse() {
        #expect(ByteRange(argument: "0:4096") == ByteRange(start: 0, length: 4096))
        #expect(ByteRange(argument: ":32") == ByteRange(start: 0, length: 32))
        #expect(ByteRange(argument: "100:") == ByteRange(start: 100, length: nil))
        #expect(ByteRange(argument: "1K:2M") == ByteRange(start: 1 << 10, length: 2 << 20))
        #expect(ByteRange(argument: "3g:1k") == ByteRange(start: 3 << 30, length: 1 << 10))
        #expect(ByteRange(argument: "0:0") == ByteRange(start: 0, length: 0))
        for text in ["", ":", "12", "1:2:3", "-1:2", "1:-2", "a:1", "1:b", "1KB:1", "K:1", "1: 2", "9223372036854775807:1", "8589934592G:", "99999999999999999999:"] {
            #expect(ByteRange(argument: text) == nil, "\(text)")
        }
        #expect(ByteRange(argument: "9223372036854775806:1") != nil)
    }

    @Test func rangesResolveAgainstASize() throws {
        #expect(try #require(ByteRange(argument: "10:")).range(within: 100) == 10..<100)
        #expect(try #require(ByteRange(argument: "200:")).range(within: 100) == 200..<200)
        #expect(try #require(ByteRange(argument: ":32")).range(within: 100) == 0..<32)
        let decrypt = try #require(Unwrap.parsed(["decrypt", "-r", "1K:", "a.aea"]) as? Unwrap.Decrypt)
        #expect(decrypt.range == ByteRange(start: 1_024, length: nil))
        #expect(throws: (any Error).self) { _ = try Unwrap.parsed(["decrypt", "-r", "12", "a.aea"]) }
    }

    // MARK: Standard output

    /// Every byte arrives through short writes (a pipe takes 64 KiB at a time while the reader drains it).
    @Test(.timeLimit(.minutes(1))) func writesLoopOnShortWrites() {
        var descriptors: [Int32] = [0, 0]
        #expect(pipe(&descriptors) == 0)
        let (reader, writer) = (descriptors[0], descriptors[1])
        let bytes = (0..<(1 << 20) + 17).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let received = Thread.detachedReading(reader, count: bytes.count)
        #expect(FileIO.writeAll(writer, bytes.span.bytes) == 0)
        close(writer)
        #expect(received.wait() == bytes)
        close(reader)
    }

    /// A write to a pipe without a reader fails with `EPIPE` (the descriptor itself made not to raise `SIGPIPE`, so the
    /// test changes nothing process-wide).
    @Test func aClosedPipeIsEPIPE() {
        var descriptors: [Int32] = [0, 0]
        #expect(pipe(&descriptors) == 0)
        close(descriptors[0])
        let bytes: [UInt8] = Array("line\n".utf8)
        #if canImport(Darwin)
        #expect(fcntl(descriptors[1], F_SETNOSIGPIPE, 1) == 0)
        #expect(FileIO.writeAll(descriptors[1], bytes.span.bytes) == EPIPE)
        #else
        // Linux has no such flag: `SIGPIPE` blocked on this thread alone, and the one raised taken off its queue.
        var pipeSignal = sigset_t(), previous = sigset_t()
        sigemptyset(&pipeSignal)
        sigaddset(&pipeSignal, SIGPIPE)
        #expect(pthread_sigmask(SIG_BLOCK, &pipeSignal, &previous) == 0)
        #expect(FileIO.writeAll(descriptors[1], bytes.span.bytes) == EPIPE)
        var now = timespec()
        _ = sigtimedwait(&pipeSignal, nil, &now)
        #expect(pthread_sigmask(SIG_SETMASK, &previous, nil) == 0)
        #endif
        close(descriptors[1])
    }

    /// `unwrap list` into a pipe closed after the first line ends quietly, with status 0 (not killed by `SIGPIPE`), and
    /// stops listing: of 50,000 entries, few are given to the closed output (`UNWRAP_REPORT_DROPPED_LINES` reports how
    /// many; a listing that went on would drop about 47,000).
    @Test(.enabled(if: UnwrapExecutable.path != nil, "needs the unwrap executable built beside the tests"), .timeLimit(.minutes(1)))
    func listingIntoAClosedPipeEndsQuietly() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let archive = directory.url.appending(path: "many.tar")
        try UnwrapExecutable.manyEntryTar(count: 50_000).write(to: archive)

        let process = Process()
        process.executableURL = try URL(filePath: #require(UnwrapExecutable.path))
        process.arguments = ["list", archive.path(percentEncoded: false)]
        process.environment = ProcessInfo.processInfo.environment.merging(["UNWRAP_REPORT_DROPPED_LINES": "1"]) { $1 }
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // The first line, then the reading end closed.
        let reading = output.fileHandleForReading
        var first: [UInt8] = []
        while !first.contains(0x0A) {
            let chunk = reading.availableData
            if chunk.isEmpty { break }
            first += chunk
        }
        try reading.close()
        process.waitUntilExit()
        let line = String(decoding: first.prefix { $0 != 0x0A }, as: UTF8.self)
        #expect(line == "entries/file-00000.txt")
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let prefix = "unwrap: dropped lines: "
        #expect(message.hasPrefix(prefix), "\(message)")
        let dropped = Int(message.dropFirst(prefix.count).prefix { $0.isNumber })
        #expect(try #require(dropped) < 1_000, "\(message)")
    }

    // MARK: The executable, through a shell

    /// Where standard output only carries notes (`test`, `extract`), its reader leaving stops nothing: a damaged archive
    /// after it is still checked and fails the run. Where it's the product (`list`), the run ends quietly with 0.
    @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("zip") != nil, "needs unwrap and zip"), .timeLimit(.minutes(1)))
    func notesLostToAClosedPipeDontHideFailures() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let (good, bad) = try UnwrapExecutable.goodAndDamagedZips(in: directory.url)
        // The reader is gone before unwrap writes anything: every write to standard output fails with `EPIPE`.
        let test = try UnwrapExecutable.run(["test", "-v", good, bad], closedOutput: true)
        #expect(test.status == 1)
        #expect(test.errors.contains("bad.zip"), "\(test.errors)")
        let extract = try UnwrapExecutable.run(["extract", "-v", "-d", directory.url.appending(path: "out").path(percentEncoded: false), good, bad], closedOutput: true)
        #expect(extract.status == 1)
        #expect(extract.errors.contains("bad.zip"), "\(extract.errors)")
        let list = try UnwrapExecutable.run(["list", good, bad], closedOutput: true)
        #expect(list.status == 0)
        #expect(list.errors.isEmpty, "\(list.errors)")
    }

    /// `decrypt` to standard output: written in place only into a file standard output starts at the beginning of;
    /// appended or after a group's output, through a temporary file; a failure while appending leaves the file's earlier
    /// bytes as they were.
    @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("aea") != nil, "needs unwrap and aea"), .timeLimit(.minutes(2)))
    func decryptingToStandardOutputKeepsWhatWasThere() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let fixture = try UnwrapExecutable.encryptedFixture(in: directory.url)
        let out = directory.url.appending(path: "out.bin").path(percentEncoded: false)
        let environment = try ["UNWRAP": #require(UnwrapExecutable.path), "A": fixture.good, "BAD": fixture.damaged, "KEY": fixture.key, "OUT": out]
        let decrypt = #""$UNWRAP" decrypt --key "$KEY""#

        // `>`: in place.
        #expect(try UnwrapExecutable.shell(#"\#(decrypt) "$A" > "$OUT""#, environment).status == 0)
        #expect(try Data(contentsOf: URL(filePath: out)) == Data(fixture.plain))
        // `>>`: after what's there.
        #expect(try UnwrapExecutable.shell(#"printf 'PRE\n' > "$OUT" && \#(decrypt) "$A" >> "$OUT""#, environment).status == 0)
        #expect(try Data(contentsOf: URL(filePath: out)) == Data(Array("PRE\n".utf8) + fixture.plain))
        // A group's output before and after it.
        #expect(try UnwrapExecutable.shell(#"{ printf 'HEADER\n'; \#(decrypt) "$A"; printf 'AFTER\n'; } > "$OUT""#, environment).status == 0)
        #expect(try Data(contentsOf: URL(filePath: out)) == Data(Array("HEADER\n".utf8) + fixture.plain + Array("AFTER\n".utf8)))
        // In place, then what writes next lands after it.
        #expect(try UnwrapExecutable.shell(#"{ \#(decrypt) "$A"; printf 'AFTER\n'; } > "$OUT""#, environment).status == 0)
        #expect(try Data(contentsOf: URL(filePath: out)) == Data(fixture.plain + Array("AFTER\n".utf8)))
        // A failure while appending: the earlier bytes intact, nothing added.
        let earlier = SampleBytes.random(1 << 20, seed: 7)
        try Data(earlier).write(to: URL(filePath: out))
        let failed = try UnwrapExecutable.shell(#"\#(decrypt) "$BAD" >> "$OUT""#, environment)
        #expect(failed.status == 1)
        #expect(try Data(contentsOf: URL(filePath: out)) == Data(earlier))
        // Into a pipe, and `-o -` as standard output.
        let piped = try UnwrapExecutable.shell(#"\#(decrypt) "$A" | cat > "$OUT" && \#(decrypt) -o - "$A" | cmp - "$OUT""#, environment)
        #expect(piped.status == 0, "\(piped.errors)")
        #expect(try Data(contentsOf: URL(filePath: out)) == Data(fixture.plain))
    }

    /// A secret from standard input is read once a run: every archive gets it.
    @Test(.enabled(if: UnwrapExecutable.path != nil && ExternalTool.systemTool("aea") != nil, "needs unwrap and aea"), .timeLimit(.minutes(1)))
    func aSecretFromStandardInputServesEveryArchive() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let fixture = try UnwrapExecutable.encryptedFixture(in: directory.url)
        let keyFile = directory.url.appending(path: "key.bin")
        try Data(fixture.keyBytes).write(to: keyFile)
        let environment = try ["UNWRAP": #require(UnwrapExecutable.path), "A": fixture.good, "K": keyFile.path(percentEncoded: false)]
        let info = try UnwrapExecutable.shell(#""$UNWRAP" info --key-file - "$A" "$A" < "$K""#, environment)
        #expect(info.status == 0, "\(info.errors)")
        #expect(info.output.components(separatedBy: "profile:").count == 3, "\(info.output)")
        // Each header under its archive's name.
        #expect(info.output.components(separatedBy: "\(fixture.good):\n").count == 3, "\(info.output)")
    }
}

/// The package's `unwrap` executable, beside the test bundle, and a fixture for it.
enum UnwrapExecutable {
    /// `unwrap` in the build's products directory (the test bundle's: `….xctest/Contents/MacOS/…`), if it was built.
    static let path: String? = {
        #if canImport(Darwin)
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return nil }
        var url = URL(filePath: String(cString: name))
        for _ in 0..<4 {
            url.deleteLastPathComponent()
        }
        #else
        // The test runner is itself in the products directory.
        guard var url = try? URL(filePath: FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")) else { return nil }
        url.deleteLastPathComponent()
        #endif
        let candidate = url.appending(path: "unwrap").path(percentEncoded: false)
        return FileManager.default.isExecutableFile(atPath: candidate) ? candidate : nil
    }()

    /// What a run printed and its status.
    struct Result {
        var status: Int32
        var output: String
        var errors: String
    }

    /// `unwrap ARGUMENTS`; with `closedOutput`, its standard output a pipe whose reader is gone before it starts.
    static func run(_ arguments: [String], closedOutput: Bool) throws -> Result {
        let process = Process()
        process.executableURL = try URL(filePath: #require(path))
        process.arguments = arguments
        return try execute(process, closedOutput: closedOutput)
    }

    /// `script` run by `/bin/sh -c` with `environment` added.
    static func shell(_ script: String, _ environment: [String: String]) throws -> Result {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", script]
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        return try execute(process, closedOutput: false)
    }

    private static func execute(_ process: Process, closedOutput: Bool) throws -> Result {
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        if closedOutput { try output.fileHandleForReading.close() }
        try process.run()
        // Read both to the end before waiting (a full pipe would block the child).
        let errorData = Thread.detachedReading(errors.fileHandleForReading.fileDescriptor, count: Int.max)
        let outputData = closedOutput ? Data() : output.fileHandleForReading.readDataToEndOfFile()
        let errorBytes = errorData.wait()
        process.waitUntilExit()
        return Result(
            status: process.terminationReason == .exit ? process.terminationStatus : -process.terminationStatus,
            output: String(decoding: outputData, as: UTF8.self),
            errors: String(decoding: errorBytes, as: UTF8.self)
        )
    }

    /// A ZIP of one stored file, and one whose stored file has a byte changed (its CRC fails).
    static func goodAndDamagedZips(in directory: URL) throws -> (good: String, bad: String) {
        let zip = try #require(ExternalTool.systemTool("zip"))
        try Data(repeating: UInt8(ascii: "A"), count: 1_000).write(to: directory.appending(path: "a.txt"))
        try Data(repeating: UInt8(ascii: "B"), count: 1_000).write(to: directory.appending(path: "b.txt"))
        _ = try ExternalTool.run(zip, ["-q", "-0", "-X", "good.zip", "a.txt"], in: directory)
        _ = try ExternalTool.run(zip, ["-q", "-0", "-X", "bad.zip", "b.txt"], in: directory)
        let bad = directory.appending(path: "bad.zip")
        var bytes = try [UInt8](Data(contentsOf: bad))
        let run = [UInt8](repeating: UInt8(ascii: "B"), count: 64)
        let start = try #require((0...(bytes.count - run.count)).first { bytes[$0..<($0 + run.count)].elementsEqual(run) })
        bytes[start + 500] = UInt8(ascii: "C")
        try Data(bytes).write(to: bad)
        return (directory.appending(path: "good.zip").path(percentEncoded: false), bad.path(percentEncoded: false))
    }

    /// An `.aea` (profile 1, symmetric key) of random bytes in 256 KiB segments, and a copy with a byte of its last
    /// segment changed (its MAC fails after the earlier segments decrypt).
    struct EncryptedFixture {
        var good: String
        var damaged: String
        var keyBytes: [UInt8]
        var key: String { keyBytes.map { String($0, radix: 16) }.joined() }
        var plain: [UInt8]
    }

    static func encryptedFixture(in directory: URL) throws -> EncryptedFixture {
        let aea = try #require(ExternalTool.systemTool("aea"))
        let keyBytes = [UInt8](repeating: 0x5A, count: 32)
        let plain = SampleBytes.random((3 << 20) + 12_345, seed: 3)
        let plainFile = directory.appending(path: "plain.bin")
        try Data(plain).write(to: plainFile)
        let good = directory.appending(path: "good.aea")
        _ = try ExternalTool.run(aea, [
            "encrypt", "-profile", "1", "-key-value", "hex:" + String(repeating: "5a", count: 32), "-b", "256k",
            "-i", plainFile.path(percentEncoded: false), "-o", good.path(percentEncoded: false),
        ])
        var bytes = try [UInt8](Data(contentsOf: good))
        bytes[bytes.count / 2] ^= 0xFF
        let damaged = directory.appending(path: "damaged.aea")
        try Data(bytes).write(to: damaged)
        return EncryptedFixture(
            good: good.path(percentEncoded: false), damaged: damaged.path(percentEncoded: false), keyBytes: keyBytes, plain: plain
        )
    }

    /// A ustar archive of `count` empty files, `entries/file-NNNNN.txt`.
    static func manyEntryTar(count: Int) -> Data {
        ustar((0..<count).map { index in
            let digits = String(index)
            return .file("entries/file-\(String(repeating: "0", count: max(0, 5 - digits.count)) + digits).txt", "")
        })
    }

    /// A ustar archive of `members`, in order (``TarBuilder``'s, at the command-line tests' time).
    static func ustar(_ members: [ArchiveMember]) -> Data {
        Data(TarBuilder.tar(members, modificationTime: TarBuilder.commandLineTime))
    }
}

extension Thread {
    /// Reads `count` bytes from `descriptor` on a thread of its own; `wait()` returns them.
    static func detachedReading(_ descriptor: Int32, count: Int) -> PendingBytes {
        let pending = PendingBytes()
        Thread.detachNewThread {
            var received = [UInt8]()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while received.count < count {
                let read = buffer.withUnsafeMutableBytes { Foundation.read(descriptor, $0.baseAddress, $0.count) }
                if read <= 0 { break }
                received += buffer[..<read]
            }
            pending.finish(received)
        }
        return pending
    }
}

/// Bytes a thread hands over once.
final class PendingBytes: Sendable {
    private let condition = NSCondition()
    private nonisolated(unsafe) var bytes: [UInt8]?

    func finish(_ received: [UInt8]) {
        condition.lock()
        bytes = received
        condition.signal()
        condition.unlock()
    }

    func wait() -> [UInt8] {
        condition.lock()
        defer { condition.unlock() }
        while bytes == nil {
            condition.wait()
        }
        return bytes!
    }
}

/// LHA archives with damage past which nothing can be read: every command says so and fails, after what it can do.
@Suite(.enabled(if: UnwrapExecutable.path != nil, "`unwrap` isn't built beside the tests"))
struct UnwrapLhaDamageTests {
    /// A stored level 0 file, its header's sum off by `damage`.
    static func entry(_ name: String, _ contents: String, method: String = "-lh0-", damage: UInt8 = 0) -> [UInt8] {
        let data = Array(contents.utf8)
        var body = Array(method.utf8) + little(data.count, 4) + little(data.count, 4) + little(0, 4) + [0x20, 0, UInt8(name.utf8.count)] + Array(name.utf8)
        body += little(CRC16ARC.checksum(data.span), 2)
        return [UInt8(body.count), body.reduce(damage, &+)] + body + data
    }

    @Test func everyCommandSaysSo() throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapLhaDamageTests")
        defer { directory.remove() }
        let first = Self.entry("one.txt", "one")
        let archive = directory.path("damaged.lzh"), path = archive.path(percentEncoded: false)
        try Data(first + Self.entry("two.txt", "two", damage: 1) + Self.entry("three.txt", "three") + [0]).write(to: archive)
        let out = directory.path("out")
        for arguments in [
            ["test", path], ["test", path, "--", "one.txt"], ["list", path], ["info", path], ["cat", path], ["cat", path, "--", "one.txt"],
            ["extract", "-d", out.path(percentEncoded: false), path],
        ] {
            let result = try UnwrapExecutable.run(arguments, closedOutput: false)
            #expect(result.status == 1, "\(arguments.first!)")
            #expect(result.errors.contains("header 2 at byte \(first.count)"), "\(arguments.first!): \(result.errors)")
            if arguments[0] == "list" { #expect(result.output == "one.txt\n") }
            if arguments[0] == "cat" { #expect(result.output == "one") }
        }
        #expect(try String(contentsOf: out.appending(path: "one.txt"), encoding: .utf8) == "one")
        // The first header: no command opens it.
        try Data(Self.entry("one.txt", "one", damage: 1) + first + [0]).write(to: archive)
        for command in ["test", "list", "info"] {
            let result = try UnwrapExecutable.run([command, path], closedOutput: false)
            #expect(result.status == 1 && result.errors.contains("header 1 at byte 0") && !result.output.contains("txt"), "\(command)")
        }
        // Without damage, quiet.
        try Data(first + [0, 9, 9]).write(to: archive)
        let whole = try UnwrapExecutable.run(["test", path], closedOutput: false)
        #expect(whole.status == 0 && whole.errors.isEmpty)
    }

    /// Sizes of 64 bits that add up to more than one holds; a method without a decoder, named with its file.
    @Test func hostileSizesAndNames() throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapLhaDamageTests")
        defer { directory.remove() }
        // Level 2: a name, and the sizes in an extended header (0x42), the second past `Int.max` / 2.
        let sizes = [UInt8](repeating: 0, count: 8) + [UInt8](repeating: 0xFF, count: 7) + [0x7F]
        let chain: [UInt8] = [4, 0, 1, 0x61, 19, 0, 0x42] + sizes + [0, 0]
        let header = [UInt8(24 + chain.count), 0] + Array("-lh0-".utf8) + [UInt8](repeating: 0, count: 12) + [0x20, 2, 0, 0, UInt8(ascii: "U")] + chain
        let archive = directory.path("huge.lzh"), path = archive.path(percentEncoded: false)
        try Data(header + header + [0]).write(to: archive)
        let info = try UnwrapExecutable.run(["info", path], closedOutput: false)
        #expect(info.status == 0 && info.output.contains("\(Int.max) bytes"), "\(info)")
        try Data(Self.entry("old.txt", "x", method: "-lh2-") + [0]).write(to: archive)
        let extract = try UnwrapExecutable.run(["extract", "-d", directory.path("o").path(percentEncoded: false), path], closedOutput: false)
        #expect(extract.status == 1 && extract.errors.contains("-lh2- for 'old.txt'"), "\(extract.errors)")
    }
}
