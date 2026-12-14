// xxHash's XXH64 from a C library, as a reference for BytesCompression's `XXHash64` (Zstandard's content checksum).
// Declared here because neither library has a header for it that Swift can import alone: libzstd exports its bundled
// copy as `ZSTD_XXH64` (Homebrew's build, on macOS), and Debian and Ubuntu build libzstd against the system's
// libxxhash instead, so there `XXH64` comes from libxxhash (`libxxhash-dev`, in Tools/linux's image).
#if os(Linux)
@_extern(c, "XXH64")
private func referenceXXH64(_ input: UnsafeRawPointer?, _ length: Int, _ seed: UInt64) -> UInt64
#else
@_extern(c, "ZSTD_XXH64")
private func referenceXXH64(_ input: UnsafeRawPointer?, _ length: Int, _ seed: UInt64) -> UInt64
#endif

/// XXH64 from the C library (libzstd's copy on macOS, libxxhash on Linux).
public enum XXHash64Reference {
    /// The hash of `count` bytes at `bytes`.
    ///
    /// - Parameters:
    ///   - bytes: The bytes (may be `nil` when `count` is 0).
    ///   - count: How many.
    ///   - seed: The seed.
    /// - Returns: The hash.
    public static func hash(_ bytes: UnsafeRawPointer?, count: Int, seed: UInt64 = 0) -> UInt64 {
        referenceXXH64(bytes, count, seed)
    }

    /// The hash of `data`.
    ///
    /// - Parameters:
    ///   - data: The bytes.
    ///   - seed: The seed.
    /// - Returns: The hash.
    public static func hash(_ data: [UInt8], seed: UInt64 = 0) -> UInt64 {
        data.withUnsafeBytes { referenceXXH64($0.baseAddress, $0.count, seed) }
    }
}
