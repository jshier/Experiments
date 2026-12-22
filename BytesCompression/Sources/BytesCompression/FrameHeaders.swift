import Bytes

/// What a compressed frame's header states, read without decoding: for containers that plan with it (a memory budget, how
/// frames divide among workers).
public enum FrameHeaders {
    /// The bytes that hold any header read here.
    public static var maximumByteCount: Int { max(18, LZ4FrameDescriptor.maximumSize) }

    /// A Zstandard frame's header, or a skippable frame's (which the LZ4 frame format shares).
    public enum Zstandard: Sendable, Hashable {
        /// A frame: the history a decoder keeps for it, in bytes.
        case frame(windowSize: UInt64)
        /// User data, skipped: the frame's whole size, its 8-byte header included.
        case skippable(byteCount: Int)
    }

    /// The Zstandard or skippable frame `bytes` start with; `nil` for anything else, or when they end inside the header.
    public static func zstandard(_ bytes: RawSpan) -> Zstandard? {
        guard let header = try? ZstdFrameHeader.parse(bytes) else { return nil }
        if header.isSkippable { return .skippable(byteCount: 8 + Int(header.contentSize ?? 0)) }
        return .frame(windowSize: header.windowSize)
    }

    /// What the LZ4 frame `bytes` start with says it decodes to; `nil` when it doesn't say, for anything else, and when
    /// they end inside the header.
    public static func lz4ContentSize(_ bytes: RawSpan) -> Int? {
        guard bytes.byteCount >= 4, UInt32(littleEndian: bytes.load(fromByteOffset: 0, as: UInt32.self)) == LZ4FrameDescriptor.magic else { return nil }
        return (try? LZ4FrameDescriptor(parsing: bytes))?.contentSize
    }
}
