import ArchiveCommandLine
import ArgumentParser
import Bytes
import Disk
import Foundation
import NativeArchives

// `cat` and `list` over NativeArchives' contents API (NativeArchives/ARCHITECTURE.md, "`cat`'s output and integrity"
// and "Selection"): a catalog, a selection, and reads into a sink writing standard output.

extension Unwrap.Cat {
    func execute() async throws {
        var options = ArchiveOptions(resources: .current)
        readTuning.apply(to: &options)
        let run = ArchiveRun(credentials: credentials, verification: verification, verbosity: verbosity, options: options)
        let selection = try selection()
        // `--exec`'s children are waited for: an ignored `SIGCHLD`, inherited from the parent, would reap them first
        // (`waitpid` failing with `ECHILD`, every status read as 0).
        if exec != nil { signal(SIGCHLD, SIG_DFL) }
        let range = range.map { range in range.start..<(range.length.map { range.start + $0 } ?? Int.max) }
        let command = self
        try await run.run(archives) { archive async throws(ArchiveError) -> Bool in
            let name = archive.path.lastComponent?.string ?? archive.path.string
            var contentOptions = ContentOptions(resources: run.options.resources)
            contentOptions.verifies = run.verify
            contentOptions.decoders = command.readTuning.decoders
            let entries: ContentRequest.Entries
            if let selection {
                entries = .selection(selection)
            } else {
                // No selector: an archive of one file prints it (a Mac encoding's data fork beside its resource fork).
                let catalog = try await archive.catalog(options: contentOptions)
                let files = catalog.indices.filter { catalog.kinds[$0] == .file && !catalog[$0].path.description.hasSuffix("/..namedfork/rsrc") }
                guard files.count == 1 else {
                    _ = ArchiveRun.reportProblems(of: archive)
                    Console.error("unwrap: \(name): \(catalog.count) entries: name the ones to print after -- (unwrap list shows them)")
                    return false
                }
                entries = .items(files, of: catalog)
            }
            let destination: EntryDestination = command.exec.map { .command($0, archive: archive.path.string) } ?? .standardOutput
            var sink = OutputSink(holdLimit: command.hold, verbose: command.verbosity.verbose, archiveName: name, destination: destination, keepsGoing: command.keepGoing)
            let result: ContentReadResult
            do throws(ArchiveError) {
                result = try await archive.read(
                    ContentRequest(entries, range: range, occurrence: command.all ? .all : .first), options: contentOptions, into: &sink
                )
            } catch {
                sink.abandon()
                throw error
            }
            sink.abandon()
            // Stopped early (standard output's reader left), what wasn't reached is unknown, not missing.
            for selector in result.stoppedEarly ? [] : result.unmatched {
                Console.error("unwrap: \(name): \(selector)")
            }
            // (Its reader left: quietly, as any other read.)
            return (result.stoppedEarly || ArchiveRun.reportProblems(of: archive)) && !sink.failed && (result.stoppedEarly || result.unmatched.isEmpty)
        }
    }

    /// The selectors after `--`, and `--paths-from`'s names (never globs); `nil` without any.
    func selection() throws -> EntrySelection? {
        let paths = selectors.map { ArchivePath($0) }
        let named = try pathsFrom.map { try Self.names(from: $0, separator: null ? 0 : 0x0A) } ?? []
        guard !paths.isEmpty || !named.isEmpty else { return nil }
        return EntrySelection(paths: paths, literalPaths: named, scope: .entries, caseInsensitive: matching.ignoreCase)
    }

    /// The names in `file` (`-`: standard input), one per `separator`-ended line: as given, or a line `base64:…` a
    /// name's bytes (``Unwrap/List``'s `pathBase64`). Empty lines are skipped.
    static func names(from file: String, separator: UInt8) throws -> [ArchivePath] {
        let data: Data
        do {
            data = file == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: URL(filePath: file))
        } catch {
            throw ValidationError("Can't read --paths-from \(file): \(error.localizedDescription)")
        }
        let prefix = Array("base64:".utf8)
        var names: [ArchivePath] = []
        for line in data.split(separator: separator, omittingEmptySubsequences: true) {
            var line = line[...]
            if separator == 0x0A, line.last == 0x0D { line = line.dropLast() }
            guard !line.isEmpty else { continue }
            if line.starts(with: prefix) {
                guard let bytes = Data(base64Encoded: Data(line.dropFirst(prefix.count))) else {
                    throw ValidationError("--paths-from \(file): a base64: line that isn't base64")
                }
                names.append(ArchivePath(bytes: bytes))
            } else {
                names.append(ArchivePath(bytes: line))
            }
        }
        return names
    }
}

/// `cat`'s sink: each entry's bytes on standard output, or to its own run of `--exec`'s command. An entry up to
/// `holdLimit` bytes is held until checked and given only if its check didn't fail (in `unwrap cat … | jq`, the
/// pipeline's status is jq's: a damaged entry must not give a plausible answer; with `--exec`, the command doesn't run);
/// a larger one streams, its failure reported after its bytes.
struct OutputSink: ContentSink {
    let holdLimit: Int
    let verbose: Bool
    let archiveName: String
    let destination: EntryDestination
    /// With `--exec`: whether a command's failure lets the next entries' run (`--keep-going`).
    let keepsGoing: Bool
    /// Whether an entry failed its check, had no contents, couldn't be given, or its command failed.
    private(set) var failed = false
    private var held: [UInt8] = []
    private var holding = false
    private var streamed = false
    private var item: ArchiveItem?
    private var command: EntryCommand?
    /// The current entry's command couldn't be started or written to: its bytes are dropped.
    private var commandBroken = false

    init(holdLimit: Int, verbose: Bool, archiveName: String, destination: EntryDestination = .standardOutput, keepsGoing: Bool = false) {
        self.holdLimit = holdLimit
        self.verbose = verbose
        self.archiveName = archiveName
        self.destination = destination
        self.keepsGoing = keepsGoing
    }

    /// Stops once standard output is closed (its reader went away: the run then ends quietly).
    private var flow: ContentFlow { Console.outputFailure == nil ? .continue : .stop }

    mutating func begin(_ item: ArchiveItem) -> ContentFlow {
        self.item = item
        held.removeAll(keepingCapacity: true)
        // An unknown size (a lone compressed file's) is held until it passes the limit.
        holding = holdLimit > 0 && (item.size ?? 0) <= holdLimit
        streamed = false
        commandBroken = false
        return flow
    }

    mutating func piece(_ bytes: RawSpan) -> ContentFlow {
        if holding {
            if held.count + bytes.byteCount <= holdLimit {
                // Unsafe: the piece's bytes, copied within the call.
                bytes.withUnsafeBytes { unsafe held.append(contentsOf: $0) }
                return .continue
            }
            // Past the limit: what's held goes out, and the rest streams.
            holding = false
            giveHeld()
        }
        give(bytes)
        return flow
    }

    mutating func end(_ item: ArchiveItem, verification: NativeArchives.Verification) -> ContentFlow {
        defer {
            held.removeAll(keepingCapacity: true)
            self.item = nil
        }
        switch verification {
        case let .failed(error):
            failed = true
            let given = streamed ? "its bytes were given before the check" : "nothing of it given"
            Console.error("unwrap: \(archiveName): \(item.path): \(error.message) (\(given))")
            // A command already given part of it is ended: it mustn't take a damaged entry as whole.
            stopCommand()
            return flow
        case .unchecked(.noContents):
            failed = true
            let what = switch item.kind {
            case .directory: "is a directory"
            case .symbolicLink, .hardLink: "is a link to nothing in the archive"
            case .file, .other: "has no contents"
            }
            Console.error("unwrap: \(archiveName): \(item.path) \(what)")
            return flow
        case let .unchecked(reason):
            if verbose { Console.error("unwrap: \(archiveName): \(item.path): not checked (\(reason))") }
        case .checked:
            break
        }
        giveHeld()
        guard case .command = destination else { return flow }
        // An empty entry's command runs too, with nothing on its input.
        if command == nil, !commandBroken { startCommand() }
        guard command != nil else { return keepsGoing ? flow : .stop }
        let status = finishCommand()
        guard status != 0 else { return flow }
        // Ended by `SIGPIPE`: the commands share unwrap's standard output, whose reader went away (`| head`). The run
        // ends quietly, as when unwrap's own write gets `EPIPE`.
        if status == 128 + SIGPIPE, EntryCommand.outputIsBroken { return .stop }
        failed = true
        Console.error("unwrap: \(archiveName): \(item.path): the command \(status > 128 ? "ended by signal \(status - 128)" : "exited \(status)")")
        return keepsGoing ? flow : .stop
    }

    private mutating func giveHeld() {
        guard !held.isEmpty else { return }
        let bytes = held
        bytes.withUnsafeBytes { buffer in
            // Unsafe: the held bytes, given within the call.
            unsafe give(RawSpan(_unsafeBytes: buffer))
        }
        held.removeAll(keepingCapacity: true)
    }

    private mutating func give(_ bytes: RawSpan) {
        streamed = true
        switch destination {
        case .standardOutput:
            Console.out(bytes: bytes)
        case .command:
            if command == nil, !commandBroken { startCommand() }
            guard command != nil else { return }
            do throws(EntryCommandError) {
                try command!.write(bytes)
            } catch {
                Console.error("unwrap: \(archiveName): \(item?.path.description ?? ""): \(error.message)")
                failed = true
                commandBroken = true
                stopCommand()
            }
        }
    }

    private mutating func startCommand() {
        guard case let .command(text, archive) = destination, let item else { return }
        let kind = switch item.kind {
        case .file: "file"
        case .directory: "directory"
        case .symbolicLink: "symbolicLink"
        case .hardLink: "hardLink"
        case .other: "other"
        }
        var environment: [(name: String, value: [UInt8])] = [
            ("UNWRAP_ARCHIVE", Array(archive.utf8)), ("UNWRAP_PATH", [UInt8](copying: item.path.bytes)), ("UNWRAP_KIND", Array(kind.utf8)),
        ]
        if let size = item.size { environment.append(("UNWRAP_SIZE", Array(String(size).utf8))) }
        do throws(EntryCommandError) {
            command = try EntryCommand(text, environment: environment)
        } catch {
            Console.error("unwrap: \(archiveName): \(item.path): \(error.message)")
            failed = true
            commandBroken = true
        }
    }

    private mutating func finishCommand() -> Int32 {
        guard var running = command else { return 0 }
        command = nil
        return running.finish()
    }

    /// Ends the current entry's command, if one runs, and waits for it.
    private mutating func stopCommand() {
        guard var running = command else { return }
        command = nil
        running.stop()
    }

    /// After a read that threw or stopped: no command is left running (it would take a cut-off entry as whole after
    /// unwrap exits).
    mutating func abandon() {
        stopCommand()
    }
}

extension Unwrap.List {
    func execute() async throws {
        var options = ArchiveOptions(resources: .current)
        readTuning.apply(to: &options)
        let run = ArchiveRun(credentials: credentials, verification: verification, verbosity: verbosity, options: options)
        let selection = selectors.isEmpty ? nil : EntrySelection(selectors, scope: .subtrees, caseInsensitive: matching.ignoreCase)
        let command = self
        try await run.run(archives) { archive async throws(ArchiveError) -> Bool in
            if command.verbosity.verbose { ArchiveRun.printInfo(archive, onStandardError: command.json) }
            let name = archive.path.lastComponent?.string ?? archive.path.string
            var contentOptions = ContentOptions(resources: run.options.resources)
            contentOptions.verifies = run.verify
            contentOptions.decoders = command.readTuning.decoders
            let catalog = try await archive.catalog(options: contentOptions)
            var matched = [Bool](repeating: false, count: selection?.selectors.count ?? 0)
            let zone = TimeZoneRules.current
            // Gathered into 64 KiB writes, flushed however the listing ends.
            let lines = Console.Lines()
            defer { lines.flush() }
            for item in catalog where item.path.count > 0 {
                if let selection {
                    guard let selector = selection.matchMatchingSelector(item.path) else { continue }
                    matched[selector] = true
                }
                if command.json {
                    lines.append(Self.jsonLine(item, archive: command.archives.count > 1 ? name : nil))
                } else if command.long {
                    lines.append(Self.longLine(item, zone: zone))
                } else {
                    lines.append(item.kind == .directory ? "\(item.path)/" : item.path.description)
                }
                if Console.outputFailure != nil { break }
            }
            var found = true
            for (selector, wasMatched) in zip(selection?.selectors ?? [], matched) where !wasMatched {
                Console.error("unwrap: \(name): no entry “\(selector)”")
                found = false
            }
            // After what's known of it.
            lines.flush()
            return (Console.outputFailure != nil || ArchiveRun.reportProblems(of: archive)) && found
        }
    }

    /// `-l`'s line: the kind, the size, the modification time, and the path (a link's target after `->`).
    static func longLine(_ item: ArchiveItem, zone: TimeZoneRules) -> String {
        let kind = switch item.kind {
        case .file: "-"
        case .directory: "d"
        case .symbolicLink: "l"
        case .hardLink: "h"
        case .other: "?"
        }
        let size = item.size.map(String.init) ?? "?"
        let padded = String(repeating: " ", count: max(0, 12 - size.count)) + size
        let time = item.modificationTime.map { ListingTime.text($0, in: zone) } ?? String(repeating: " ", count: 16)
        let target = item.linkTarget.map { " -> \($0)" } ?? ""
        return "\(kind) \(padded)  \(time)  \(item.path)\(item.kind == .directory ? "/" : "")\(target)"
    }

    /// `-j`'s line: one JSON object per entry (jq reads the stream). A name that isn't UTF-8 is given as text with
    /// U+FFFD for the bytes that aren't, and whole in `pathBase64`, which `cat --paths-from` takes back as
    /// `base64:…`.
    static func jsonLine(_ item: ArchiveItem, archive: String?) -> String {
        var line = "{"
        if let archive { line += "\"archive\":\(jsonString(archive))," }
        line += "\"path\":\(jsonString(item.path.description))"
        if item.path.validatedString == nil {
            // Unsafe: the name's bytes, read within the call.
            let bytes = item.path.bytes.withUnsafeBytes { unsafe Data($0) }
            line += ",\"pathBase64\":\"\(bytes.base64EncodedString())\""
        }
        let kind = switch item.kind {
        case .file: "file"
        case .directory: "directory"
        case .symbolicLink: "symbolicLink"
        case .hardLink: "hardLink"
        case .other: "other"
        }
        line += ",\"kind\":\"\(kind)\""
        if let size = item.size { line += ",\"size\":\(size)" }
        if let stored = item.storedSize { line += ",\"storedSize\":\(stored)" }
        if let time = item.modificationTime {
            let date = Date(timeIntervalSince1970: Double(time.seconds) + Double(time.nanoseconds) / 1e9)
            line += ",\"modified\":\"\(date.formatted(.iso8601))\""
        }
        if let mode = item.mode { line += ",\"mode\":\"0\(String(mode, radix: 8))\"" }
        if let target = item.linkTarget { line += ",\"target\":\(jsonString(target.description))" }
        if item.isEncrypted { line += ",\"encrypted\":true" }
        return line + "}"
    }

    /// `text` as a JSON string: quotes, backslashes, and control characters escaped.
    static func jsonString(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                result += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

extension Unwrap.Test {
    /// The selected entries (folders with what's under them) read and checked, nothing written; each failure on
    /// standard error, entries without a check noted with `-v`.
    func testSelected(_ selection: EntrySelection, in archive: Archive, run: ArchiveRun) async throws(ArchiveError) -> Bool {
        let name = archive.path.lastComponent?.string ?? archive.path.string
        var options = ContentOptions(resources: run.options.resources)
        options.verifies = run.verify
        options.decoders = readTuning.decoders
        var sink = CheckingSink(verbose: verbosity.verbose, archiveName: name)
        // A link's data is checked where it is (a hard link's data entry, a symbolic link's target), each entry once.
        let result = try await archive.read(ContentRequest(.selection(selection), followsLinks: true), options: options, into: &sink)
        for selector in result.unmatched {
            Console.error("unwrap: \(name): \(selector)")
        }
        if verbosity.verbose { Console.error("unwrap: \(name): \(sink.checked) checked, \(sink.unchecked) without a check") }
        return ArchiveRun.reportProblems(of: archive) && sink.failures == 0 && result.unmatched.isEmpty
    }
}

/// `test`'s sink: every byte decoded (that's what checks it) and dropped.
struct CheckingSink: ContentSink {
    let verbose: Bool
    let archiveName: String
    private(set) var checked = 0
    private(set) var unchecked = 0
    private(set) var failures = 0

    init(verbose: Bool, archiveName: String) {
        self.verbose = verbose
        self.archiveName = archiveName
    }

    mutating func begin(_: ArchiveItem) -> ContentFlow {
        .continue
    }

    mutating func piece(_: RawSpan) -> ContentFlow {
        .continue
    }

    mutating func end(_ item: ArchiveItem, verification: NativeArchives.Verification) -> ContentFlow {
        switch verification {
        case .checked:
            checked += 1
        case let .failed(error):
            failures += 1
            Console.error("unwrap: \(archiveName): \(item.path): \(error.message)")
        case .unchecked(.noContents):
            break
        case let .unchecked(reason):
            unchecked += 1
            if verbose { Console.error("unwrap: \(archiveName): \(item.path): not checked (\(reason))") }
        }
        return .continue
    }
}
