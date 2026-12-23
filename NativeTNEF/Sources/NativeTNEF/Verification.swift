import Bytes
public import BytesAsync
import Disk

/// An entry that didn't verify.
public struct TNEFFailure: Error, Sendable, Hashable, CustomStringConvertible {
    /// The entry's path, or the archive's for its own damage.
    public let path: String
    public let error: TNEFError

    public var description: String { "\(path): \(error)" }
}

public extension TNEFArchive {
    /// Sums every attachment, writing nothing: on every core by default, largest first.
    ///
    /// - Parameter workers: The most attachments to sum at once.
    /// - Returns: The entries that failed, in the archive's order, then ``damage``. Empty means everything is intact.
    /// - Throws: ``TNEFError/cancelled`` if cancelled before every file was checked.
    @concurrent
    func verify(workers: Int = SystemResources.current.cores) async throws(TNEFError) -> [TNEFFailure] {
        guard let failures = await checkEach(FileChecks(archive: self), workers: workers) else { throw .cancelled }
        var named = failures.map { failure in
            let path = path(of: failure.item)
            return TNEFFailure(path: path, error: failure.error.named(path))
        }
        if let damage { named.append(TNEFFailure(path: path.string, error: damage)) }
        return named
    }
}

/// The files as `checkEach` checks them.
private struct FileChecks: ItemChecker {
    let archive: TNEFArchive

    var itemCount: Int { archive.records.count }

    func size(of item: Int) -> UInt64? { archive.records[item].kind == .file ? UInt64(archive.records[item].payload.count) : nil }

    func makeState() -> PayloadPump { PayloadPump(readsWhole: true) }

    nonisolated(nonsending) func check(_ item: Int, with pump: inout PayloadPump) async -> ItemCheck<TNEFError> {
        let record = archive.records[item]
        do throws(TNEFError) {
            if record.isTruncated { throw .truncated("") }
            if let lack = record.lack { throw lack.error }
            let sum = try await pump.pump(record.payloadToRead, of: archive.file, checksum: AttributeSum.self, failure: { TNEFError($0) }) {
                (_: RawSpan) async throws(TNEFError) in
            }
            if record.hasSum, sum != record.sum { throw .checksumMismatch("", expected: record.sum, actual: sum) }
            return .intact
        } catch {
            return error == .cancelled ? .stopped : .failed(error)
        }
    }
}
