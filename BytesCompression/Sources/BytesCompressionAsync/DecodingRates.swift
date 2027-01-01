internal import BytesAsync
public import BytesCompression

public extension DecompressionFormat {
    /// Decoded bytes a second one performance core of an M3 Ultra makes of this format, roughly (decoded bytes over CPU
    /// time, Silesia's files, 2026-12-21; NativeArchives/RESULTS.md, "The sweeps behind the rules"): what
    /// `SystemResources.decoders(decodingAt:into:)` weighs against writing. Rounded down where content varies: a rate too
    /// low costs a few decoders waiting, one too high costs time.
    var decodingRate: Double {
        switch self {
        case .lz4, .lz4Frame: 2.4e9
        case .lzbitmap: 2.4e9
        case .lzfse, .lzvn: 1.6e9
        case .zstd: 1.4e9
        case .deflate: 1.1e9
        case .bzip2, .lzma, .lzma2, .xz, .lzip: 0.15e9
        // Not measured, and taken for slow, which starts more decoders.
        case .deflate64, .brotli, .lzraven, .lzw: 0.3e9
        case .stuffIt, .ppmd7z, .ppmdZip: 0.05e9
        case .lha(.lh1, _): 0.2e9
        case .lha: 0.8e9
        case .pkzip: 0.5e9
        }
    }
}

extension SystemResources {
    /// XXH32 over an LZ4 frame's content, in order: 1,060 MB in 101 ms.
    static let contentChecksumRate = 10.5e9

    /// The most decoders an LZ4 stream with content checksums keeps busy: the checksum takes the frame's bytes in order,
    /// about as fast as five cores decode them. (Measured: 4 with 4 MiB blocks, 6 with 64 KiB blocks; 32 took 29% more
    /// CPU for the same time.)
    var contentChecksumDecoders: Int {
        decoders(decodingAt: DecompressionFormat.lz4Frame.decodingRate, consumedInOrderAt: Self.contentChecksumRate)
    }
}
