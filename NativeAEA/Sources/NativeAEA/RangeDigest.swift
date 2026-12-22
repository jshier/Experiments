import Bytes
import BytesCrypto
import Disk

/// The digest of a range of a file compared with the one its container states (a `.xip`'s content, an RPM's payload):
/// positioned reads of up to 4 MiB into one buffer, made once, run as a child task beside the decoding.
struct RangeDigestCheck<Hash: HashFunction>: Sendable {
    let file: InputFile
    let range: Range<Int>
    let expected: [UInt8]
    /// What the digest covers, for the failure.
    let what: String

    /// Hashes the range: `nil` if it matches, the failure otherwise (or ``AEAError/cancelled``, checked between reads).
    ///
    /// `@concurrent`: background work (gigabytes of reads and hashing) run beside a decoding in an `async let`, so it
    /// never runs on its caller's executor, whatever the module's default isolation for `async` functions.
    @concurrent
    func run() async -> AEAError? {
        var buffer = [UInt8](repeating: 0, count: max(1, min(4 << 20, range.count)))
        var hash = Hash()
        var offset = range.lowerBound
        while offset < range.upperBound {
            if Task.isCancelled { return .cancelled }
            let piece = min(buffer.count, range.upperBound - offset)
            do throws(DiskError) {
                try buffer.withOutputRawSpan { output throws(DiskError) in try file.read(at: offset, count: piece, into: &output) }
            } catch {
                return AEAError(error)
            }
            hash.update(buffer.span.bytes.extracting(0..<piece))
            offset += piece
        }
        var digest = [UInt8](repeating: 0, count: Hash.digestByteCount)
        var room = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &room)
        hash.finalize(into: &bytes)
        return digest.span.bytes.bytesEqual(expected.span.bytes) ? nil : .authenticationFailed(what)
    }
}
