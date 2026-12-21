import ArchiveCommandLine
import ArgumentParser
import Foundation

/// One unarchiver for every format `NativeArchives` reads: ZIP, 7z, RAR, StuffIt, Apple Archive (`.aar`), Apple
/// Encrypted Archive (`.aea`), `.xip`, XAR, tar, cpio, compressed files, and the classic Mac encodings. A subcommand
/// for each thing to do (`expand`, the default, as Archive Utility and the Unwrap app expand; `extract`, `list`, `cat`,
/// `test`, `info`, `decrypt`), selectors after `--` (`NativeArchives/ARCHITECTURE.md`, section 3).
///
/// A library, so the package's `unwrap` executable and the copy the Unwrap app embeds (its own Xcode target) run the
/// same command: each is an `@main` type whose async `main()` calls ``main()``.
public struct Unwrap: AsyncParsableCommand, Sendable { // Sendable: implicit only for internal types; `run` captures it
    public static let configuration = CommandConfiguration(
        commandName: "unwrap",
        abstract: "Expand, extract, list, read, and verify archives: ZIP, 7z, RAR, StuffIt (.sit, .sea, .sitx), Apple Archive (.aar), Apple Encrypted Archive (.aea), xip (.xip), XAR (.xar), tar, cpio, compressed files (.gz, .bz2, .xz, .zst, .lzma, .lz, .br), and MacBinary, BinHex, uuencode, and AppleSingle.",
        discussion: """
        `unwrap ARCHIVE…` expands each archive beside itself, as Archive Utility does. Options go after the \
        subcommand's name (`unwrap list -l X.zip`); to expand a file named like a subcommand, `unwrap expand list`. \
        list, extract, cat, and test take selectors after `--`: the entries to act on.

        Exit status: 0 success, 1 a failure, 64 a usage error, 130 interrupted. Ctrl-C stops, then waits while what a \
        stopped or failed expansion made is removed; a second Ctrl-C exits at once (what's left, hidden, is removed by \
        the next expansion in that folder). A reader of standard output that goes away (`| head`) ends the work \
        quietly.
        """,
        version: "unwrap \(UnwrapVersion.version) (\(UnwrapVersion.build))",
        subcommands: [Expand.self, Extract.self, List.self, Cat.self, Test.self, Info.self, Decrypt.self],
        defaultSubcommand: Expand.self
    )

    public init() {}

    /// Parses the process's arguments and runs: argument-parser's `main(_:)` on the arguments before the first `--`,
    /// the rest bound as the selectors (``CommandLineSplit``). Reachable with `import UnwrapCommand` alone (under
    /// `MemberImportVisibility`, a caller would otherwise import ArgumentParser too, which the app's tool target doesn't
    /// link directly).
    public static func main() async {
        await main(nil)
    }

    /// argument-parser's `main(_:)` (parse, run, exit with its error handling), with `arguments` (`nil`: the process's)
    /// split at `--` and the split bound around the parse and the run. Shadows argument-parser's own, whose parse
    /// wouldn't see the split.
    public static func main(_ arguments: [String]?) async {
        // A closed standard output is an `EPIPE` to see, not a signal ending the process: the work is cancelled where
        // standard output is the product (`ArchiveRun`), and the tool exits quietly.
        signal(SIGPIPE, SIG_IGN)
        let split = CommandLineSplit(arguments ?? Array(CommandLine.arguments.dropFirst()))
        await CommandLineContext.$bound.withValue(split) {
            do {
                var command = try parseAsRoot(split.arguments)
                if var command = command as? any AsyncParsableCommand {
                    try await command.run()
                } else {
                    try command.run()
                }
                reportDroppedLines()
            } catch {
                reportDroppedLines()
                exit(withError: error)
            }
        }
    }

    /// argument-parser's `parseAsRoot(_:)` with `arguments` split at `--` and the selectors bound for the parse (when
    /// a caller hasn't bound them already). Shadows argument-parser's own.
    ///
    /// - Throws: ArgumentParser's error for arguments the command line refuses.
    public static func parseAsRoot(_ arguments: [String]?) throws -> any ParsableCommand {
        let root: any ParsableCommand.Type = Unwrap.self
        if let bound = CommandLineContext.bound, arguments == bound.arguments {
            return try root.parseAsRoot(arguments)
        }
        return try CommandLineContext.withSplit(arguments ?? Array(CommandLine.arguments.dropFirst())) { parsed in
            try root.parseAsRoot(parsed)
        }
    }

    /// `arguments` parsed and validated as the command line would be, split at `--` the same way (for tests, which
    /// don't import ArgumentParser).
    ///
    /// - Throws: ArgumentParser's error for arguments the command line refuses (``failure(for:)`` gives its text).
    package static func parsed(_ arguments: [String]) throws -> any ParsableCommand {
        try parseAsRoot(arguments)
    }

    /// With `UNWRAP_REPORT_DROPPED_LINES` set, how many lines a listing gave after standard output closed, on standard
    /// error: the tests' evidence that a walk stopped when its reader went away.
    private static func reportDroppedLines() {
        // Unsafe: `getenv`'s string, only tested for presence. Safe: read once, no thread changes the environment.
        guard unsafe getenv("UNWRAP_REPORT_DROPPED_LINES") != nil else { return }
        Console.error("unwrap: dropped lines: \(Console.droppedLineCount.load(ordering: .relaxed))")
    }

    /// The text argument-parser prints for `error`, and the exit status it exits with.
    package static func failure(for error: any Error) -> (message: String, status: Int32) {
        (fullMessage(for: error), exitCode(for: error).rawValue)
    }

    /// Subcommands' names (and `help`), which a first archive of the default subcommand can't be unless `expand` was
    /// named.
    /// (A literal: `configuration.subcommands.compactMap(\.configuration.commandName)` crashes Xcode 27.3's SILGen.)
    static let subcommandNames: Set<String> = ["expand", "extract", "list", "cat", "test", "info", "decrypt", "help"]
}
