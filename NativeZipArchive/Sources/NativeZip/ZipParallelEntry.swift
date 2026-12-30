internal import Bytes
internal import BytesAsync
internal import BytesCompression
internal import BytesCompressionAsync
import Disk

// A large entry decoded by several tasks (BytesCompressionAsync's `ParallelStreamSource.makeShare`), as far as the others leave cores idle (BytesAsync's
// `DecodingShares`).

package extension ZipEntry {
    /// Bytes of its decoding: what it says it decodes to, but no more than DEFLATE makes of its payload (a claim is no work), and nothing if it's stored.
    var decodingWork: UInt64 {
        guard kind == .file, method != ZipArchive.Method.stored else { return 0 }
        let (most, overflow) = compressedSize.multipliedReportingOverflow(by: 1032)
        return min(uncompressedSize, overflow ? .max : most, 1 << 40)
    }
}

/// The engine's failure, for an entry to put its name to.
struct ZipStreamFailure: BlockDecodingFailure {
    let error: BlockDecodingError

    init(_ error: BlockDecodingError) { self.error = error }

    func named(_ entry: ZipEntry) -> ZipError {
        switch error {
        case .cancelled: .cancelled
        case let .decoding(error, _, _): ZipError(decoding: error, entry.path)
        // Of Apple's framed streams, and of one that isn't compressed: never made here.
        case .framing, .notCompressed: .decoding(.invalidValue, entry.path)
        }
    }
}

extension ZipArchive {
    /// An unencrypted entry's payload, decoded by up to `lanes` tasks; `nil` where its method, its size, or how it was compressed leaves nothing to split.
    static func laneSource(
        for entry: ZipEntry, _ payload: Range<Int>, in file: MappedFile, lanes: Int, on system: SystemResources, into output: DecodedOutput, readsWhole: Bool
    ) -> any StreamingBlockSource<ZipStreamFailure>? {
        guard !entry.isEncrypted, let format = DecompressionFormat(zipMethod: entry.method, uncompressedSize: Int(exactly: entry.uncompressedSize)) else { return nil }
        // Unsafe: the mapping's bytes. Safe: the stage keeps the mapping.
        let stage = unsafe MappedBlockStage<ZipStreamFailure>(file.buffer(0..<file.count), keeping: file) { file.readAhead(at: $0, within: readsWhole ? 0..<file.count : $1) }
        return ParallelStreamSource.makeShare(
            of: payload, in: stage, format: format, lanes: lanes, on: system, into: output, expectedSize: Int(exactly: entry.uncompressedSize), budget: system.dictionaryMemory
        )
    }

    /// Reads an entry from its source: hands `body` its bytes in order, and checks its size and CRC-32 after the last.
    ///
    /// - Parameter failure: Makes the entry's error the caller's.
    nonisolated(nonsending) static func read<Failure: Error>(
        _ entry: ZipEntry, from source: any StreamingBlockSource<ZipStreamFailure>, _ part: inout DecodingShares.Part, failure: (ZipError) -> Failure,
        _ body: nonisolated(nonsending) (RawSpan) async throws(Failure) -> Void
    ) async throws(Failure) {
        var crc: UInt = 0
        var written: UInt64 = 0
        try await source.forEachBlock(failure: { failure($0.named(entry)) }) { bytes throws(Failure) in
            written += UInt64(bytes.byteCount)
            part.add(bytes.byteCount)
            guard written <= entry.uncompressedSize else { throw failure(.sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: written)) }
            crc = ZipDecoder.crc32(crc, bytes)
            try await body(bytes)
        }
        try rethrowing(as: failure) { () throws(ZipError) in try check(entry, written: written, crc: crc) }
    }
}
