public import Disk

/// One reading of an expansion's progress as a row shows it: Unwrap's progress window and `unwrap`'s terminal rows
/// alike. The counts, the bar's fraction, the stage as the row names it (waiting, finishing, stopping), and the space
/// APFS compression saved. Each shows it in its own words (the app localized, the tool in English); what's shown, and
/// when, is decided here.
public struct ExpansionProgress: Equatable, Sendable {
    /// Entries written so far.
    public var entries = 0
    /// Bytes of file contents written to disk so far (the files' own sizes, before any APFS compression).
    public var bytes = 0
    /// Done, from 0 to 1, when the totals are known: Disk's `ExtractionProgress.read()`, by bytes and entries together
    /// (each entry as 64 KiB, so a `.xip`'s hard links, which write no bytes, move the bar), never going back.
    public var fraction: Double?
    /// The extraction said it's past writing entries (Disk's `finishing` and `publishing` stages).
    public var isPastEntries = false
    /// Bytes of the files finished so far at their own sizes, and the same files as stored on disk (APFS compression
    /// makes the second smaller): Disk's `finishedBytes` and `storedBytes`, read with the counters above.
    public var finishedBytes = 0
    public var storedBytes = 0
    /// The codecs of the files stored compressed so far (none for ZIP, 7z, or uncompressed expansions).
    public var codecs: Set<DiskCodec> = []
    /// Waiting to start while other expansions run (Disk's `waiting` stage: ``ExpansionAdmission``).
    public var isWaiting = false
    /// Stopping: setting aside what was made after a failure or a cancellation (Disk's `discarding` stage).
    public var isDiscarding = false

    public init(
        entries: Int = 0, bytes: Int = 0, fraction: Double? = nil, isPastEntries: Bool = false, finishedBytes: Int = 0,
        storedBytes: Int = 0, codecs: Set<DiskCodec> = [], isWaiting: Bool = false, isDiscarding: Bool = false
    ) {
        self.entries = entries
        self.bytes = bytes
        self.fraction = fraction
        self.isPastEntries = isPastEntries
        self.finishedBytes = finishedBytes
        self.storedBytes = storedBytes
        self.codecs = codecs
        self.isWaiting = isWaiting
        self.isDiscarding = isDiscarding
    }

    /// The row's reading of Disk's: bytes and entries together, and a fraction that never goes back while the totals
    /// change under a running extraction (an estimate of the bytes, then exact counts once the archive has been walked).
    public init(_ reading: ExtractionProgress.Reading) {
        self.init(
            entries: reading.entries, bytes: reading.bytes, fraction: reading.fraction,
            isPastEntries: reading.stage == .finishing || reading.stage == .publishing, finishedBytes: reading.finishedBytes,
            storedBytes: reading.storedBytes, codecs: reading.codecs, isWaiting: reading.stage == .waiting,
            isDiscarding: reading.stage == .discarding
        )
    }

    /// Everything counted is written and the expansion hasn't ended: what's left is counted by nothing (directories'
    /// permissions and times, moving the result into place). The row says so instead of showing a full bar. Known from
    /// the extraction's stage, or from a full fraction when a stage comes late (a bar can fill before the stage moves).
    public var isFinishing: Bool {
        isPastEntries || (fraction ?? 0) >= 1
    }

    /// The percent a row reports: `nil` until the extraction has counted anything, and again for the moment it's
    /// finishing. The bar itself is always determinate, drawn from ``fraction`` (empty without one).
    public var barFraction: Double? {
        guard !isFinishing else { return nil }
        return entries > 0 || (fraction ?? 0) > 0 ? fraction : nil
    }

    /// Whether a rate belongs on the row: only while entries are being written (not finishing, waiting, or stopping).
    public var showsRate: Bool {
        !isFinishing && !isWaiting && !isDiscarding
    }

    /// The bytes APFS compression saved on the files finished so far; `nil` when nothing finished is stored compressed
    /// (ZIP, 7z, `none`) or nothing is saved. The bytes stored aren't allocation blocks: a file's last block's slack and
    /// the attributes kept in its inode aren't counted, so the Finder's figure for the result can differ.
    public var savedBytes: Int? {
        let saved = finishedBytes - storedBytes
        guard !codecs.isEmpty, finishedBytes > 0, saved > 0 else { return nil }
        return saved
    }

    /// ``savedBytes`` as a fraction of the finished files' own bytes.
    public var savedFraction: Double? {
        savedBytes.map { Double($0) / Double(finishedBytes) }
    }

    /// The codecs of the files stored compressed, by the names people know, sorted.
    public var codecNames: [String] {
        codecs.map(Self.name).sorted()
    }

    /// A codec's name as people know it.
    public static func name(_ codec: DiskCodec) -> String {
        switch codec {
        case .lzbitmap: "LZBITMAP"
        case .lzfse: "LZFSE"
        case .lz4: "LZ4"
        case .lzvn: "LZVN"
        case .zlib: "zlib"
        }
    }
}
