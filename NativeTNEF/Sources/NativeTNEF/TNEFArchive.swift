import Bytes
import BytesAsync
import BytesCompression
public import Disk

/// A TNEF stream (Outlook's `winmail.dat`, MS-OXTNEF): its attachments as files, and embedded messages as folders, read
/// from its attributes when it's opened, extracted, verified, or read.
///
/// ```swift
/// let archive = try TNEFArchive(path: "winmail.dat")
/// let summary = try await archive.extract(to: "attachments")
/// ```
///
/// An attachment's name is its `PidTagAttachLongFilename`, then `PidTagAttachFilename`, then `attAttachTitle`, then
/// `PidTagDisplayName` (an embedded message's subject after those), else `Untitled`; names that would collide are numbered.
/// The message's own text isn't extracted.
///
/// **Checksums.** Each attribute carries its data's 16-bit sum. An attachment's is checked as it's extracted, verified, or
/// read (a file that doesn't add up is removed); every other is checked at opening, and the first that doesn't is
/// ``damage``.
public struct TNEFArchive: Sendable {
    public let path: FilePath
    let file: MappedFile
    let records: [Record]
    /// Every entry's path, in UTF-8.
    let names: [UInt8]
    /// What's wrong with the stream itself, if anything: an attribute that doesn't add up, or where reading had to stop.
    public let damage: TNEFError?

    /// Opens the file at `path`: mapped, its attributes read.
    ///
    /// - Throws: ``TNEFError/notAnArchive``; ``TNEFError/disk(_:)`` if the file can't be read.
    public init(path: FilePath) throws(TNEFError) {
        try self.init(file: rethrowing(as: TNEFError.disk) { () throws(DiskError) in try MappedFile(path: path) }, path: path)
    }

    /// ``init(path:)`` for a file the caller mapped (a split one's parts, joined), named `path`.
    public init(file: MappedFile, path: FilePath) throws(TNEFError) {
        guard Self.hasMagic(file.bytes) else { throw .notAnArchive }
        if let version = Self.unsupportedVersion(file.bytes, in: 0..<file.bytes.byteCount) { throw .unsupportedVersion(version) }
        self.path = path
        self.file = file
        let bytes = file.bytes

        // Once to count, then again to keep: arrays of the size needed.
        var counter = Builder(isCounting: true)
        counter.message(Stream.headerSize..<bytes.byteCount, in: bytes, parent: 0..<0, parentBound: 0, depth: 0, codePage: 1252)
        var builder = Builder(isCounting: false)
        builder.records.reserveCapacity(counter.count)
        builder.names.reserveCapacity(counter.nameBound)
        builder.table = NameTable(count: counter.count)
        builder.message(Stream.headerSize..<bytes.byteCount, in: bytes, parent: 0..<0, parentBound: 0, depth: 0, codePage: 1252)
        records = builder.records
        names = builder.names
        damage = builder.damage
    }

    /// Every entry, in the file's order.
    public var entries: TNEFEntries { TNEFEntries(archive: self) }

    /// The paths of attachments that have no data at all: a damaged or cut stream's. Extracting, verifying, and reading
    /// each fails with ``TNEFError/noData(_:)``.
    public var pathsWithoutData: [String] {
        records.indices.filter { records[$0].lack == .noData }.map { path(of: $0) }
    }

    /// Nothing to close: the mapping ends with the last copy of the archive.
    public func close() {}

    func path(of position: Int) -> String { String(decoding: names[records[position].path], as: UTF8.self) }

    /// The version the stream in `range` states first, if it isn't 1.0 (MS-OXTNEF 2.3.3.1: others are refused).
    static func unsupportedVersion(_ bytes: RawSpan, in range: Range<Int>) -> UInt32? {
        var walker = AttributeWalker(position: range.lowerBound + Stream.headerSize, end: range.upperBound)
        guard range.count > Stream.headerSize, let attribute = try? walker.next(in: bytes), attribute.id == AttributeID.version,
              attribute.data.count >= 4
        else { return nil }
        let version = bytes.le32(at: attribute.data.lowerBound)
        return version == Stream.version ? nil : version
    }

    /// Whether `bytes`, a file's first, start a TNEF stream.
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        bytes.byteCount >= Stream.headerSize && bytes.le32(at: 0) == Stream.signature
    }
}
