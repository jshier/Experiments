import Bytes
public import Disk
import Synchronization

/// The classic Mac encodings: what Archive Utility opens as MacBinary, BinHex, uuencoded, and AppleSingle archives,
/// plus `uuencode -m`'s Base64 form and AppleDouble files on their own.
public enum MacEncodingFormat: Sendable, Hashable, CustomStringConvertible {
    /// MacBinary I, II, or III (`.bin`, `.macbin`): a 128-byte header and both forks.
    case macBinary(version: Int)
    /// BinHex 4.0 (`.hqx`): text, run-length encoded, both forks with CRCs.
    case binHex
    /// uuencode (`.uu`, `.uue`): text, one or more files (data forks only).
    case uuencode
    /// `uuencode -m`'s Base64 (`begin-base64`), one or more files.
    case base64
    /// AppleSingle (`.as`): both forks, the name, dates, and Finder info.
    case appleSingle
    /// AppleDouble (`._NAME`): the resource fork, Finder info, and extended attributes, without the data fork.
    case appleDouble
    /// StuffIt's split file: one file in parts, each with a 100-byte header (the resource fork, then the data fork,
    /// joined from the parts beside it).
    case stuffItSplit

    public var description: String {
        switch self {
        case let .macBinary(version): "MacBinary \(["I", "II", "III"][max(0, min(2, version - 1))])"
        case .binHex: "BinHex 4.0"
        case .uuencode: "uuencode"
        case .base64: "Base64 (uuencode -m)"
        case .appleSingle: "AppleSingle"
        case .appleDouble: "AppleDouble"
        case .stuffItSplit: "StuffIt split file"
        }
    }

    /// The bytes ``init(detecting:fileSize:pathExtension:)`` looks at: a file's first 64 KiB (a BinHex banner or
    /// `begin` line after mail headers).
    public static let detectionByteCount = 64 << 10

    /// The format of a file whose first bytes are `head` (``detectionByteCount`` of them, or the whole file if it's
    /// shorter), `fileSize` bytes long, named with `pathExtension` (lowercased or not).
    ///
    /// The bytes decide: AppleSingle's and AppleDouble's magic, MacBinary's header (``MacBinary``'s checks), BinHex's
    /// banner, a `begin` line. A file named `.hqx`, `.uu`, or `.uue` whose head shows none of them is taken for that
    /// format, to be confirmed by opening it (its banner or `begin` line may come later).
    ///
    /// - Parameter holdsArchive: Given the start of a data fork and its size, whether it's an archive's. A MacBinary I header that only
    ///   nearly holds (``MacBinary``'s `looseContents`) is taken for one where this says so; without it, never.
    /// - Returns: `nil` if neither the bytes nor the extension says.
    public init?(detecting head: RawSpan, fileSize: Int, pathExtension: String?, holdsArchive: (RawSpan, _ size: Int) -> Bool = { _, _ in false }) {
        if let (isDouble, _) = AppleSingle.kind(of: head) {
            self = isDouble ? .appleDouble : .appleSingle
        } else if StuffItSplit.fields(head) != nil {
            self = .stuffItSplit
        } else if let version = MacBinary.version(of: head, fileSize: fileSize) {
            self = .macBinary(version: version)
        } else if BinHex.textStart(in: head) != nil {
            self = .binHex
        } else if let first = UUEncode.sections(in: head).first {
            self = first.isBase64 ? .base64 : .uuencode
        } else if let size = MacBinary.looseContents(of: head, fileSize: fileSize), holdsArchive(head.extracting(128..<min(head.byteCount, 128 + size)), size) {
            self = .macBinary(version: 1)
        } else {
            switch pathExtension?.lowercased() {
            case "hqx": self = .binHex
            case "uu", "uue": self = .uuencode
            default: return nil
            }
        }
    }
}

/// One file a Mac-encoded file holds, as it will be written.
public struct MacEncodedItem: Sendable, Hashable {
    /// The name it's written under: the stored name in UTF-8 (Mac Roman decoded and decomposed, `/` as `:`), one path
    /// component; the encoded file's own name less its extension where the stored one isn't usable.
    public var name: String
    /// The name as stored (Mac Roman, or a `begin` line's bytes).
    public var storedName: [UInt8]
    /// The data fork's size; `nil` where it's known only once decoded (uuencode, Base64).
    public var dataForkSize: Int?
    public var resourceForkSize: Int
    /// The Finder info written as `com.apple.FinderInfo` (as Apple's tools mask it); `nil` for uuencode, which has none.
    public var finderInfo: FinderInfo?
    public var creationDate: Timestamp?
    public var modificationDate: Timestamp?
    /// A uuencoded file's mode (its `begin` line's, at most 0o7777).
    public var mode: UInt16?

    public var type: FourCharacterCode? { finderInfo?.type }
    public var creator: FourCharacterCode? { finderInfo?.creator }
}

/// What ``MacEncodedFile/verify()`` checked: counts, so verifying copies nothing (the files are ``MacEncodedFile/files``).
public struct MacVerification: Sendable, Hashable {
    /// The files checked: one, or (uuencode, Base64) one per `begin` line.
    public var fileCount: Int
    /// Their data forks' bytes together, decoded (uuencode's and Base64's sizes are known only now).
    public var dataForkBytes: Int
}

/// A file's forks, decoded whole: the staging tests' answers.
package struct DecodedForks: Sendable, Hashable {
    package var data: [UInt8]
    package var resourceFork: [UInt8]
}

/// A MacBinary, BinHex, uuencoded, AppleSingle, or AppleDouble file, opened: its format recognized and its headers
/// read. Extract it into a ``Destination`` (``extract(into:options:)``), check it (``verify()``), and close it when done
/// (``close()``).
///
/// ```swift
/// let file = try MacEncodedFile(path: path)
/// defer { file.close() }
/// let summary = try await file.extract(into: destination)
/// ```
///
/// The file is mapped (Disk's `MappedFile`, read front to back): MacBinary's and AppleSingle's forks are written from
/// the mapping, the text formats decoded from it a piece at a time.
public final class MacEncodedFile: Sendable {
    public let path: FilePath
    public let format: MacEncodingFormat
    /// What it holds: one file, or (uuencode, Base64) one per `begin` line.
    public let files: [MacEncodedItem]
    /// The encoded file's size.
    public let size: Int
    /// The files it's read from: ``path``, or every part of a StuffIt split file, in order.
    public let partPaths: [FilePath]

    /// Where each format's parts are.
    enum Layout: Sendable {
        case macBinary(MacBinary.Header)
        case binHex(textStart: Int, header: BinHex.Header)
        case uuencode([UUEncode.Section])
        case appleSingle(AppleSingle.Header)
    }

    let layout: Layout
    /// The mapping, until ``close()``: operations take their own reference, so a close during one waits for its end to
    /// unmap.
    private let mapping: Mutex<MappedFile?>

    /// Opens `path` and reads its headers.
    ///
    /// - Parameter format: What ``MacEncodingFormat/init(detecting:fileSize:pathExtension:holdsArchive:)`` said it is, if the caller asked
    ///   (it may know more of what's inside); `nil` to look here.
    /// - Throws: ``MacEncodingError/notRecognized`` for a file that isn't one of the formats; the format's errors for a
    ///   header that's cut short, malformed, or fails its CRC; ``MacEncodingError/disk(_:)`` if it can't be opened or
    ///   mapped.
    public convenience init(path: FilePath, format: MacEncodingFormat? = nil) throws(MacEncodingError) {
        try self.init(
            file: rethrowing(as: { MacEncodingError($0) }) { () throws(DiskError) in try MappedFile(path: path, access: .sequential) }, path: path,
            format: format
        )
    }

    /// ``init(path:format:)`` for a file the caller mapped (a split one's parts, joined), named `path`.
    public init(file mapped: MappedFile, path: FilePath, format known: MacEncodingFormat? = nil) throws(MacEncodingError) {
        let fallback = MacNames.fallback(archiveName: path.lastComponent?.string ?? "")
        let bytes = mapped.bytes
        let head = bytes.extracting(first: min(bytes.byteCount, MacEncodingFormat.detectionByteCount))
        guard let detected = known ?? MacEncodingFormat(detecting: head, fileSize: bytes.byteCount, pathExtension: path.extension) else {
            throw .notRecognized
        }
        var format = detected
        let layout: Layout
        var files: [MacEncodedItem] = []
        // A split file's parts, joined: read as MacBinary's layout is.
        var joined: MappedFile?
        var size = bytes.byteCount
        var partPaths = [path]
        switch detected {
        case .stuffItSplit:
            guard let fields = StuffItSplit.fields(head) else { throw .notRecognized }
            let parts = StuffItSplit.parts(of: path, identity: StuffItSplit.identity(head, fields))
            // The opened part must be among them (a gap before it ends the set).
            guard parts.contains(path) else { throw .truncated("StuffIt split file (part \(fields.part) of a set missing an earlier part)") }
            let (file, header) = try StuffItSplit.join(parts, fields: fields)
            joined = file
            partPaths = parts
            size = parts.count * StuffItSplit.headerSize + file.count
            layout = .macBinary(header)
            files.append(MacEncodedItem(
                name: MacNames.macRoman(header.name.span.bytes) ?? fallback, storedName: header.name, dataForkSize: header.data.count,
                resourceForkSize: header.resource.count, finderInfo: header.finderInfo, creationDate: header.created,
                modificationDate: header.modified, mode: nil
            ))
        case let .macBinary(version):
            let header = try MacBinary.header(bytes, version: version)
            layout = .macBinary(header)
            files.append(MacEncodedItem(
                name: MacNames.macRoman(header.name.span.bytes) ?? fallback, storedName: header.name, dataForkSize: header.data.count,
                resourceForkSize: header.resource.count, finderInfo: header.finderInfo, creationDate: header.created,
                modificationDate: header.modified, mode: nil
            ))
        case .binHex:
            guard let start = BinHex.textStart(in: bytes) else { throw .notRecognized }
            // Unsafe: a buffer over the mapping, to the decoder. Safe: `mapped` is alive for this call, and the
            // decoder ends with it.
            // Staging on the stack: the header is the first 85 bytes or fewer.
            var staging = InlineArray<1024, UInt8>(repeating: 0)
            var stagingSpan = staging.mutableSpan
            let header = try stagingSpan.withUnsafeMutableBytes { buffer throws(MacEncodingError) in
                // Unsafe: the decoder over the mapping and the staging buffer. Safe: both outlive it (it ends here).
                try unsafe BinHexDecoder(text: mapped.buffer(start..<bytes.byteCount), staging: buffer).header
            }
            layout = .binHex(textStart: start, header: header)
            let name = header.name
            files.append(MacEncodedItem(
                name: MacNames.macRoman(name.span.bytes) ?? fallback, storedName: name, dataForkSize: header.dataLength,
                resourceForkSize: header.resourceLength, finderInfo: header.finderInfo, creationDate: nil, modificationDate: nil, mode: nil
            ))
        case .uuencode, .base64:
            // The search for the files' ends goes over all of the text, faster than a cold file's pages come one fault at a time.
            if mapped.count >= 1 << 20 { mapped.willNeed(0..<min(mapped.count, 256 << 20)) }
            let sections = UUEncode.sections(in: bytes)
            guard let first = sections.first else { throw .notRecognized }
            format = first.isBase64 ? .base64 : .uuencode
            layout = .uuencode(sections)
            for section in sections {
                files.append(MacEncodedItem(
                    name: MacNames.lastComponent(section.name.span.bytes) ?? fallback, storedName: section.name, dataForkSize: nil,
                    resourceForkSize: 0, finderInfo: nil, creationDate: nil, modificationDate: nil, mode: section.mode
                ))
            }
        case .appleSingle, .appleDouble:
            let header = try AppleSingle.header(bytes)
            layout = .appleSingle(header)
            var finderInfo: FinderInfo?
            if let range = header.finderInfo {
                var info = FinderInfo(bytes.extracting(range))
                // AppleSingle as Apple's `applesingle` writes it; AppleDouble as `copyfile` keeps it, unmasked.
                if !header.isDouble { info.maskForAppleSingle() }
                finderInfo = info
            }
            // AppleDouble's own file is named `._NAME`: without a real-name entry, NAME.
            var name = header.name.flatMap { MacNames.macRoman($0.span.bytes) }
            if name == nil, header.isDouble, let own = path.lastComponent?.string, own.hasPrefix("._") {
                name = MacNames.component(Array(own.utf8.dropFirst(2)))
            }
            files.append(MacEncodedItem(
                name: name ?? fallback, storedName: header.name ?? [], dataForkSize: header.data?.count ?? 0,
                resourceForkSize: header.resource?.count ?? 0, finderInfo: finderInfo, creationDate: header.created,
                modificationDate: header.modified, mode: nil
            ))
        }
        self.path = path
        self.format = format
        self.files = files
        self.layout = layout
        self.size = size
        self.partPaths = partPaths
        mapping = Mutex(joined ?? mapped)
    }

    /// Releases the mapping: the end of reading the file. An operation running keeps it until it returns; later ones
    /// throw ``MacEncodingError/closed``. Safe to call more than once.
    public func close() {
        let released = mapping.withLock { $0.take() }
        // Unmapped here, outside the lock, unless an operation still holds it.
        _ = consume released
    }

    /// The mapping for an operation, or ``MacEncodingError/closed``.
    func mapped() throws(MacEncodingError) -> MappedFile {
        guard let mapped = mapping.withLock({ $0 }) else { throw .closed }
        return mapped
    }
}
