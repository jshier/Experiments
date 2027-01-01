import ArchiveCommandLine
import ArgumentParser
import ArgumentParserMacros
import Bytes
import Disk
import NativeAEA
import NativeArchives

// The option groups the subcommands share. Each subcommand takes only the groups it uses; one letter has one meaning
// everywhere (-d directory, -o output file, -v verbose, -q quiet, -l long listing, -r range, -a all, -j JSON, -i ignore case), and
// secrets and tuning have no short names.

/// `-v` and `-q`.
@DirectParsing
struct Verbosity: ParsableArguments, Sendable {
    @Flag(name: .shortAndLong, help: "Print more: the archive's header, what was done, with timings.")
    var verbose = false

    @Flag(name: .shortAndLong, help: "Print only errors on standard error (no notes).")
    var quiet = false

    func validate() throws {
        if verbose, quiet { throw ValidationError("-v and -q don't go together.") }
    }
}

/// `--verify/--no-verify`.
@DirectParsing
struct Verification: ParsableArguments, Sendable {
    @Flag(inversion: .prefixedNo, help: "Check .aea segment MACs and checksums, and a .xip's signature (--no-verify skips them, as `xip --expand` does).")
    var verify = true
}

/// Passwords, keys, and how a signature is trusted. An option reading secret material from a file ends in `-file`
/// and takes `-` for standard input (one of them at most).
@DirectParsing
struct Credentials: ParsableArguments, Sendable {
    @Option(help: "The password (an encrypted ZIP, 7z, RAR, or StuffIt; an .aea of profile 5). Omit it to be asked.")
    var password: String?

    @Option(help: "A file holding the password (- for standard input); trailing newlines are dropped.")
    var passwordFile: String?

    @Option(help: ".aea profiles 1, 2: the symmetric key, hex, `hex:…`, or `base64:…`.")
    var key: String?

    @Option(help: ".aea profiles 1, 2: a file holding the symmetric key's bytes (- for standard input).")
    var keyFile: String?

    @Option(help: ".aea profiles 3, 4 (aea's -recipient-priv): a file holding the recipient's P-256 private key: PEM (SEC1 or PKCS #8), the 32-byte scalar, or it in hex or `base64:…` (- for standard input).")
    var recipientKeyFile: String?

    @Option(help: ".aea: a file holding the signer's P-256 public key (PEM or X9.63; - for standard input), to verify the signature with instead of the archive's certificate chain.")
    var signerKeyFile: String?

    @Flag(help: ".aea and .xip: use the archive's certificate chain without evaluating its trust.")
    var noTrustEvaluation = false

    @Option(help: "IPSW disk images (.aea): a file holding the PEM private key that opens the key in the archive's auth data (WKMS; - for standard input).")
    var wkmsKeyFile: String?

    @Flag(help: "IPSW disk images (.aea): download that private key from the URL in the archive's auth data (Apple's server).")
    var fetchWkmsKey = false

    func validate() throws {
        let files = [passwordFile, keyFile, recipientKeyFile, signerKeyFile, wkmsKeyFile]
        if files.count(where: { $0 == "-" }) > 1 { throw ValidationError("Standard input (-) can hold one file's secret only.") }
        if password != nil, passwordFile != nil { throw ValidationError("--password and --password-file don't go together.") }
        if key != nil, keyFile != nil { throw ValidationError("--key and --key-file don't go together.") }
        if wkmsKeyFile != nil, fetchWkmsKey { throw ValidationError("--wkms-key-file and --fetch-wkms-key don't go together.") }
    }

    /// Whether the options ask for what only NativeAEA's reader takes directly.
    var needsDirectAEA: Bool {
        wkmsKeyFile != nil || fetchWkmsKey || signerKeyFile != nil || noTrustEvaluation
    }
}

/// How a segment is read.
enum ReadMode: String, ExpressibleByArgument, CaseIterable, Sendable {
    case read, map

    var input: SegmentInput {
        switch self {
        case .read: .read
        case .map: .mapped
        }
    }
}

/// The most decoders or writers asked for: far past any machine's cores, and far below where counts derived from them
/// (buffers, batch targets) overflow.
let maximumWorkers = 4096

/// Tuning for reading: the decoders and their buffers.
@DirectParsing
struct ReadTuning: ParsableArguments, Sendable {
    // Unset, each format chooses from the system's description (`SystemResources`): the rules are in the help.
    @Option(help: "Streams decoded at once, a task each: the Apple formats' segments, compressed streams' blocks, RAR's streams, 7z's folders, ZIP's entries when verifying. Default: every core when nothing is written; writing, as many as the format, the volume, and the machine can keep busy.")
    var decoders: Int?

    @Option(help: "Decoded segments held beyond one per decoder and writer: 8 extracting, else twice the decoders (three times for an .aea with more than 16).")
    var extraBuffers: Int?

    @Option(help: "How segments are read: positioned reads (read) or a mapping (map). Default: a mapping, positioned reads for an encrypted archive or one on a volume where a mapping can fault (FAT, exFAT, network).")
    var readMode: ReadMode?

    func validate() throws {
        if let decoders, !(1...maximumWorkers).contains(decoders) {
            throw ValidationError("--decoders must be from 1 to \(maximumWorkers).")
        }
        if (extraBuffers ?? 0) < 0 { throw ValidationError("--extra-buffers can't be negative.") }
    }

    func apply(to options: inout ArchiveOptions) {
        // Unset, each format keeps its own default.
        if let decoders {
            options.read.decodeThreads = decoders
            options.decoders = decoders
        }
        options.read.input = readMode?.input
        options.read.extraBuffers = extraBuffers
    }
}

/// Tuning for writing: the writers and the file system's width.
@DirectParsing
package struct WriteTuning: ParsableArguments, Sendable {
    package init() {}

    // Unset, the options keep the widths made from the system's description.
    @Option(help: "Writers (tasks) compressing and writing files. Default: one per performance core (\(DiskDefaults.writers) here).")
    var writers: Int?

    @Option(help: "Writers in file system calls at once. Default: half the performance cores and at most one cluster's, 2 to 5 (\(DiskDefaults.fileSystemWidth) here).")
    var fileSystemWidth: Int?

    @Option(help: "Threads in the passes after the writers (hard links, copies, metadata, directories). Default: the performance cores of one cluster (\(DiskDefaults.passWidth) here).")
    var passWidth: Int?

    package func validate() throws {
        let workers = 1...maximumWorkers
        guard writers.map(workers.contains) ?? true, passWidth.map(workers.contains) ?? true, (fileSystemWidth ?? 1) >= 1 else {
            throw ValidationError("--writers and --pass-width must be from 1 to \(maximumWorkers), --file-system-width at least 1.")
        }
    }

    package func apply(to options: inout ArchiveOptions) {
        if let writers { options.disk.writers = writers }
        if let fileSystemWidth { options.disk.fileSystemWidth = fileSystemWidth }
        if let passWidth { options.disk.passWidth = passWidth }
    }
}

/// How what's written is stored, for `expand` and `extract`.
@DirectParsing
struct Storage: ParsableArguments, Sendable {
    @Flag(inversion: .prefixedNo, help: "Copy the archive's quarantine attribute onto what's written (a .xip's contents get none, as `xip --expand` leaves them).")
    var quarantine = true

    @Option(
        help: ArgumentHelp(
            "How files are stored: as the archive asks, uncompressed, or APFS-compressed with a codec.",
            discussion: """
            archived (the default): APFS-compressed as the archive asks, where that saves space. \
            none: uncompressed, the least work. Or every file compressed where it saves space, from the least work to \
            the smallest: lz4 (only macOS 27 and later read its files), lzbitmap, lzfse, zlib. Xcode takes 5.0, 4.3, \
            4.0, and 3.9 GB so, for 82, 96, 120, and 136 s of all cores' time together, and 10.7 GB and 73 s \
            uncompressed. Also lzvn, and zlib1 through zlib9 (zlib is zlib6; 9 is slower for no more space).
            """
        )
    )
    var diskCompression = DiskCompressionMode.archived

    @Flag(inversion: .prefixedNo, help: "Give what's written the dates the archive has for it. Without, everything is dated now, which makes archives of many small files a little faster.")
    var dates = true

    @Flag(inversion: .prefixedNo, help: "Show progress on standard error, a row per archive (default: when it's a terminal, unless -q).")
    var progress: Bool?

    /// Whether progress rows are drawn: as asked, else on a terminal that takes them, unless `-q`.
    func showsProgress(quiet: Bool) -> Bool {
        progress ?? (!quiet && ProgressBoard.isAvailable)
    }
}

/// What to do with an item already where an entry goes.
enum ExistingItems: String, ExpressibleByArgument, CaseIterable, Sendable {
    case fail, replace, skip

    var policy: ExistingItemPolicy {
        switch self {
        case .fail: .fail
        case .replace: .replace
        case .skip: .skip
        }
    }
}

/// Which of an archive's entries with one name is written.
enum Duplicates: String, ExpressibleByArgument, CaseIterable, Sendable {
    case first, last, fail

    var policy: DuplicatePolicy {
        switch self {
        case .first: .keepFirst
        case .last: .keepLast
        case .fail: .fail
        }
    }
}

/// `-r/--range START:LENGTH`: `START:` to the end, `:LENGTH` from the start; each a count of bytes with an optional
/// `K`, `M`, or `G` suffix (powers of 1,024). For `decrypt`, and `cat` within each entry.
package struct ByteRange: Sendable, Hashable, ExpressibleByArgument {
    /// The first byte.
    package var start: Int
    /// How many bytes, or `nil` for everything from ``start``.
    package var length: Int?

    package init(start: Int, length: Int?) {
        self.start = start
        self.length = length
    }

    /// Parses `START:LENGTH`; `nil` for anything else (no colon, neither side given, a negative or overflowing count).
    package init?(argument: String) {
        let utf8 = Array(argument.utf8)
        guard let colon = utf8.firstIndex(of: UInt8(ascii: ":")), colon == utf8.lastIndex(of: UInt8(ascii: ":")) else { return nil }
        let startText = utf8[..<colon]
        let lengthText = utf8[(colon + 1)...]
        guard !startText.isEmpty || !lengthText.isEmpty, let start = startText.isEmpty ? 0 : Self.count(startText) else { return nil }
        var length: Int?
        if !lengthText.isEmpty {
            guard let count = Self.count(lengthText), !start.addingReportingOverflow(count).overflow else { return nil }
            length = count
        }
        self.init(start: start, length: length)
    }

    package static var defaultCompletionKind: CompletionKind { .default }

    /// The range's bytes within contents of `size` bytes: `start..<start + length`, or to the end (an empty range at
    /// `start` when it's past the end).
    package func range(within size: Int) -> Range<Int> {
        if let length { return start..<(start + length) }
        return start..<max(start, size)
    }

    /// Decimal digits with an optional `K`, `M`, or `G` (or lowercase) suffix; `nil` on anything else or overflow.
    private static func count(_ text: ArraySlice<UInt8>) -> Int? {
        var digits = text
        var shift = 0
        switch digits.last {
        case UInt8(ascii: "K"), UInt8(ascii: "k"): shift = 10
        case UInt8(ascii: "M"), UInt8(ascii: "m"): shift = 20
        case UInt8(ascii: "G"), UInt8(ascii: "g"): shift = 30
        default: break
        }
        if shift > 0 { digits = digits.dropLast() }
        guard !digits.isEmpty else { return nil }
        var value = 0
        for character in digits {
            guard let digit = character.asciiDigitValue else { return nil }
            let (times10, overflow1) = value.multipliedReportingOverflow(by: 10)
            let (sum, overflow2) = times10.addingReportingOverflow(Int(digit))
            guard !overflow1, !overflow2 else { return nil }
            value = sum
        }
        guard value <= Int.max >> shift else { return nil }
        return value << shift
    }
}

extension DiskCompressionMode: @retroactive ExpressibleByArgument {
    public static var allValueStrings: [String] { allRawValues }
}

/// `-i`: how selectors match names.
@DirectParsing
struct Matching: ParsableArguments, Sendable {
    @Flag(
        name: [.customShort("i"), .customLong("ignore-case")],
        help: ArgumentHelp(
            "Selectors match names regardless of case (Unicode case folding: ß is ss, Σ σ ς are one; no Turkish rules).",
            discussion: """
            Only matching folds case: links resolve case-exactly, and names differing only in case are separate \
            entries (cat gives an exact selector's first unless -a). It isn't the volume's rule: extracting two such \
            names onto a case-insensitive volume writes one path twice, which --duplicates decides.
            """
        )
    )
    var ignoreCase = false
}
