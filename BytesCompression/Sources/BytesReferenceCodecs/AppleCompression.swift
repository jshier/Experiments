#if canImport(Compression)
internal import Compression
#endif

/// Apple's Compression, through its buffer API (`compression_encode_buffer`, `compression_decode_buffer`): a reference
/// for differential tests and comparison benchmarks where Apple's frameworks are (``isAvailable``).
///
/// The API compiles everywhere. Elsewhere (Linux) nothing can call into it: tests gate on ``isAvailable`` (BytesTesting's
/// `.appleReference("Compression")` trait), and benchmarks register Compression's rows only where it's available. A call
/// that gets through anyway traps, saying so.
public enum AppleCompression {
    /// Whether Compression is here to call.
    #if canImport(Compression)
    public static let isAvailable = true
    #else
    public static let isAvailable = false
    #endif

    /// Compression's codecs, named here so callers don't need the framework.
    public enum Algorithm: Sendable, Hashable, CaseIterable {
        /// LZFSE (`COMPRESSION_LZFSE`): `bvx2`/`bvxn`/`bvx-` blocks ending in `bvx$`.
        case lzfse
        /// LZ4 in Apple's frame (`COMPRESSION_LZ4`): `bv41` blocks ending in `bv4$`.
        case lz4
        /// Raw LZ4 blocks (`COMPRESSION_LZ4_RAW`).
        case lz4Raw
        /// LZBITMAP (`COMPRESSION_LZBITMAP`).
        case lzbitmap
        /// LZRAVEN (`COMPRESSION_LZRAVEN`).
        case lzraven
        /// LZMA in xz's container (`COMPRESSION_LZMA`), preset 6.
        case lzma
        /// Raw DEFLATE (`COMPRESSION_ZLIB`, which despite its name has no zlib header), level 5.
        case zlib
        /// Brotli (`COMPRESSION_BROTLI`).
        case brotli
        /// Raw LZVN: the buffer API's undocumented algorithm 0x900 (APFS `decmpfs` type 8).
        case lzvnRaw
    }

    /// Compression's encoding of `data` with `algorithm`, given room for any input.
    ///
    /// - Parameters:
    ///   - data: The bytes.
    ///   - algorithm: The codec.
    /// - Returns: The stream. Traps if Compression fails, or isn't available.
    public static func encode(_ data: [UInt8], _ algorithm: Algorithm) -> [UInt8] {
        let result = encode(data, algorithm, capacity: data.count + data.count / 8 + 4096)
        precondition(result != nil || data.isEmpty, "compression_encode_buffer failed")
        return result ?? []
    }

    /// Compression's encoding of `data` with `algorithm` into exactly `capacity` bytes of room.
    ///
    /// - Parameters:
    ///   - data: The bytes.
    ///   - algorithm: The codec.
    ///   - capacity: The room it gets (an encoder's output can depend on it).
    /// - Returns: The stream, or `nil` where Compression fails (returns 0). Traps if Compression isn't available.
    public static func encode(_ data: [UInt8], _ algorithm: Algorithm, capacity: Int) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: max(capacity, 1))
        let size = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { output in
                encode(input, into: UnsafeMutableRawBufferPointer(rebasing: output[..<capacity]), algorithm, scratch: nil)
            }
        }
        return size == 0 ? nil : Array(output[..<size])
    }

    /// Compression's decoding of `data` into at most `capacity` bytes. (Its buffer API stops when the output is
    /// full and returns that count, so a stream missing its end still "decodes"; 0 is its only failure.)
    ///
    /// - Parameters:
    ///   - data: The stream.
    ///   - capacity: The most bytes to decode.
    ///   - algorithm: The codec.
    /// - Returns: The bytes Compression produced (none if it failed). Traps if Compression isn't available.
    public static func decode(_ data: [UInt8], capacity: Int, _ algorithm: Algorithm) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: max(capacity, 1))
        let size = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { output in decode(input, into: output, algorithm, scratch: nil) }
        }
        return Array(output[..<size])
    }

    /// `compression_encode_buffer`: `input` encoded into `output`.
    ///
    /// - Parameters:
    ///   - input: The bytes (may be empty).
    ///   - output: The room.
    ///   - algorithm: The codec.
    ///   - scratch: ``scratchByteCount(_:encoding:)`` bytes, or `nil` for Compression to allocate its own.
    /// - Returns: The bytes written to `output`; 0 where Compression fails. Traps if Compression isn't available.
    public static func encode(
        _ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer, _ algorithm: Algorithm,
        scratch: UnsafeMutableRawPointer?
    ) -> Int {
        #if canImport(Compression)
        compression_encode_buffer(
            output.baseAddress!.assumingMemoryBound(to: UInt8.self), output.count,
            (input.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!).assumingMemoryBound(to: UInt8.self), input.count,
            scratch, algorithm.value
        )
        #else
        unavailable()
        #endif
    }

    /// `compression_decode_buffer`: `input` decoded into `output`, which it fills at most.
    ///
    /// - Parameters:
    ///   - input: The stream (may be empty).
    ///   - output: The room.
    ///   - algorithm: The codec.
    ///   - scratch: ``scratchByteCount(_:encoding:)`` bytes, or `nil` for Compression to allocate its own.
    /// - Returns: The bytes written to `output`; 0 where Compression fails. Traps if Compression isn't available.
    public static func decode(
        _ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer, _ algorithm: Algorithm,
        scratch: UnsafeMutableRawPointer?
    ) -> Int {
        #if canImport(Compression)
        compression_decode_buffer(
            output.baseAddress!.assumingMemoryBound(to: UInt8.self), output.count,
            (input.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!).assumingMemoryBound(to: UInt8.self), input.count,
            scratch, algorithm.value
        )
        #else
        unavailable()
        #endif
    }

    /// The scratch buffer's size the buffer API asks for `algorithm`, encoding or decoding (at least 1).
    ///
    /// - Parameters:
    ///   - algorithm: The codec.
    ///   - encoding: Whether for encoding (else decoding).
    /// - Returns: The bytes. Traps if Compression isn't available.
    public static func scratchByteCount(_ algorithm: Algorithm, encoding: Bool) -> Int {
        #if canImport(Compression)
        max(
            1,
            encoding ? compression_encode_scratch_buffer_size(algorithm.value) : compression_decode_scratch_buffer_size(algorithm.value)
        )
        #else
        unavailable()
        #endif
    }

    /// One algorithm's buffer API with its scratch buffers made once (64-byte aligned), for benchmark loops that would
    /// otherwise measure Compression's own scratch allocation.
    public final class Codec: @unchecked Sendable {
        /// The codec.
        public let algorithm: Algorithm
        private let encodeScratch: UnsafeMutableRawPointer
        private let decodeScratch: UnsafeMutableRawPointer

        /// The codec's scratch buffers, made now. (Not thread-safe to use from two threads at once: the scratch is shared.)
        ///
        /// - Parameter algorithm: The codec. Traps if Compression isn't available.
        public init(_ algorithm: Algorithm) {
            self.algorithm = algorithm
            encodeScratch = .allocate(byteCount: AppleCompression.scratchByteCount(algorithm, encoding: true), alignment: 64)
            decodeScratch = .allocate(byteCount: AppleCompression.scratchByteCount(algorithm, encoding: false), alignment: 64)
        }

        deinit {
            encodeScratch.deallocate()
            decodeScratch.deallocate()
        }

        /// `input` encoded into `output` with the codec's scratch.
        ///
        /// - Parameters:
        ///   - input: The bytes.
        ///   - output: The room.
        /// - Returns: The bytes written; 0 where Compression fails.
        public func encode(_ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) -> Int {
            AppleCompression.encode(input, into: output, algorithm, scratch: encodeScratch)
        }

        /// `input` decoded into `output` with the codec's scratch.
        ///
        /// - Parameters:
        ///   - input: The stream.
        ///   - output: The room, which it fills at most.
        /// - Returns: The bytes written; 0 where Compression fails.
        public func decode(_ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) -> Int {
            AppleCompression.decode(input, into: output, algorithm, scratch: decodeScratch)
        }

        /// `input` encoded into `output`'s storage with the codec's scratch.
        ///
        /// - Parameters:
        ///   - input: The bytes.
        ///   - output: The room: its whole count.
        /// - Returns: The bytes written; 0 where Compression fails.
        public func encode(_ input: [UInt8], into output: inout [UInt8]) -> Int {
            input.withUnsafeBytes { input in output.withUnsafeMutableBytes { encode(input, into: $0) } }
        }

        /// `input` decoded into `output`'s storage with the codec's scratch.
        ///
        /// - Parameters:
        ///   - input: The stream.
        ///   - output: The room: its whole count.
        /// - Returns: The bytes written; 0 where Compression fails.
        public func decode(_ input: [UInt8], into output: inout [UInt8]) -> Int {
            input.withUnsafeBytes { input in output.withUnsafeMutableBytes { decode(input, into: $0) } }
        }
    }

    #if !canImport(Compression)
    private static func unavailable() -> Never {
        preconditionFailure("Apple's Compression isn't available here: gate the caller on AppleCompression.isAvailable")
    }
    #endif
}

#if canImport(Compression)
extension AppleCompression.Algorithm {
    /// The framework's constant.
    var value: compression_algorithm {
        switch self {
        case .lzfse: COMPRESSION_LZFSE
        case .lz4: COMPRESSION_LZ4
        case .lz4Raw: COMPRESSION_LZ4_RAW
        case .lzbitmap: COMPRESSION_LZBITMAP
        case .lzraven: COMPRESSION_LZRAVEN
        case .lzma: COMPRESSION_LZMA
        case .zlib: COMPRESSION_ZLIB
        case .brotli: COMPRESSION_BROTLI
        case .lzvnRaw: compression_algorithm(rawValue: 0x900)
        }
    }
}
#endif
