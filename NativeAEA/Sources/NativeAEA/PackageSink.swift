import Bytes
import BytesCompressionAsync
import Disk

// A package (`.deb`, `.rpm`) walked into the sinks every stream format has: its parts' entries go through `PackageSink`,
// which names them as the package does and keeps AppleDouble merging off (`._NAME` is a file in a package, as
// `dpkg-deb` and `cpio` leave it).

/// What a walk of a package adds to a walk of its data stream. Nil for every other archive.
struct PackageWalk: Sendable {
    /// A `.deb`'s control archive (a tar, not yet running), walked first: its entries are `DEBIAN/…`, its root `DEBIAN`.
    var control: any ChunkSource?
    /// A `.deb`'s control archive again, for a filtered extraction's second walk (not yet running).
    var lateControl: any ChunkSource?
    /// A stripped RPM payload's file table (``StreamFormat/rpm``).
    var files: RPMHeader?
    /// A `.deb` extracted onto a volume that folds case: data's `debian` is `DEBIAN` too.
    var foldsCase = false

    /// The folder a `.deb`'s control files are in, with its `/`.
    static let controlPrefix = Array("DEBIAN/".utf8)
    /// Set in the offsets (``ArchiveSink/entryStarts(at:)``) of one part's entries, to tell the parts apart: of the data
    /// part's for listings and reads (so control's entries sort first), of the control part's for an extraction (whose
    /// second walk, for hard links, reads the data alone). A stream is far shorter.
    static let partBit = 1 << 56

    /// The data part's offset mark in a listing or a read: none when there's no other part to tell it from.
    var listingBit: Int { control == nil ? 0 : Self.partBit }

    /// Walks the control archive into `base`, running its decoding for as long as that takes. `prepared` is called with
    /// its pool before any entry.
    nonisolated(nonsending) func walkControl<Base: ArchiveSink & ~Copyable>(
        into base: inout Base, offsetBit: Int, observing: (any ChunkSource) -> any ChunkSource = { $0 },
        prepared: (BlockBufferPool, inout Base) -> Void = { _, _ in }
    ) async throws(AEAError) {
        guard let control else { return }
        try await Self.walkControl(observing(control), into: &base, offsetBit: offsetBit, prepared: prepared)
    }

    private nonisolated(nonsending) static func walkControl<Source: ChunkSource, Base: ArchiveSink & ~Copyable>(
        _ source: Source, into base: inout Base, offsetBit: Int, prepared: (BlockBufferPool, inout Base) -> Void
    ) async throws(AEAError) {
        var sink = PackageSink(base: consume base, prefix: controlPrefix, offsetBit: offsetBit)
        let failure: AEAError? = await source.withDecoding { _ in
            do throws(AEAError) {
                try await source.prepare()
                prepared(source.pool, &sink.base)
                try await StreamFormat.tar.walk(source, into: &sink)
                return nil
            } catch {
                return error
            }
        }
        source.stop(nil)
        base = sink.release()
        if let failure { throw failure }
    }

    /// Walks the data stream (the caller runs its decoding) into `base`.
    ///
    /// - Parameter reservesControl: An extraction of a `.deb`: a data entry whose first component is `DEBIAN` is refused,
    ///   as `dpkg-deb -R` fails on one.
    nonisolated(nonsending) func walkData<Base: ArchiveSink & ~Copyable>(
        _ source: some ChunkSource, format: StreamFormat, into base: inout Base, offsetBit: Int, reservesControl: Bool = false
    ) async throws(AEAError) {
        var sink = PackageSink(base: consume base, prefix: [], offsetBit: offsetBit)
        sink.reserved = reservesControl && control != nil ? (foldsCase ? .anyCase : .exact) : .none
        do throws(AEAError) {
            try await format.walk(source, into: &sink, files: files)
        } catch {
            base = sink.release()
            throw error
        }
        base = sink.release()
    }
}

/// A package part's entries on their way to `Base`: names put under `prefix`, offsets marked with `offsetBit`, `._NAME`
/// entries left as files.
struct PackageSink<Base: ArchiveSink & ~Copyable>: ArchiveSink, ~Copyable {
    enum Reserved { case none, exact, anyCase }

    var base: Base
    /// What every name goes under, ending `/`; empty for names as they are.
    let prefix: [UInt8]
    let offsetBit: Int
    /// The data part of a `.deb`'s extraction: `DEBIAN` isn't its to hold.
    var reserved = Reserved.none
    /// The prefixed name and link targets, the header the base's ranges are of: reused.
    private var names: [UInt8] = []

    init(base: consuming Base, prefix: [UInt8], offsetBit: Int) {
        self.base = base
        self.prefix = prefix
        self.offsetBit = offsetBit
    }

    consuming func release() -> Base { base }

    var maximumMetadataByteCount: Int { base.maximumMetadataByteCount }
    var maximumAppleDoubleByteCount: Int { 0 }
    var isWalkComplete: Bool { base.isWalkComplete }

    mutating func entryStarts(at offset: Int) {
        base.entryStarts(at: offset | offsetBit)
    }

    nonisolated(nonsending) mutating func entry(_ entry: AAEntryHeader, header: RawSpan, buffer: Int) async throws(AEAError) {
        guard !prefix.isEmpty else {
            if reserved != .none { try refuseReserved(entry, header: header) }
            try await base.entry(entry, header: header, buffer: buffer)
            return
        }
        var renamed = entry
        names.removeAll(keepingCapacity: true)
        func append(_ range: AAHeaderRange, under prefix: [UInt8]) -> AAHeaderRange {
            let start = names.count
            names.append(contentsOf: prefix)
            names.append(copying: header.extracting(range.offset..<(range.offset + range.count)))
            // The root: the folder itself.
            if range.count == 0, !prefix.isEmpty { names.removeLast() }
            return AAHeaderRange(offset: start, count: names.count - start)
        }
        if let path = entry.path { renamed.path = append(path, under: prefix) }
        // A symbolic link's target is relative to its place: as it is. A hard link names another entry: renamed with it.
        if let target = entry.linkTarget { renamed.linkTarget = append(target, under: []) }
        if let target = entry.hardLinkTarget { renamed.hardLinkTarget = append(target, under: prefix) }
        try await base.entry(renamed, header: names.span.bytes, buffer: buffer)
    }

    /// Throws for a data entry that would be, or be in, the control files' folder.
    private func refuseReserved(_ entry: AAEntryHeader, header: RawSpan) throws(AEAError) {
        if let path = entry.path { try refuseReserved(path, header: header) }
        // A hard link into the folder would be one file with a control file.
        if let target = entry.hardLinkTarget { try refuseReserved(target, header: header) }
    }

    private func refuseReserved(_ range: AAHeaderRange, header: RawSpan) throws(AEAError) {
        var start = range.offset
        let end = range.offset + range.count
        while start < end, header.byte(at: start) == 0x2F || header.byte(at: start) == 0x2E && start + 1 < end && header.byte(at: start + 1) == 0x2F {
            start += header.byte(at: start) == 0x2F ? 1 : 2
        }
        guard end - start >= 6, end - start == 6 || header.byte(at: start + 6) == 0x2F else { return }
        let folded: UInt8 = reserved == .anyCase ? 0x20 : 0
        for index in 0..<6 where header.byte(at: start + index) | folded != Self.controlName[index] | folded {
            return
        }
        throw .reservedPath(String(decoding: header.extracting(start..<end), as: UTF8.self))
    }

    private static var controlName: InlineArray<6, UInt8> { [0x44, 0x45, 0x42, 0x49, 0x41, 0x4E] } // "DEBIAN"

    nonisolated(nonsending) mutating func data(_ bytes: RawSpan, offset: Int, fileOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {
        try await base.data(bytes, offset: offset, fileOffset: fileOffset, buffer: buffer, segment: segment)
    }

    nonisolated(nonsending) mutating func sparse(_ map: SparseMap) async throws(AEAError) {
        try await base.sparse(map)
    }

    nonisolated(nonsending) mutating func sparseData(_ bytes: RawSpan, offset: Int, storedOffset: Int, buffer: Int, segment: Int) async throws(AEAError) {
        try await base.sparseData(bytes, offset: offset, storedOffset: storedOffset, buffer: buffer, segment: segment)
    }

    mutating func metadata(_ blob: AAMetadataBlob, _ bytes: RawSpan, offset: Int) throws(AEAError) {
        try base.metadata(blob, bytes, offset: offset)
    }

    nonisolated(nonsending) mutating func endEntry() async throws(AEAError) {
        try await base.endEntry()
    }

    mutating func attachments(attributes: RawSpan, accessControlList: RawSpan, toPath path: RawSpan) throws(AEAError) {
        try base.attachments(attributes: attributes, accessControlList: accessControlList, toPath: path)
    }
}
