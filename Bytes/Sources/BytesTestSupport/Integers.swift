// Integers as bytes, for the headers tests and benchmarks build by hand, a field after another:
// `little(0x0403_4B50, 4) + little(20, 2)`. A builder with a fixed layout uses Bytes' `append(_:as:_:)` or a
// `@BinaryRecord` instead; these keep a crafted header, wrong on purpose as often as not, on one line.

/// The low `count` bytes of `value`, least significant first.
///
/// - Parameters:
///   - value: The value. Bits past `count` bytes are dropped, so a header can hold a size's low half; a negative one gives
///     its two's complement, sign-extended to any `count`.
///   - count: How many bytes.
/// - Returns: The bytes.
public func little(_ value: some BinaryInteger, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

/// The low `count` bytes of `value`, most significant first.
///
/// - Parameters:
///   - value: The value, as for ``little(_:_:)``.
///   - count: How many bytes.
/// - Returns: The bytes.
public func big(_ value: some BinaryInteger, _ count: Int) -> [UInt8] {
    little(value, count).reversed()
}
