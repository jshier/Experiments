import BytesBase64

// Step 6, hand-written SIMD: the library's decoder (table lookups with `tbl`, 64 characters per iteration).
@inline(never)
public func decodeStep6(_ input: Span<UInt8>) -> [UInt8]? {
    try? Base64.decodedBytes(input.bytes)
}
