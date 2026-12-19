import ArchiveCommandLine
import ArgumentParser
import Bytes
import Disk
import Foundation
import NativeAEA
import NativeArchives
#if canImport(FoundationNetworking)
import FoundationNetworking // Linux's `URLSession`
#endif

/// One unarchiver for every format `NativeArchives` reads: ZIP, 7z, RAR, Apple Archive (`.aar`), Apple Encrypted
/// Archive (`.aea`), `.xip`, tar, cpio, compressed files, and the classic Mac encodings. Without `-d`, each archive is
/// expanded beside itself as Archive Utility (and the Unwrap app) expands it; with `-d`, into that directory, as
/// `aa extract -d` does. (It replaces NativeAEA's `nunarchiver`, and was `nunarchive` until 2026-12-11; nunzip stays
/// Info-ZIP's `unzip` for ZIP.)
///
/// A library, so the package's `unwrap` executable and the copy the Unwrap app embeds (its own Xcode target) run the
/// same command: each is an `@main` type whose async `main()` calls ``main()``.
public struct Unwrap: AsyncParsableCommand, Sendable { // Sendable: implicit only for internal types; `run` captures it
    public static let configuration = CommandConfiguration(
        commandName: "unwrap",
        abstract: "Expand, extract, list, and verify archives: ZIP, 7z, RAR, StuffIt (.sit, .sea, .sitx), Apple Archive (.aar), Apple Encrypted Archive (.aea), xip (.xip), XAR (.xar), tar, cpio, compressed files (.gz, .bz2, .xz, .zst, .lzma, .lz, .br), and MacBinary, BinHex, uuencode, and AppleSingle.",
        discussion: """
        Without -d, each archive is expanded beside itself as Archive Utility expands it: one top-level item moved out, \
        several in a folder named after the archive, the archive's quarantine on everything. With -d, into that \
        directory, failing on items already there unless --overwrite.

        Exit status: 0 success, 1 a failure, 64 a usage error, 130 interrupted. Ctrl-C stops, then waits while what a \
        stopped or failed expansion made is removed; a second Ctrl-C exits at once (what's left, hidden, is removed by \
        the next expansion in that folder).
        """
    )

    @Argument(help: "The archives.")
    var archives: [String]

    @Option(name: [.customShort("d"), .long], help: "Extract into this directory instead of expanding beside the archive.")
    var directory: String?

    @Flag(name: [.customShort("l"), .long], help: "List the entries.")
    var list = false

    @Flag(name: [.customShort("t"), .long], help: "Verify the archive: read and check everything, write nothing.")
    var test = false

    @Flag(name: .long, help: ".aea: check the signature and every segment's MAC without decoding (-t checks everything).")
    var authenticate = false

    @Flag(name: .long, help: "Print the archive's header only.")
    var info = false

    @Flag(name: [.customShort("v"), .long], help: "Print what was extracted, with timings.")
    var verbose = false

    @Flag(name: .long, help: "Show the extraction's progress on standard error.")
    var progress = false

    @Flag(name: .long, help: "Replace existing items (with -d) or the output file (with -o); expanding beside the archive never replaces anything.")
    var overwrite = false

    @Flag(name: .long, help: "Don't copy the archive's quarantine attribute onto what's extracted.")
    var noQuarantine = false

    @Option(name: .long, help: "The password (an encrypted ZIP or 7z; an .aea of profile 5). Omit it to be asked.")
    var password: String?

    @Option(name: .long, help: "A file holding the password; trailing newlines are dropped.")
    var passwordFile: String?

    @Option(name: .long, help: ".aea profiles 1, 2: the symmetric key, hex, `hex:…`, or `base64:…`.")
    var key: String?

    @Option(name: .long, help: ".aea profiles 1, 2: a file holding the symmetric key's bytes.")
    var keyFile: String?

    @Option(name: .long, help: ".aea profiles 3, 4: the recipient's P-256 private key, PEM.")
    var recipientPriv: String?

    @Option(name: .long, help: ".aea: a P-256 public key (PEM or X9.63) to verify the signature with, instead of the archive's certificate chain.")
    var signPub: String?

    @Flag(name: .long, help: ".aea and .xip: use the archive's certificate chain without evaluating its trust.")
    var untrustedChain = false

    @Option(name: .long, help: "IPSW disk images (.aea): the PEM private key that opens the key in the archive's auth data (WKMS).")
    var fcsKey: String?

    @Flag(name: .long, help: "IPSW disk images (.aea): download that private key from the URL in the archive's auth data (Apple's server).")
    var fetchKey = false

    @Option(name: [.customShort("o"), .long], help: ".aea: decrypt the contents to this file, whatever they are (like `aea decrypt`), instead of extracting.")
    var output: String?

    @Option(name: .long, help: "With --output: the first byte of the contents to write.")
    var rangeOffset: Int?

    @Option(name: .long, help: "With --output: how many bytes of the contents to write.")
    var rangeSize: Int?

    @Flag(name: .long, help: "Skip checking .aea segment MACs and checksums, and a .xip's signature (as `xip --expand` does).")
    var noVerify = false

    // The defaults' rules are in the help; argument-parser adds this machine's values.
    @Option(name: .long, help: "Decoded at once, one task each: the Apple formats' segments (default: one per active core), RAR's streams and 7z's folders (default: one per writer), ZIP's entries when verifying (default: one per active core).")
    var decodeThreads: Int?

    @Option(name: .long, help: "Writers in file system calls at once: a quarter of the performance cores, 2 to 5.")
    var fileSystemWidth = DiskDefaults.fileSystemWidth

    @Option(name: .long, help: "Threads in the passes after the writers (hard links, copies, metadata, directories): the performance cores of one cluster.")
    var passWidth = DiskDefaults.passWidth

    @Option(name: .long, help: "Writers (tasks) compressing and writing files: one per performance core.")
    var writerThreads = DiskDefaults.writers

    @Option(name: .long, help: "Decoded segments held beyond one per decoder and writer: 8 extracting, twice the decode threads verifying, listing, or decrypting.")
    var extraBuffers: Int?

    @Option(name: .long, help: "How segments are read: positioned reads or a mapping.")
    var input = SegmentInput.read

    @Option(
        name: .long,
        help: ArgumentHelp(
            "How files are stored: as the archive asks, uncompressed, or APFS-compressed with a codec.",
            discussion: """
            archived (the default): APFS-compressed as the archive asks, as aa extract and xip --expand write them. \
            none: uncompressed, the fastest. Or every file compressed where it saves space, from the fastest to the \
            smallest: lzbitmap, lzfse, zlib (Xcode: 7.4 s and 4.2 GB, 7.6 s and 3.9 GB, 8.5 s and 3.86 GB, against \
            4.9 s and 10.7 GB uncompressed). Also lzvn, and zlib1 through zlib9 (zlib is zlib6; 9 is slower for no \
            more space).
            """
        )
    )
    var diskCompression = DiskCompressionMode.archived

    public init() {}

    /// Parses the process's arguments and runs: argument-parser's `main()`, reachable with `import UnwrapCommand` alone
    /// (under `MemberImportVisibility`, a caller would otherwise import ArgumentParser too, which the app's tool target
    /// doesn't link directly).
    public static func main() async {
        await main(nil)
    }

    /// `arguments` parsed and validated as the command line would be (for tests, which don't import ArgumentParser).
    ///
    /// - Throws: ArgumentParser's error for arguments the command line refuses.
    package static func parsed(_ arguments: [String]) throws -> Unwrap {
        try parse(arguments)
    }

    /// The most decode or writer threads asked for: far past any machine's cores, and far below where counts derived
    /// from them (buffers, batch targets) overflow.
    static let maximumThreads = 4096

    public func validate() throws {
        guard !archives.isEmpty else { throw ValidationError("No archive given.") }
        guard (decodeThreads ?? 1) >= 1, writerThreads >= 1, fileSystemWidth >= 1, passWidth >= 1 else {
            throw ValidationError("--decode-threads, --writer-threads, --file-system-width, and --pass-width must be at least 1.")
        }
        guard (decodeThreads ?? 1) <= Self.maximumThreads, writerThreads <= Self.maximumThreads, passWidth <= Self.maximumThreads else {
            throw ValidationError("--decode-threads, --writer-threads, and --pass-width can be at most \(Self.maximumThreads).")
        }
        guard (extraBuffers ?? 0) >= 0 else { throw ValidationError("--extra-buffers can't be negative.") }
        if rangeOffset.map({ $0 < 0 }) == true || rangeSize.map({ $0 < 0 }) == true {
            throw ValidationError("--range-offset and --range-size can't be negative.")
        }
        if let rangeOffset, let rangeSize, rangeOffset.addingReportingOverflow(rangeSize).overflow {
            throw ValidationError("--range-offset plus --range-size is too large.")
        }
        if output != nil, archives.count > 1 { throw ValidationError("--output takes one archive.") }
        if [list, test, authenticate, info, output != nil].filter(\.self).count > 1 {
            throw ValidationError("Choose one of -l, -t, --authenticate, --info, and -o.")
        }
        // Options that would be ignored, refused instead.
        if directory != nil, list || test || authenticate || info || output != nil {
            throw ValidationError("-d extracts: it doesn't go with -l, -t, --authenticate, --info, or -o.")
        }
        if authenticate, noVerify { throw ValidationError("--authenticate checks what --no-verify skips.") }
        if output == nil, rangeOffset != nil || rangeSize != nil { throw ValidationError("--range-offset and --range-size go with -o.") }
        if overwrite, directory == nil, output == nil {
            throw ValidationError("--overwrite goes with -d or -o (expanding beside the archive never replaces anything).")
        }
        if noQuarantine, list || test || authenticate || info || output != nil { throw ValidationError("--no-quarantine goes with extracting.") }
    }

    public func run() async throws {
        // The work runs in a task of its own at `.userInitiated` (`Interrupts.run`: its child tasks, decoders and
        // writers, inherit it). Ctrl-C cancels it; a second exits at once.
        let command = self
        let status = await Interrupts.run { @concurrent () async -> Int32 in
            var status: Int32 = 0
            for path in command.archives {
                if Task.isCancelled { break }
                if await !command.process(FilePath(path)) { status = 1 }
            }
            return status
        } then: {
            // A failed or stopped expansion's tree is removed in the background: waited for, or it's left hidden beside
            // the archive (gigabytes, for a `.xip`) until the next expansion there sweeps it.
            if ArchiveExpansion.hasPendingRemovals {
                if Interrupts.wasInterrupted { Console.error("unwrap: removing what was extracted (Ctrl-C again to leave it)") }
                await ArchiveExpansion.waitForRemovals()
            }
        }
        if status != 0 { throw ExitCode(status) }
    }

    // MARK: One archive

    /// Does what the options ask with one archive, reporting on standard error; `false` if it failed.
    private func process(_ path: FilePath) async -> Bool {
        let name = path.lastComponent?.string ?? path.string
        do throws(ArchiveError) {
            return try await withArchive(path) { archive async throws(ArchiveError) -> Bool in
                if directory == nil, !list, !test, !authenticate, !info, output == nil {
                    try await expand(archive)
                    return true
                }
                if info || verbose { printInfo(archive) }
                if info { return true }
                if let output { return try await decrypt(archive, to: FilePath(output)) }
                if authenticate { return try await authenticateSegments(archive) }
                if list {
                    // Gathered into 64 KiB writes, flushed however the listing ends (an error after some entries too).
                    let lines = Console.Lines()
                    defer { lines.flush() }
                    try await archive.list(options: options) { lines.append($0.path) }
                    return true
                }
                if test {
                    // Interrupted before everything was checked, it throws a cancellation (exit 130), never a list
                    // whose unchecked entries would read as intact.
                    let failures = try await archive.verify(options: options)
                    for failure in failures {
                        Console.error("unwrap: \(name): \(failure)")
                    }
                    return failures.isEmpty
                }
                return try await extract(archive, into: FilePath(directory!))
            }
        } catch {
            if error.isCancellation, Interrupts.wasInterrupted { return false }
            // What to pass for what the archive needs (a password is asked for on a terminal; keys never are).
            let hint = switch error {
            case .credential(CredentialRequest(kind: .password, isRetry: false)): " Give it with --password or --password-file."
            case .credential(CredentialRequest(kind: .key, isRetry: false)): " Give it with --key or --key-file."
            case .credential(CredentialRequest(kind: .signingPublicKey, isRetry: false)): " Give it with --sign-pub."
            case .notWritable: " Use -d to extract it elsewhere."
            default: ""
            }
            // These name the archive themselves.
            let named = switch error {
            case .archiveFile, .unrecognizedFormat: true
            default: false
            }
            Console.error("unwrap: \(named ? "" : "\(name): ")\(error.message)\(hint)")
            return false
        }
    }

    /// Opens `path` and runs `body` with it, then closes it. A password that's missing or wrong, at opening or in
    /// `body` (a ZIP's entries are checked as they're extracted), is asked for on a terminal and everything tried
    /// again: three times at most, as Info-ZIP asks.
    private func withArchive<R>(_ path: FilePath, _ body: (Archive) async throws(ArchiveError) -> R) async throws(ArchiveError) -> R {
        var credentials = try credentialsFromOptions()
        var asked = 0
        while true {
            do throws(ArchiveError) {
                let archive = try await open(path, credentials: credentials)
                defer { archive.close() }
                return try await body(archive)
            } catch {
                guard case let .credential(request) = error, asked < 3, let answer = prompt(for: request, archive: path) else { throw error }
                asked += 1
                credentials[request.kind] = answer
            }
        }
    }

    /// Expands beside the archive, as the app does.
    private func expand(_ archive: Archive) async throws(ArchiveError) {
        let progress = ExtractionProgress()
        let result = try await ProgressLine.around(progress, shown: self.progress) { () async throws(ArchiveError) in
            try await ArchiveExpansion.expand(archive, progress: progress, options: options, copiesQuarantine: !noQuarantine)
        }
        Console.error("unwrap: \(archive.path.lastComponent?.string ?? archive.path.string): expanded to \(result.path)")
        // The expansion keeps the first of entries with one name, whatever the options say.
        report(result.summary, duplicates: .keepFirst)
    }

    /// Extracts into `directory` (`-d`).
    private func extract(_ archive: Archive, into directory: FilePath) async throws(ArchiveError) -> Bool {
        // Every format sets the progress's totals itself (ZIP and 7z add their directories' to it).
        let progress = ExtractionProgress()
        var options = options
        options.disk.progress = progress
        // The archive's quarantine on everything, as `aa extract` copies it; a `.xip`'s contents get none, as
        // `xip --expand` leaves them.
        let quarantine = noQuarantine || archive.format == .xip ? nil : Quarantine(copyingFrom: archive.path)
        let summary = try await ProgressLine.around(progress, shown: self.progress) { () async throws(ArchiveError) in
            try await archive.extract(to: directory, quarantine: quarantine, options: options)
        }
        for failure in summary.failures {
            Console.error("unwrap: \(failure.path): \(failure.error.message)")
        }
        report(summary, duplicates: options.disk.duplicates)
        return summary.failures.isEmpty
    }

    /// The summary's notes; `duplicates`: the rule entries with one name were extracted under, for what
    /// `duplicatesDropped` counts (the later entries dropped, or the earlier ones replaced; `.fail` lists failures).
    private func report(_ summary: ArchiveSummary, duplicates: DuplicatePolicy) {
        ShortfallNotes.print(summary.shortfalls, tool: "unwrap")
        let count = summary.duplicatesDropped
        if count > 0 {
            switch duplicates {
            case .keepFirst:
                let entries = count == 1 ? "entry" : "entries"
                Console.error("unwrap: \(count) \(entries) not expanded: an earlier entry had the same name (Archive Utility keeps the first)")
            case .keepLast:
                let entries = count == 1 ? "entry was" : "entries were"
                Console.error("unwrap: \(count) \(entries) replaced by later entries with the same name")
            case .fail:
                break
            }
        }
        guard verbose else { return }
        let milliseconds = Int((summary.seconds * 1_000).rounded())
        Console.out(
            "\(summary.entries) entries: \(summary.files) files (\(summary.fileBytes) bytes), \(summary.directories) directories, \(summary.symbolicLinks) symbolic links, \(summary.hardLinks) hard links in \(milliseconds) ms"
        )
        // Disk's phases, in the order they run (an Apple format's walk reports what it timed).
        let phases = ExtractionPhase.allCases.compactMap { phase in
            summary.phaseSeconds[phase].map { "\(phase) \(Int(($0 * 1_000).rounded())) ms" }
        }
        if !phases.isEmpty { Console.out("phases: \(phases.joined(separator: ", "))") }
    }

    // MARK: Opening

    private var options: ArchiveOptions {
        var options = ArchiveOptions()
        // Unset, each format keeps its own default.
        if let decodeThreads {
            options.read.decodeThreads = decodeThreads
            options.decoders = decodeThreads
        }
        options.read.input = input
        options.read.extraBuffers = extraBuffers
        options.read.verifyMACs = !noVerify
        options.read.verifyChecksums = !noVerify
        options.disk.writers = writerThreads
        options.disk.fileSystemWidth = fileSystemWidth
        options.disk.passWidth = passWidth
        options.disk.collectsTimings = verbose
        options.diskCompression = diskCompression
        options.existingItems = overwrite ? .replace : .fail
        // An archive's own duplicates as items already there: the later replaces the earlier with --overwrite (as the
        // command-line tools do), else fails without stopping the rest (as unzip does). The expansion keeps the first.
        options.disk.duplicates = overwrite ? .keepLast : .fail
        return options
    }

    /// Opens `path`: through `Archive.open` with `credentials`, or, for what it doesn't take (a recipient's key, WKMS,
    /// a signer's key from a file, an unevaluated chain, a `.xip` without its signature checked), with the format's
    /// reader directly.
    private func open(_ path: FilePath, credentials: ArchiveCredentials) async throws(ArchiveError) -> Archive {
        let format = try ArchiveFormat(detecting: path)
        if format == .appleEncryptedArchive, recipientPriv != nil || fcsKey != nil || fetchKey || signPub != nil || untrustedChain {
            do {
                let signingKey: AEASigningKey = if let signPub {
                    try AEASigningKey.publicKey(contentsOf: FilePath(signPub))
                } else {
                    untrustedChain ? .untrustedCertificateChain : .certificateChain
                }
                let key = try await decryptionKey(for: path, credentials: credentials)
                return try Archive(path: path, reader: .appleEncryptedArchive(AEAArchive(path: path, signingKey: signingKey, decryptionKey: key)))
            } catch let error as AEAError {
                throw .appleArchive(error)
            } catch let error as DiskError {
                throw .disk(error)
            } catch let error as ArchiveError {
                throw error
            } catch {
                throw .option("\(error)")
            }
        }
        if format == .xip, noVerify || untrustedChain {
            // `--no-verify` skips what `xip --expand` skips: the signature and the content's SHA-1.
            let check: XIPSignatureCheck = noVerify ? .none : .untrustedCertificateChain
            return try rethrowing(as: { ArchiveError.appleArchive($0) }) { () throws(AEAError) in
                try Archive(path: path, reader: .xip(XIPArchive(path: path, signature: check)))
            }
        }
        return try Archive.open(path, credentials: credentials)
    }

    /// The password and key the options give, read from their files where given (so every mode, and every format,
    /// takes them).
    private func credentialsFromOptions() throws(ArchiveError) -> ArchiveCredentials {
        var credentials = ArchiveCredentials()
        if let password { credentials[.password] = password }
        if let passwordFile {
            var bytes = try Self.contents(of: passwordFile)
            while let last = bytes.last, last == 0x0A || last == 0x0D {
                bytes.removeLast()
            }
            guard let text = String(validating: bytes, as: UTF8.self) else { throw .option("\(passwordFile) isn’t UTF-8 text") }
            credentials[.password] = text
        }
        if let key { credentials[.key] = key }
        // The key's bytes, as the hex `Archive.open` reads.
        if let keyFile {
            let bytes = try Self.contents(of: keyFile)
            credentials[.key] = String(hexadecimal: bytes.span.bytes)
        }
        return credentials
    }

    /// A key or password file's bytes.
    private static func contents(of file: String) throws(ArchiveError) -> [UInt8] {
        try rethrowing(as: { ArchiveError.disk($0) }) { () throws(DiskError) in
            try InputFile.contents(of: FilePath(file), maximumCount: keyFileLimit)
        }
    }

    /// Asks for a password on the terminal (only a password: keys come from options), or `nil` (no terminal, or
    /// nothing entered).
    private func prompt(for request: CredentialRequest, archive: FilePath) -> String? {
        guard request.kind == .password, isatty(STDIN_FILENO) != 0 else { return nil }
        let name = archive.lastComponent?.string ?? archive.string
        let answer = Console.readPassword(request.isRetry ? "password incorrect--reenter: " : "[\(name)] password: ")
        return answer?.isEmpty == false ? answer : nil
    }

    // MARK: Format-only operations

    private func printInfo(_ archive: Archive) {
        switch archive.reader {
        case let .zip(zip, _):
            Console.out("ZIP, \(zip.entries.count) entries\(zip.comment.isEmpty ? "" : ", comment: \(zip.comment)")")
        case let .appleEncryptedArchive(aea):
            let root = aea.rootHeader
            let signer = aea.signer.map { "\($0.subject ?? "given key")\($0.isTrusted ? " (trusted)" : " (not evaluated)")" } ?? "none"
            let identifier = aea.identifier
            Console.out("""
            profile: \(aea.prologue.profile.name)
            signer: \(signer)
            identifier: \(String(hexadecimal: identifier.span.bytes))
            raw size: \(root.rawSize), container size: \(root.containerSize)
            segments: \(aea.segments.count) of \(root.segmentSize) bytes, \(root.segmentsPerCluster) per cluster, \
            compression '\(Character(Unicode.Scalar(root.compression.rawValue)))', checksum \(root.checksum)
            """)
        case let .appleArchive(file):
            Console.out("Apple Archive, \(file.compression.map { "pbz '\(Character(Unicode.Scalar($0.rawValue)))', blocks of \(file.blockSize) bytes" } ?? "uncompressed")")
        case let .xip(file):
            let signer = file.signer.map { "\($0)\(file.isSignatureTrusted ? " (trusted)" : " (not evaluated)")" } ?? "not checked"
            Console.out("""
            xip: content \(file.contentSize) bytes in pbzx blocks of \(file.blockSize)
            signature: \(file.signatureStyle ?? "none") with \(file.certificates.count) certificates, signer: \(signer)
            metadata: \(file.metadata.map { "cpio \($0.uncompressedSize.map(String.init) ?? "?") bytes, file system compression \($0.fileSystemCompressionFormat ?? "?")" } ?? "none")
            """)
        case let .compressedFile(file):
            Console.out("compressed file: \(file.format), \(file.size) bytes, decoding to \(Archive.decompressedName(for: archive.path))")
        case let .stream(stream):
            Console.out("\(stream.kind == .tar ? "tar" : "cpio") archive, \(stream.compression.map { "compressed: \($0)" } ?? "uncompressed"), \(stream.size) bytes")
        case let .macEncoded(file):
            Console.out("\(file.format): \(file.files.map { "\($0.name) (data \($0.dataForkSize.map(String.init) ?? "?"), resource \($0.resourceForkSize))" }.joined(separator: ", "))")
        case let .sevenZip(sevenZip, _):
            Console.out("7z, \(sevenZip.entries.count) entries in \(sevenZip.folderCount) folders\(sevenZip.hasEncryptedHeader ? ", header encrypted" : "")\(sevenZip.hasEncryptedData ? ", data encrypted" : "")")
        case let .rar(rar):
            let volumes = rar.volumePaths.count
            Console.out("RAR5, \(rar.entries.count) entries\(volumes > 1 ? " in \(volumes) volumes" : "")\(rar.isSolid ? ", solid" : "")\(rar.isLocked ? ", locked" : "")")
        case let .stuffIt(archive, _):
            let entries = archive.entries
            let forks = entries.reduce(0) { $0 + ($1.resourceFork == nil ? 0 : 1) }
            Console.out("\(archive.format), \(entries.count) entries, \(forks) with resource forks\(archive.hasEncryptedForks ? ", encrypted" : "")")
        case let .xar(archive):
            let entries = archive.entries
            Console.out("XAR, \(entries.count) entries, \(entries.reduce(0) { $0 + $1.size }) bytes")
        }
    }

    /// `-o`: an `.aea`'s contents decrypted to a file, whatever they are.
    private func decrypt(_ archive: Archive, to output: FilePath) async throws(ArchiveError) -> Bool {
        guard case let .appleEncryptedArchive(aea) = archive.reader else {
            throw .option("-o decrypts an Apple Encrypted Archive (.aea), and this is \(archive.format)")
        }
        var range: Range<Int>?
        if rangeOffset != nil || rangeSize != nil {
            let start = rangeOffset ?? 0
            // `validate()` checked that the sum fits.
            range = start..<(rangeSize.map { start + $0 } ?? max(start, aea.rootHeader.rawSize))
        }
        _ = try await rethrowingAsync(as: { ArchiveError.appleArchive($0) }) { () async throws(AEAError) in
            try await aea.decrypt(to: output, range: range, overwrite: overwrite, options: options.read)
        }
        return true
    }

    /// `--authenticate`: an `.aea`'s signature (checked when it opened) and every segment's MAC, nothing decoded.
    private func authenticateSegments(_ archive: Archive) async throws(ArchiveError) -> Bool {
        guard case let .appleEncryptedArchive(aea) = archive.reader else {
            throw .option("--authenticate checks an Apple Encrypted Archive (.aea), and this is \(archive.format)")
        }
        let statistics = try await rethrowingAsync(as: { ArchiveError.appleArchive($0) }) { () async throws(AEAError) in
            try await aea.authenticate(options: options.read)
        }
        if verbose {
            Console.out("\(aea.segments.count) segments authenticated (\(statistics.fileBytes) bytes) in \(Int((statistics.seconds * 1_000).rounded())) ms")
        }
        return true
    }

    /// The most bytes a key or password file is read for (Disk's `InputFile.contents(of:maximumCount:)`): keys and
    /// PEMs are a few hundred bytes.
    private static let keyFileLimit = 64 << 10

    /// The key an encrypted archive opened directly needs, from the credentials (the options' and the prompts') or the
    /// options only this path takes.
    private func decryptionKey(for path: FilePath, credentials: ArchiveCredentials) async throws -> AEADecryptionKey? {
        if let key = credentials[.key] { return try AEADecryptionKey.symmetric(text: key) }
        if let recipientPriv { return try AEADecryptionKey.recipientPrivateKey(contentsOf: FilePath(recipientPriv)) }
        if let password = credentials[.password] { return .password(Array(password.utf8)) }
        if fcsKey != nil || fetchKey {
            guard let request = try WKMS.request(in: AEAArchive.prologue(at: path)) else {
                throw ValidationError("The archive has no WKMS request in its auth data.")
            }
            let pem: String
            if let fcsKey {
                let bytes = try InputFile.contents(of: FilePath(fcsKey), maximumCount: Self.keyFileLimit)
                guard let text = String(validating: bytes, as: UTF8.self) else {
                    throw ValidationError("\(fcsKey) isn't UTF-8 text.")
                }
                pem = text
            } else {
                guard let url = request.keyURL, url.scheme == "https" else {
                    throw ValidationError("The archive's key URL is missing or not HTTPS.")
                }
                pem = try await Self.fetch(url)
            }
            return try WKMS.key(request, privateKeyPEM: pem)
        }
        return nil
    }

    /// Downloads a small text file (the WKMS private key).
    private static func fetch(_ url: URL) async throws -> String {
        // A PEM key is a few hundred bytes: a 30-second limit, and nothing over 64 KB accepted.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard data.count <= 65_536, status == 200, let text = String(data: data, encoding: .utf8) else {
            throw ValidationError("\(url): HTTP \(status)")
        }
        return text
    }
}

extension SegmentInput: @retroactive ExpressibleByArgument {}
extension DiskCompressionMode: @retroactive ExpressibleByArgument {
    public static var allValueStrings: [String] { allRawValues }
}
