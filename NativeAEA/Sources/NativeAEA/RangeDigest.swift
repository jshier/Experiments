import Bytes
import BytesCrypto
import Disk

/// A checksum its container states for a range of a file, in a style known only when it's read (a XAR table of contents'): checked
/// by ``check(_:of:)`` beside what decodes the range.
struct RangeChecksum: Sendable {
    let kind: XARDigest.Kind
    let digest: [UInt8]
    /// What the checksum covers, for the failure.
    let what: String

    /// Hashes `range` of `file`: `nil` if it matches, the failure otherwise (``RangeDigestCheck/run()``).
    func check(_ file: InputFile, _ range: Range<Int>) async -> AEAError? {
        switch kind {
        case .sha1: await RangeDigestCheck<SHA1>(file: file, range: range, expected: digest, what: what).run()
        case .sha256: await RangeDigestCheck<SHA256>(file: file, range: range, expected: digest, what: what).run()
        case .sha512: await RangeDigestCheck<SHA512>(file: file, range: range, expected: digest, what: what).run()
        case .md5: await RangeDigestCheck<MD5>(file: file, range: range, expected: digest, what: what).run()
        }
    }
}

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
