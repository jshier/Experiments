import Bytes
import BytesCompression

/// `ParallelInflater` with its input cut into pieces far smaller than it cuts them itself, so that a few kilobytes take every way through it: for
/// fuzzing (`Fuzzing`), which can't use what's only the package's.
public struct SmallPieces: ~Copyable {
    private var inflater: ParallelInflater

    /// - Parameters:
    ///   - lanes: How many threads take part.
    ///   - windowByteCount: The input bytes in which one piece begins, 16 or more.
    public init(lanes: Int, windowByteCount: Int) {
        var sizes = ParallelInflater.Sizes()
        (sizes.window, sizes.leastWindow, sizes.windowOutput) = (windowByteCount, windowByteCount, 32 << 10)
        (sizes.output, sizes.notes) = (64 << 10, 2 << 10)
        inflater = ParallelInflater(lanes: lanes, sizes: sizes)
    }

    /// The output of a raw DEFLATE stream that makes `byteCount` bytes, and where the stream ended; `nil` if it doesn't, or is damaged.
    public mutating func decompress(_ input: RawSpan, expecting byteCount: Int) -> (output: [UInt8], consumed: Int)? {
        var output: [UInt8] = []
        output.reserveCapacity(byteCount)
        let end = inflater.decompress(input, expecting: byteCount) { bytes in
            output.append(copying: bytes)
            return bytes.byteCount
        }
        guard let end else { return nil }
        return (output, end.consumed)
    }
}
