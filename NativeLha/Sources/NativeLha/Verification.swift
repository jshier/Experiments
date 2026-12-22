import Bytes
public import BytesAsync
import BytesCompression
import Disk

/// An entry that didn't verify.
public struct LhaFailure: Error, Sendable, Hashable, CustomStringConvertible {
    /// The entry's path, or the archive's for its own damage.
    public let path: String
    public let error: LhaError

    public var description: String { "\(path): \(error)" }
}

public extension LhaArchive {
    /// Decodes every file and checks its size and CRC-16, writing nothing: on every core by default, largest files first.
    ///
    /// - Parameter workers: The most files to decode at once.
    /// - Returns: The entries that failed, in the archive's order, then ``damage``. Empty means everything is intact (a file
    ///   whose header states no CRC is checked for its size only).
    /// - Throws: ``LhaError/cancelled`` if cancelled before every file was checked.
    @concurrent
    func verify(workers: Int = SystemResources.current.cores) async throws(LhaError) -> [LhaFailure] {
        guard let failures = await checkEach(FileChecks(archive: self), workers: workers) else { throw .cancelled }
        var named = failures.map { failure in
            let path = path(of: failure.item)
            return LhaFailure(path: path, error: failure.error.named(path))
        }
        if let damage { named.append(LhaFailure(path: path.string, error: damage)) }
        return named
    }

    /// Decodes a file and checks it.
    internal nonisolated(nonsending) func check(_ position: Int, with pump: PayloadPump, overlaps: Bool) async throws(LhaError) {
        let record = records[position]
        try LhaExtractor.check(record)
        let crc = try await pump.pump(
            record.payloadToRead!, of: file, checksum: CRC16ARC.self, overlaps: overlaps, failure: { LhaError($0) }
        ) { (_: RawSpan) async throws(LhaError) in }
        if let stored = record.crc, stored != crc { throw .crcMismatch("", expected: stored, actual: crc) }
    }
}

/// The files as `checkEach` checks them: each decoded by a worker's pump.
private struct FileChecks: ItemChecker {
    let archive: LhaArchive

    var itemCount: Int { archive.records.count }

    func size(of item: Int) -> UInt64? { archive.records[item].kind == .file ? UInt64(archive.records[item].size) : nil }

    func makeState() -> PayloadPump { PayloadPump(readsWhole: true) }

    nonisolated(nonsending) func check(_ item: Int, with pump: inout PayloadPump) async -> ItemCheck<LhaError> {
        do throws(LhaError) {
            // Beside other workers, large files aren't decoded in a task of their own: every core is busy.
            try await archive.check(item, with: pump, overlaps: false)
            return .intact
        } catch {
            return error == .cancelled ? .stopped : .failed(error)
        }
    }
}
