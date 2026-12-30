import Bytes
import BytesAsync
import BytesCompression
import BytesCompressionAsync
import BytesCrypto
import Disk

// A large member decoded by several tasks (BytesCompressionAsync's `ParallelStreamSource.makeShare`), as far as the others leave cores idle (BytesAsync's
// `DecodingShares`). The checks are ``XARStepper``'s, in its order: the stored bytes' checksum before anything is decoded, then the size and the data's checksum.

/// What's left to decode of an archive with a large member, and on what.
struct XARLanes: Sendable {
    private let shares: DecodingShares
    private let system: SystemResources
    private let limit: Int?
    private let onSplit: (@Sendable (Int) -> Void)?

    /// All that will go through ``decode(_:in:with:into:_:)``.
    struct Work {
        fileprivate var byteCount: UInt64 = 0, hasLarge = false

        mutating func add(_ data: XARDataRef) {
            let work = XARLanes.work(of: data)
            byteCount &+= work
            hasLarge = hasLarge || work >= DecodingShares.leastByteCount
        }
    }

    /// - Parameter limit: The most tasks for all of it, if someone has set it.
    /// - Returns: `nil` without a large member: nobody has to count then.
    init?(_ work: Work, on system: SystemResources, atMost limit: Int?, onSplit: (@Sendable (Int) -> Void)?) {
        guard work.hasLarge else { return nil }
        (self.system, self.limit, self.onSplit) = (system, limit, onSplit)
        // (Made here: a property's own value is made before the `guard`.)
        shares = DecodingShares()
        shares.add(work.byteCount)
    }

    /// Bytes of decoding: none for what's stored.
    private static func work(of data: XARDataRef) -> UInt64 { data.encoding == .none ? 0 : UInt64(clamping: XARCatalog.plausibleSize(data)) }

    /// Decodes a member's data with several tasks, if that's worth it, handing `body` its bytes in order, and checks it.
    ///
    /// - Returns: `false` if it's for the reader to decode: nothing was handed out.
    ///
    /// (Out of line: in who calls it, its frame would be more than a task's first memory holds, a malloc for each.)
    @inline(never)
    nonisolated(nonsending) func decode(
        _ data: XARDataRef, in archive: XARArchive, with reader: inout XARMemberReader, into output: DecodedOutput,
        _ body: nonisolated(nonsending) (RawSpan) async throws(XARError) -> Void
    ) async throws(XARError) -> Bool {
        let work = Self.work(of: data)
        guard work >= DecodingShares.leastByteCount else {
            if work > 0 { shares.begin(work, batched: &reader.begun) }
            return false
        }
        var part = shares.begin(work, on: system, atMost: limit)
        let file = archive.file, whole = reader.readAhead.readsWhole
        guard part.lanes > 1, XARCatalog.isWithinHeap(data, heapSize: file.count - archive.heapStart) else { return try await decodeAlone(data, in: archive, with: &reader, &part, body) }
        let stored = (archive.heapStart + data.offset)..<(archive.heapStart + data.offset + data.length)
        // (What's wrong with a header, the reader says.)
        guard let (format, skip) = try? XARMemberReader.format(data, file.bytes.extracting(stored), in: archive.catalog) else {
            return try await decodeAlone(data, in: archive, with: &reader, &part, body)
        }
        // Unsafe: the mapping's bytes. Safe: the stage keeps the mapping.
        let stage = unsafe MappedBlockStage<XARLaneFailure>(file.buffer(0..<file.count), keeping: file) { file.readAhead(at: $0, within: whole ? 0..<file.count : $1) }
        guard let source = ParallelStreamSource.makeShare(
            of: (stored.lowerBound + skip)..<stored.upperBound, in: stage, format: format, lanes: part.lanes, on: system, into: output, expectedSize: data.size,
            budget: system.dictionaryMemory
        ) else { return try await decodeAlone(data, in: archive, with: &reader, &part, body) }
        onSplit?(data.size)
        try XARStepper.checkStored(data, stored, in: archive, readsWhole: whole)
        var digest = data.extracted.kind.map { HashAlgorithm.Hasher($0) }
        var produced = 0
        try await source.forEachBlock(failure: \.failure) { bytes throws(XARError) in
            produced += bytes.byteCount
            guard produced <= data.size else { throw .sizeMismatch("") }
            part.add(bytes.byteCount)
            digest?.update(bytes)
            try await body(bytes)
        }
        guard produced == data.size else { throw .sizeMismatch("") }
        let catalog = archive.catalog
        if let digest, !digest.finalize(matching: catalog.text(data.extracted.digest)) { throw .checksumMismatch("", .extracted) }
        return true
    }

    /// A large member that one task decodes, counted as it is.
    private nonisolated(nonsending) func decodeAlone(
        _ data: XARDataRef, in archive: XARArchive, with reader: inout XARMemberReader, _ part: inout DecodingShares.Part,
        _ body: nonisolated(nonsending) (RawSpan) async throws(XARError) -> Void
    ) async throws(XARError) -> Bool {
        var stepper = XARStepper(data: data)
        // Unsafe: a piece in the reader's buffer or the mapping. Safe: handed on before the next step reuses the buffer.
        while let piece = try unsafe stepper.next(with: &reader, in: archive) {
            part.add(piece.count)
            try await body(unsafe RawSpan(_unsafeBytes: piece))
        }
        return true
    }
}

/// The engine's failure, as ``XARStepper`` would say it.
struct XARLaneFailure: BlockDecodingFailure {
    let failure: XARError

    init(_ error: BlockDecodingError) {
        failure = switch error {
        case .cancelled: .cancelled
        case let .decoding(error, _, _): .decoding(error, "")
        // Of Apple's framed streams, and of one that isn't compressed: never made here.
        case .framing, .notCompressed: .decoding(.invalidValue, "")
        }
    }
}
