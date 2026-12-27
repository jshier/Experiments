import ArchiveCommandLine
import ArgumentParser
import ArgumentParserMacros
import Bytes
import Disk
import Foundation
import NativeAEA
import NativeArchives

/// Rule 5 of the split (``CommandLineSplit``): a subcommand without selectors takes what follows `--` as more archives,
/// as `.remaining` would natively (`unwrap -- -odd.zip`).
private func archives(_ given: [String]) -> [String] {
    given + CommandLineContext.split.selectors
}

/// The subcommands' parent, named so that a subcommand parsed directly (`Unwrap.parseCommand`) skips argument-parser's
/// checks for a completion script's options (0.75 M instructions): only the root answers those.
private let superCommandName = "unwrap"

package extension Unwrap {
    /// `unwrap [expand] ARCHIVE…`: beside each archive, as Archive Utility expands it.
    @DirectParsing
    struct Expand: AsyncParsableCommand, Sendable {
        package static let configuration = CommandConfiguration(
            commandName: "expand",
            _superCommandName: superCommandName,
            abstract: "Expand each archive beside itself, as Archive Utility does (the default subcommand).",
            discussion: """
            One top-level item is moved out; several go in a folder named after the archive; the archive's quarantine \
            on everything. Nothing already there is replaced: a name taken gets a number, as in Finder. An archive \
            named like a subcommand needs `unwrap expand NAME` (or `./NAME`).
            """
        )

        @Argument(help: "The archives (after `--` too).")
        package var archives: [String] = []

        @OptionGroup var verbosity: Verbosity
        @OptionGroup var storage: Storage
        @OptionGroup var verification: Verification
        @OptionGroup(title: "Credentials") var credentials: Credentials
        @OptionGroup(title: "Tuning") var readTuning: ReadTuning
        @OptionGroup(title: "Tuning") var writeTuning: WriteTuning

        package init() {}

        package mutating func validate() throws {
            let split = CommandLineContext.split
            // The default subcommand's trap: an option before a subcommand's name sends everything here, so
            // `unwrap -v list X.aea` would expand `list` and `X.aea`. Refused, whether or not the file exists, unless
            // `expand` was named or the name came after `--`.
            // Outside a binding (argument-parser's entry points called directly) the command line isn't known: no check.
            if CommandLineContext.bound != nil, !split.namesExpand, let first = archives.first, Unwrap.subcommandNames.contains(first) {
                let options = split.options(before: first).map(Self.quoted).joined(separator: " ")
                let move = first == "help"
                    ? "Help takes no options: `unwrap help [<subcommand>]`"
                    : "Options go after the subcommand: `unwrap \(first) \(options) …`"
                throw ValidationError("\(move); to expand a file named \(first), `unwrap expand \(first)`.")
            }
            archives = UnwrapCommand.archives(archives)
            if archives.isEmpty { throw ValidationError("No archive given.") }
        }

        /// `argument` as a shell would need it in the hint: single-quoted unless it's only safe characters.
        static func quoted(_ argument: String) -> String {
            let safe = !argument.isEmpty && argument.utf8.allSatisfy { byte in
                switch byte {
                case _ where byte.isASCIILetter || byte.isASCIIDigit:
                    true
                case UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "="), UInt8(ascii: "."), UInt8(ascii: "/"), UInt8(ascii: ":"), UInt8(ascii: ","):
                    true
                default: false
                }
            }
            return safe ? argument : "'" + argument.replacing("'", with: "'\\''") + "'"
        }

        package func run() async throws {
            var options = ArchiveOptions(resources: .current)
            readTuning.apply(to: &options)
            writeTuning.apply(to: &options)
            options.diskCompression = storage.diskCompression
            let run = ArchiveRun(credentials: credentials, verification: verification, verbosity: verbosity, options: options, outputIsProduct: false)
            let command = self
            let shown = storage.showsProgress(quiet: verbosity.quiet)
            // Several archives all open at once, each a row, as Unwrap's window takes them: NativeArchives' admission
            // starts each as the machine and its volume take it (few-entry archives at once, Xcode-sized ones on one
            // volume in turn), and each finishes as it does. One archive skips the admission.
            let admission: ExpansionAdmission? = ArchiveRun.distinct(archives).count > 1 ? .shared : nil
            try await run.run(archives, together: true) { archive async throws(ArchiveError) -> Bool in
                if command.verbosity.verbose { ArchiveRun.printInfo(archive) }
                let progress = ExtractionProgress()
                let name = archive.path.lastComponent?.string ?? archive.path.string
                let started = ContinuousClock.now
                let result = try await ArchiveRow.around(progress, name: name, verb: .expand, shown: shown) { () async throws(ArchiveError) in
                    try await ArchiveExpansion.expand(
                        archive, progress: progress, options: run.options, copiesQuarantine: command.storage.quarantine, admission: admission
                    )
                }
                // With rows, the note says what the row did: items, the rate over its own time, the saving, the time (and any
                // wait for others before it, apart).
                let total = (ContinuousClock.now - started) / .seconds(1)
                let waited = result.waited / .seconds(1)
                let details = shown ? ArchiveRow.summary(progress.read(), seconds: total - waited, waited: waited) : ""
                run.note("unwrap: \(name): expanded to \(result.path)\(details)")
                // The expansion keeps the first of entries with one name, whatever the options say.
                run.report(result.summary, duplicates: .keepFirst)
                // Everything listed came out, but the archive itself is damaged: said, and not a clean run.
                for problem in result.summary.problems {
                    Console.error("unwrap: \(name): \(problem.message)")
                }
                return result.summary.problems.isEmpty
            }
        }
    }

    /// `unwrap extract -d DIR ARCHIVE… [-- SELECTOR…]`: into a directory, as `aa extract -d` does.
    @DirectParsing
    struct Extract: AsyncParsableCommand, Sendable {
        package static let configuration = CommandConfiguration(
            commandName: "extract",
            _superCommandName: superCommandName,
            abstract: "Extract each archive into a directory.",
            usage: "unwrap extract -d <directory> [<options>] <archives> ... [-- <selectors> ...]",
            discussion: """
            Into the directory as the archive lays it out, as aa extract -d and unzip -d do; items already there fail \
            unless --existing says otherwise. Selectors after `--` name the entries to extract: each a path's first \
            entry (--duplicates governs whole extractions). With exact paths of files only, .aar, .aea, and .xip are \
            read only as far as the last of them: an archive damaged further on still extracts them (as cat reads \
            them), and duplicates are counted only as far as read; an .aar entry stored later as `FILE/..namedfork/rsrc` \
            for a selected FILE (an odd or hostile name) is extracted only when the whole archive is read.
            """
        )

        @Argument(help: "The archives.")
        package var archives: [String] = []

        @Option(name: .shortAndLong, help: "The directory to extract into.")
        var directory: String

        @Option(help: "An item already where an entry goes: fail, replace, or skip.")
        var existing = ExistingItems.fail

        @Option(help: "Entries with one name: write the first, the last, or fail on the later ones (default: last with --existing replace, else fail).")
        var duplicates: Duplicates?

        @Flag(help: "Record a failed entry and go on (default: the first failure stops the extraction).")
        var keepGoing = false

        @Flag(help: "Restore owners and groups (as root).")
        var owners = false

        @Flag(help: "Keep setuid, setgid, and sticky bits.")
        var specialBits = false

        @Flag(help: "Archive Utility's choices: the root entry's mode and times on the folder, a .xip's directory times, ZIP link times, decomposed ZIP names.")
        var archiveUtility = false

        @Flag(help: ".xip with selectors: also check the content's SHA-1 (reads all of it; without selectors it's always checked).")
        var authenticate = false

        @Selectors package var selectors: [String]
        @OptionGroup var matching: Matching

        @OptionGroup var verbosity: Verbosity
        @OptionGroup var storage: Storage
        @OptionGroup var verification: Verification
        @OptionGroup(title: "Credentials") var credentials: Credentials
        @OptionGroup(title: "Tuning") var readTuning: ReadTuning
        @OptionGroup(title: "Tuning") var writeTuning: WriteTuning

        package init() {}

        package func validate() throws {
            if archives.isEmpty { throw ValidationError("No archive given.") }
            if authenticate, !verification.verify { throw ValidationError("--authenticate checks what --no-verify skips.") }
        }

        package func run() async throws {
            var options = ArchiveOptions(resources: .current)
            readTuning.apply(to: &options)
            writeTuning.apply(to: &options)
            options.diskCompression = storage.diskCompression
            options.existingItems = existing.policy
            // An archive's own duplicates as items already there by default: the later replaces the earlier with
            // `--existing replace` (as the command-line tools do), else fails without stopping the rest (as unzip does).
            options.disk.duplicates = duplicates?.policy ?? (existing == .replace ? .keepLast : .fail)
            options.disk.stopsOnFirstFailure = !keepGoing
            options.restoresOwnership = owners
            options.keepsSpecialBits = specialBits
            options.archiveUtility = archiveUtility
            options.authenticatesContent = authenticate
            let run = ArchiveRun(credentials: credentials, verification: verification, verbosity: verbosity, options: options, outputIsProduct: false)
            let command = self
            let destination = FilePath(directory)
            // Selectors: those entries, as `list` shows their names (a folder with what's beneath it).
            let selection = selectors.isEmpty ? nil : EntrySelection(selectors, scope: .subtrees, caseInsensitive: matching.ignoreCase)
            let shown = storage.showsProgress(quiet: verbosity.quiet)
            // Several archives all at once, as `expand` runs them (NativeArchives' admission, on the directory's volume),
            // except that one which may make a path an earlier one makes waits for it to end (`ExtractionTurns`): every
            // result is the one extracting them in turn gives. One archive skips both.
            let several = ArchiveRun.distinct(archives).count > 1
            let admission: ExpansionAdmission? = several ? .shared : nil
            try await run.run(archives, together: true, inTurnsWhereTheyMeet: several) { archive, turn async throws(ArchiveError) -> Bool in
                if command.verbosity.verbose { ArchiveRun.printInfo(archive) }
                // Every format sets the progress's totals itself (ZIP and 7z add their directories' to it).
                let progress = ExtractionProgress()
                var options = run.options
                options.selection = selection
                options.disk.progress = progress
                // The archive's quarantine on everything, as `aa extract` copies it; a `.xip`'s contents get none, as
                // `xip --expand` leaves them.
                let quarantine = !command.storage.quarantine || archive.format == .xip ? nil : Quarantine(strictestOf: archive.volumePaths)
                let name = archive.path.lastComponent?.string ?? archive.path.string
                let started = ContinuousClock.now
                var waited = Duration.zero
                let summary = try await ArchiveRow.around(progress, name: name, verb: .extract, shown: shown) { () async throws(ArchiveError) in
                    if let turn {
                        progress.setStage(.waiting)
                        try await turn.wait(for: archive, options: options)
                        waited = ContinuousClock.now - started
                    }
                    return try await archive.extract(to: destination, quarantine: quarantine, options: options, admission: admission)
                }
                // Which archive an entry is from, when several run at once.
                let from = several ? "\(name): " : ""
                for failure in summary.failures {
                    Console.error("unwrap: \(from)\(failure.path): \(failure.error.message)")
                }
                if shown, summary.failures.isEmpty {
                    // Its own time, the waits (for an earlier archive it meets, and for room) apart.
                    let total = (ContinuousClock.now - started) / .seconds(1)
                    let wait = (waited + summary.waited) / .seconds(1)
                    run.note("unwrap: \(name): extracted to \(destination)\(ArchiveRow.summary(progress.read(), seconds: total - wait, waited: wait))")
                }
                run.report(summary, duplicates: options.disk.duplicates)
                for selector in summary.unmatched {
                    Console.error("unwrap: \(name): \(selector)")
                }
                return summary.failures.isEmpty && summary.unmatched.isEmpty
            }
        }
    }

    /// `unwrap list [-l] ARCHIVE… [-- SELECTOR…]`.
    @DirectParsing
    struct List: AsyncParsableCommand, Sendable {
        package static let configuration = CommandConfiguration(
            commandName: "list",
            _superCommandName: superCommandName,
            abstract: "List each archive's entries.",
            usage: "unwrap list [-l] [<options>] <archives> ... [-- <selectors> ...]",
            discussion: """
            One path a line; with -l, the kind (- file, d directory, l symbolic link, h hard link, ? other), the size, \
            the modification time, and the path (a link's target after ->). Selectors after `--` name the entries to \
            list.
            """
        )

        @Argument(help: "The archives.")
        package var archives: [String] = []

        @Flag(name: .shortAndLong, help: "A long listing: kind, size, time, and path.")
        var long = false

        @Flag(name: .shortAndLong, help: "JSON: one object per entry (path, kind, size, storedSize, modified, mode, target, encrypted; pathBase64 for a name that isn't UTF-8), for jq.")
        var json = false

        @Selectors package var selectors: [String]
        @OptionGroup var matching: Matching

        @OptionGroup var verbosity: Verbosity
        @OptionGroup var verification: Verification
        @OptionGroup(title: "Credentials") var credentials: Credentials
        @OptionGroup(title: "Tuning") var readTuning: ReadTuning

        package init() {}

        package func validate() throws {
            if archives.isEmpty { throw ValidationError("No archive given.") }
            if long, json { throw ValidationError("-l and -j don't go together.") }
        }

        package func run() async throws {
            try await execute()
        }
    }

    /// `unwrap cat ARCHIVE… [-r RANGE] [-a] [--paths-from FILE] [--exec CMD] [-- SELECTOR…]`: declared; the main
    /// session wires it to NativeArchives' contents API.
    @DirectParsing
    struct Cat: AsyncParsableCommand, Sendable {
        package static let configuration = CommandConfiguration(
            commandName: "cat",
            _superCommandName: superCommandName,
            abstract: "Write entries' contents to standard output.",
            usage: "unwrap cat [-r <range>] [-a] [<options>] <archives> ... [-- <selectors> ...]",
            discussion: """
            Each selected entry's bytes, raw, nothing between them, in archive order. Selectors after `--`: paths, or \
            globs matching every entry they fit; each name's first occurrence unless -a. With no selector, an archive \
            of one entry prints it.
            """
        )

        @Argument(help: "The archives.")
        package var archives: [String] = []

        @Option(name: .shortAndLong, help: "Only these bytes of each entry: START:LENGTH, START: to the end, :LENGTH from the start (K, M, G suffixes).")
        package var range: ByteRange?

        @Flag(name: .shortAndLong, help: "Every occurrence of a repeated name, not only the first.")
        var all = false

        @Option(help: "Read selectors from this file, one a line (- for standard input).")
        var pathsFrom: String?

        @Flag(name: [.customShort("0"), .customLong("null")], help: "With --paths-from: the paths end in NUL bytes, not newlines.")
        var null = false

        @Option(help: ArgumentHelp("Hold an entry up to this many bytes until it's checked, writing nothing of it if its check fails (K, M, G suffixes; 0 streams everything).", valueName: "size"), transform: Unwrap.Cat.holdSize)
        var hold = 64 << 20

        @Option(help: "Run `/bin/sh -c CMD` once per entry, its contents on standard input; UNWRAP_ARCHIVE, UNWRAP_PATH, UNWRAP_SIZE, UNWRAP_KIND in its environment.")
        var exec: String?

        @Flag(help: "With --exec: a command that fails doesn't stop the next entries' (the status is still 1).")
        var keepGoing = false

        @Selectors package var selectors: [String]
        @OptionGroup var matching: Matching

        @OptionGroup var verbosity: Verbosity
        @OptionGroup var verification: Verification
        @OptionGroup(title: "Credentials") var credentials: Credentials
        @OptionGroup(title: "Tuning") var readTuning: ReadTuning

        package init() {}

        package func validate() throws {
            if archives.isEmpty { throw ValidationError("No archive given.") }
            if null, pathsFrom == nil { throw ValidationError("-0 goes with --paths-from.") }
            if pathsFrom == "-", [credentials.passwordFile, credentials.keyFile, credentials.recipientKeyFile, credentials.signerKeyFile, credentials.wkmsKeyFile].contains("-") {
                throw ValidationError("--paths-from - and a secret from standard input (-) don't go together.")
            }
        }

        package func run() async throws {
            try await execute()
        }

        /// `--hold`'s size: a count with an optional K, M, or G suffix.
        static func holdSize(_ text: String) throws -> Int {
            guard let range = ByteRange(argument: ":" + text), let length = range.length else { throw ValidationError("--hold takes a size, such as 64M.") }
            return length
        }
    }

    /// `unwrap test [--authenticate] ARCHIVE… [-- SELECTOR…]`.
    @DirectParsing
    struct Test: AsyncParsableCommand, Sendable {
        package static let configuration = CommandConfiguration(
            commandName: "test",
            _superCommandName: superCommandName,
            abstract: "Verify each archive: read and check everything, write nothing.",
            usage: "unwrap test [--authenticate] [<options>] <archives> ... [-- <selectors> ...]",
            discussion: """
            Every entry decoded and its checksums compared; an interruption before everything was checked is a \
            failure, never a clean result. Selectors after `--` name the entries to check. Several archives are read \
            side by side, as cores and memory allow, and reported in the order given; --decoders 1 reads them in turn.
            """
        )

        @Argument(help: "The archives.")
        package var archives: [String] = []

        @Flag(help: ".aea: check the signature and every segment's MAC without decoding.")
        var authenticate = false

        @Selectors package var selectors: [String]
        @OptionGroup var matching: Matching

        @OptionGroup var verbosity: Verbosity
        @OptionGroup var verification: Verification
        @OptionGroup(title: "Credentials") var credentials: Credentials
        @OptionGroup(title: "Tuning") var readTuning: ReadTuning

        package init() {}

        package func validate() throws {
            if archives.isEmpty { throw ValidationError("No archive given.") }
            if authenticate, !verification.verify { throw ValidationError("--authenticate checks what --no-verify skips.") }
            if authenticate, !selectors.isEmpty { throw ValidationError("--authenticate checks the whole archive: no selectors.") }
        }

        package func run() async throws {
            var options = ArchiveOptions(resources: .current)
            readTuning.apply(to: &options)
            // Standard output carries notes only (`-v`): its reader leaving doesn't stop the checks, whose failures set
            // the status.
            let run = ArchiveRun(credentials: credentials, verification: verification, verbosity: verbosity, options: options, outputIsProduct: false)
            let command = self
            let selection = selectors.isEmpty ? nil : EntrySelection(selectors, scope: .subtrees, caseInsensitive: matching.ignoreCase)
            try await run.runReading(archives) { archive async throws(ArchiveError) -> Bool in
                if command.verbosity.verbose { ArchiveRun.printInfo(archive) }
                if command.authenticate { return try await Self.authenticate(archive, run: run) }
                if let selection { return try await command.testSelected(selection, in: archive, run: run) }
                let name = archive.path.lastComponent?.string ?? archive.path.string
                // Interrupted before everything was checked, it throws a cancellation (exit 130), never a list whose
                // unchecked entries would read as intact.
                let failures = try await archive.verify(options: run.options)
                if case let .stream(stream) = archive.reader, stream.isHeaderUnvouched {
                    Console.error("unwrap: \(name): no digest covers the package's header: its names and modes are only parsed")
                }
                if case let .stream(stream) = archive.reader, stream.isPayloadUnvouched {
                    Console.error("unwrap: \(name): no digest covers the package's payload: it was only decoded and parsed")
                }
                if let unchecked = archive.uncheckedMembers { Console.error("unwrap: \(name): \(unchecked)") }
                for failure in failures {
                    Console.error("unwrap: \(name): \(failure)")
                }
                // Not a failure: nothing says it isn't whole, and nothing that it is.
                if failures.isEmpty, let unshown = archive.unshownEnd { Console.error("unwrap: \(name): \(unshown)") }
                return failures.isEmpty
            }
        }

        /// `--authenticate`: an `.aea`'s signature (checked when it opened) and every segment's MAC, nothing decoded.
        private static func authenticate(_ archive: Archive, run: ArchiveRun) async throws(ArchiveError) -> Bool {
            guard case let .appleEncryptedArchive(aea) = archive.reader else {
                throw .option("--authenticate checks an Apple Encrypted Archive (.aea), and this is \(archive.format)")
            }
            let statistics = try await rethrowingAsync(as: { ArchiveError.appleArchive($0) }) { () async throws(AEAError) in
                try await aea.authenticate(options: run.options.read)
            }
            if run.verbosity.verbose {
                Console.out("\(aea.segments.count) segments authenticated (\(statistics.fileBytes) bytes) in \(Int((statistics.seconds * 1_000).rounded())) ms")
            }
            return true
        }
    }

    /// `unwrap info ARCHIVE…`.
    @DirectParsing
    struct Info: AsyncParsableCommand, Sendable {
        package static let configuration = CommandConfiguration(
            commandName: "info",
            _superCommandName: superCommandName,
            abstract: "Print each archive's header."
        )

        // TODO: `-j`, once the header is a structure (today's text has none to emit as JSON).

        @Argument(help: "The archives (after `--` too).")
        package var archives: [String] = []

        @OptionGroup var verbosity: Verbosity
        @OptionGroup var verification: Verification
        @OptionGroup(title: "Credentials") var credentials: Credentials

        package init() {}

        package mutating func validate() throws {
            archives = UnwrapCommand.archives(archives)
            if archives.isEmpty { throw ValidationError("No archive given.") }
        }

        package func run() async throws {
            let run = ArchiveRun(credentials: credentials, verification: verification, verbosity: verbosity, options: ArchiveOptions(resources: .current))
            // Several archives' headers each under its name, as `head` names its files.
            let named = ArchiveRun.distinct(archives).count > 1
            try await run.run(archives) { archive async throws(ArchiveError) -> Bool in
                if named { Console.out("\(archive.path.string):") }
                ArchiveRun.printInfo(archive)
                // A header says nothing of a set's last volumes where only reading what they hold does.
                try await archive.checkEnd()
                return ArchiveRun.reportProblems(of: archive)
            }
        }
    }

    /// `unwrap decrypt ARCHIVE [-o FILE] [-r RANGE]`: an `.aea`'s contents, whatever they are.
    @DirectParsing
    struct Decrypt: AsyncParsableCommand, Sendable {
        package static let configuration = CommandConfiguration(
            commandName: "decrypt",
            _superCommandName: superCommandName,
            abstract: "Decrypt an Apple Encrypted Archive's contents, whatever they are (like `aea decrypt`).",
            discussion: "To the file -o names, else to standard output (through a temporary file when it isn't a regular file)."
        )

        @Argument(help: "The .aea (after `--` too).")
        package var archive: String?

        @Option(name: .shortAndLong, help: "The file to write (default: standard output).")
        var output: String?

        @Option(name: .shortAndLong, help: "Only these bytes: START:LENGTH, START: to the end, :LENGTH from the start (K, M, G suffixes).")
        package var range: ByteRange?

        @Option(help: "With -o, a file already there: fail, replace, or skip.")
        var existing = ExistingItems.fail

        @OptionGroup var verbosity: Verbosity
        @OptionGroup var verification: Verification
        @OptionGroup(title: "Credentials") var credentials: Credentials
        @OptionGroup(title: "Tuning") var readTuning: ReadTuning

        package init() {}

        package mutating func validate() throws {
            let given = UnwrapCommand.archives(archive.map { [$0] } ?? [])
            guard given.count == 1 else { throw ValidationError(given.isEmpty ? "No archive given." : "decrypt takes one archive.") }
            archive = given[0]
            if output == nil || output == "-", existing != .fail { throw ValidationError("--existing goes with -o FILE.") }
        }

        package func run() async throws {
            var options = ArchiveOptions(resources: .current)
            readTuning.apply(to: &options)
            let run = ArchiveRun(credentials: credentials, verification: verification, verbosity: verbosity, options: options)
            let command = self
            try await run.run([archive!]) { archive async throws(ArchiveError) -> Bool in
                guard case let .appleEncryptedArchive(aea) = archive.reader else {
                    throw .option("decrypt reads an Apple Encrypted Archive (.aea), and this is \(archive.format)")
                }
                let range = command.range?.range(within: aea.rootHeader.rawSize)
                // `-o -` is standard output, as no `-o`.
                guard let output = command.output, output != "-" else {
                    return try await Self.decryptToStandardOutput(aea, range: range, options: run.options.read)
                }
                if command.existing == .skip, FileManager.default.fileExists(atPath: output) {
                    run.note("unwrap: \(output) exists: skipped")
                    return true
                }
                _ = try await rethrowingAsync(as: { ArchiveError.appleArchive($0) }) { () async throws(AEAError) in
                    try await aea.decrypt(to: FilePath(output), range: range, overwrite: command.existing == .replace, options: run.options.read)
                }
                return true
            }
        }

        /// The contents on standard output. The decoders write at absolute offsets, so in place only into a regular
        /// file standard output starts at the beginning of, not appending (`> file`, not `>> file` or after a group's
        /// earlier output); its offset is then moved past what was written, for whatever writes next. Otherwise
        /// through an unlinked temporary file, copied out in order.
        // TODO: stream segments in order to standard output once NativeAEA offers a sequential decrypt.
        private static func decryptToStandardOutput(_ aea: AEAArchive, range: Range<Int>?, options: AEAReadOptions) async throws(ArchiveError) -> Bool {
            if standardOutputTakesOffsets {
                // Opening `/dev/fd/1` with `O_TRUNC` truncates to 0, where standard output starts; a failure cuts the
                // file back to what was written in order, never below that start.
                _ = try await rethrowingAsync(as: { ArchiveError.appleArchive($0) }) { () async throws(AEAError) in
                    try await aea.decrypt(to: FilePath("/dev/fd/1"), range: range, overwrite: true, options: options)
                }
                lseek(STDOUT_FILENO, 0, SEEK_END)
                return true
            }
            // Made 0600 by `mkstemp` and unlinked at once: nothing is left on disk however the run ends; the decoders
            // write to it through `/dev/fd/N`.
            let directory = FileManager.default.temporaryDirectory.path(percentEncoded: false)
            var template = Array("\(directory)/unwrap-decrypt-XXXXXX".utf8CString)
            // Unsafe: `mkstemp` fills in the template's NUL-terminated bytes. Safe: the array holds them, valid for the
            // call.
            let descriptor = template.withUnsafeMutableBufferPointer { unsafe mkstemp($0.baseAddress!) }
            guard descriptor >= 0 else { throw .option("can't make a temporary file to decrypt into: \(Self.message(errno))") }
            // Unsafe: the template, NUL-terminated by `mkstemp`, as a C string to `unlink`. Safe: valid for the call.
            _ = template.withUnsafeBufferPointer { unsafe unlink($0.baseAddress!) }
            defer { close(descriptor) }
            _ = try await rethrowingAsync(as: { ArchiveError.appleArchive($0) }) { () async throws(AEAError) in
                try await aea.decrypt(to: FilePath("/dev/fd/\(descriptor)"), range: range, overwrite: true, options: options)
            }
            var buffer = [UInt8](repeating: 0, count: 1 << 20)
            var offset: off_t = 0
            while Console.outputFailure == nil {
                if Task.isCancelled { throw .cancelled }
                // Unsafe: `pread` fills the buffer. Safe: within its count.
                let count = buffer.withUnsafeMutableBytes { unsafe pread(descriptor, $0.baseAddress, $0.count, offset) }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw .option("reading the decrypted contents back: \(Self.message(errno))")
                }
                if count == 0 { break }
                offset += off_t(count)
                Console.out(bytes: buffer.span.bytes.extracting(0..<count))
            }
            return true
        }

        /// Whether standard output is a regular file at offset 0, not appending: where writes at absolute offsets land
        /// where a sequential writer's would.
        private static var standardOutputTakesOffsets: Bool {
            var status = stat()
            // Unsafe: `fstat` fills a local. Safe: valid for the call.
            guard unsafe fstat(STDOUT_FILENO, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return false }
            let flags = fcntl(STDOUT_FILENO, F_GETFL)
            return flags >= 0 && flags & O_APPEND == 0 && lseek(STDOUT_FILENO, 0, SEEK_CUR) == 0
        }

        /// `errno`'s message.
        private static func message(_ errorNumber: Int32) -> String {
            // Unsafe: `strerror`'s C string. Safe: a static message, read at once.
            unsafe String(cString: strerror(errorNumber))
        }
    }
}
