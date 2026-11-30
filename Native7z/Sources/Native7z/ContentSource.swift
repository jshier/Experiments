internal import Bytes
internal import Disk

/// Where Disk's writers get entries' bytes.
///
/// - A small file alone in its folder is decoded by its writer, whole, into the writer's buffer (its own coder objects,
///   reused for every such file), then written in one call: no copy, and nothing allocated per file.
/// - A file stored with the Copy coder alone is written straight from the mapped archive, in 8 MiB pieces, each
///   checksummed just before it's written.
/// - A file in a segmented folder (a solid folder's, or a large file's) is written from its folder's chunks as the
///   folder's workers decode them (``FolderTable``), each chunk given back once written.
///
/// The CRC is checked after the file's last write: Disk finishes a file only once `write` returns, so a file that fails
/// its check is removed. Failures in an encrypted folder are ``SevenZipError/incorrectPassword(_:)`` until the password
/// is verified.
struct SevenZipContentSource: ContentSource {
    typealias Failure = SevenZipError

    struct Contents: Sendable {
        enum Kind: UInt8, Sendable {
            /// No data.
            case empty
            /// Decoded by the writer: the entry's folder holds it alone.
            case decoded
            /// Copied from the mapping: the folder is the Copy coder over one pack stream.
            case stored
            /// From its folder's table.
            case segmented
        }

        let kind: Kind
        let entry: Int32
        /// The folder's table (segmented), else `nil`.
        let table: FolderTable?
        /// The entry's substream within its folder (segmented).
        let substream: Int32
        /// Where its bytes start in the archive (stored).
        let offset: Int
    }

    /// The largest file a writer decodes whole into its buffer.
    static let writerBufferSize = 8 << 20
    /// Stored files larger than this are written in pieces of this size, each checksummed first.
    static let storedPieceSize = 8 << 20

    let state: SourceState

    init(archive: ArchiveStorage, writers: Int, beforeWrite: (@Sendable (Int) async -> Void)? = nil) {
        state = SourceState(archive: archive, writers: writers, beforeWrite: beforeWrite)
    }

    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<SevenZipError>) {
        if let beforeWrite = state.beforeWrite { await beforeWrite(Int(contents.entry)) }
        let entry = state.archive.entries[Int(contents.entry)]
        let encrypted = state.archive.blamesPassword(entry.isEncrypted)
        do throws(EntryError<SevenZipError>) {
            switch contents.kind {
            case .empty:
                return
            case .decoded:
                try await writeDecoded(entry, writer: output.writerIndex, to: &output)
            case .stored:
                try await writeStored(entry, offset: contents.offset, to: &output)
            case .segmented:
                try await writeSegmented(entry, table: contents.table!, substream: Int(contents.substream), to: &output)
            }
        } catch {
            switch error {
            case .disk: throw error
            case let .source(failure): throw .source(failure.named(entry.path, encrypted: encrypted))
            }
        }
    }

    func release(_ contents: Contents) {
        // A file's chunks, whether it was written, failed, or was dropped or superseded as a duplicate.
        if contents.kind == .segmented { contents.table!.releaseAll(file: Int(contents.substream)) }
    }

    // MARK: The three ways

    /// A small file alone in its folder: decoded whole into the writer's buffer, then written.
    private nonisolated(nonsending) func writeDecoded(_ entry: SevenZipEntry, writer: Int, to output: inout FileOutput) async throws(EntryError<SevenZipError>) {
        let slot = state.slot(writer)
        let size = Int(entry.size)
        let buffer = slot.buffer(size)
        let decoded: Int
        do throws(SevenZipError) {
            let stream = try slot.decoder.start(entry.folder)
            buffer.reuse(size)
            decoded = try unsafe buffer.withOutputRawSpan(overwriting: 0..<size) { space throws(SevenZipError) -> Int in
                while space.freeCapacity > 0, try stream.read(into: &space) {}
                return space.byteCount
            }
        } catch {
            throw .source(error)
        }
        guard decoded == size else { throw .source(.sizeMismatch("", expected: UInt64(size), actual: UInt64(decoded))) }
        let bytes = buffer.bytes(0..<size)
        let crc = CRC32.checksum(bytes)
        try await Self.write(bytes, to: &output)
        buffer.giveBack(size)
        try Self.check(entry, crc: crc)
    }

    /// A stored file: straight from the mapping.
    private nonisolated(nonsending) func writeStored(_ entry: SevenZipEntry, offset: Int, to output: inout FileOutput) async throws(EntryError<SevenZipError>) {
        let size = Int(entry.size)
        let file = state.archive.file
        // Unsafe: the mapping's bytes for the entry (pack streams are checked against the file's size when the header is
        // read). Safe: `state.archive` keeps the mapping alive past this write.
        let bytes = unsafe RawSpan(_unsafeBytes: file.buffer(offset..<(offset + size)))
        var crc: UInt32 = 0
        var position = 0
        while position < size {
            let piece = bytes.extracting(position..<min(position + Self.storedPieceSize, size))
            crc = CRC32.checksum(piece, continuing: crc)
            try await Self.write(piece, to: &output)
            position += piece.byteCount
        }
        try Self.check(entry, crc: crc)
    }

    /// A file of a segmented folder: each chunk it overlaps, as it's decoded.
    private nonisolated(nonsending) func writeSegmented(
        _ entry: SevenZipEntry, table: FolderTable, substream: Int, to output: inout FileOutput
    ) async throws(EntryError<SevenZipError>) {
        let start = table.fileStarts[substream], end = table.fileStarts[substream + 1]
        guard end > start else { return try Self.check(entry, crc: 0) }
        var index = table.chunk(containing: start)
        var position = start
        var crc: UInt32 = 0
        while position < end {
            switch await table.wait(for: index) {
            case let .failed(error):
                throw .source(error)
            case let .buffer(buffer):
                let storage = table.pool.storage(buffer)
                let chunkStart = table.chunkStarts[index]
                let to = min(end, table.chunkStarts[index + 1])
                let bytes = storage.bytes((position - chunkStart)..<(to - chunkStart))
                crc = CRC32.checksum(bytes, continuing: crc)
                try await Self.write(bytes, to: &output)
                table.release(file: substream, through: index)
                position = to
                index += 1
            }
        }
        try Self.check(entry, crc: crc)
    }

    @inline(__always)
    private nonisolated(nonsending) static func write(_ bytes: RawSpan, to output: inout FileOutput) async throws(EntryError<SevenZipError>) {
        do throws(DiskError) {
            try await output.write(bytes)
        } catch {
            throw .disk(error)
        }
    }

    /// The entry's CRC, after its last write.
    @inline(__always)
    private static func check(_ entry: SevenZipEntry, crc: UInt32) throws(EntryError<SevenZipError>) {
        if let expected = entry.crc, expected != crc { throw .source(.crcMismatch("", expected: expected, actual: crc)) }
    }
}

/// A writer's decoding kit: its coder objects, and a buffer made on its first decoded file.
///
/// `@unchecked Sendable`: shared through ``SourceState``, but used only by its writer (Disk's `FileOutput.writerIndex`),
/// one job at a time.
final class WriterSlot: @unchecked Sendable {
    let decoder: FolderDecoder
    private var storage: RawStorage?

    init(archive: ArchiveStorage) {
        decoder = FolderDecoder(archive: archive)
    }

    /// The writer's buffer, made (at its full size, touched only as far as files reach) on first use.
    func buffer(_ size: Int) -> RawStorage {
        if let storage { return storage }
        let made = RawStorage(byteCount: SevenZipContentSource.writerBufferSize)
        storage = made
        return made
    }
}

/// What the source's writers share: the archive, and a decoding kit per writer. (Entries that are one item are Disk's
/// to order: a later one waits for or supersedes the earlier.)
final class SourceState: Sendable {
    let archive: ArchiveStorage
    /// A kit per writer (its coder objects are made on its first decoded file).
    private let slots: [WriterSlot]
    /// ``SevenZipExtractionOptions/beforeWrite``.
    let beforeWrite: (@Sendable (Int) async -> Void)?

    init(archive: ArchiveStorage, writers: Int, beforeWrite: (@Sendable (Int) async -> Void)? = nil) {
        self.archive = archive
        slots = (0..<max(1, writers)).map { _ in WriterSlot(archive: archive) }
        self.beforeWrite = beforeWrite
    }

    /// Writer `index`'s kit.
    func slot(_ index: Int) -> WriterSlot {
        precondition(index >= 0 && index < slots.count, "a writer index beyond the extraction's writers")
        return slots[index]
    }
}
