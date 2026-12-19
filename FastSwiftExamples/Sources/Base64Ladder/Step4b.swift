// Step 4b, groups of 4: four characters to three bytes per iteration, so there is no bit accumulator and no "is a
// byte ready?" branch. The four values are ORed and checked once per group (0xFF marks an invalid character, and any
// value over 63 shows in the top two bits). Subscripts are still checked. The last group, which may hold padding,
// is handled apart.
@inline(never)
public func decodeStep4b(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    guard count > 0 else { return [] }
    let padding = (input[count - 1] == UInt8(ascii: "=") ? 1 : 0) + (input[count - 2] == UInt8(ascii: "=") ? 1 : 0)
    var bytes = [UInt8](repeating: 0, count: count / 4 * 3 - padding)
    var output = bytes.mutableSpan
    for group in 0..<count / 4 - 1 {
        let a = staticValues[Int(input[group * 4])], b = staticValues[Int(input[group * 4 + 1])]
        let c = staticValues[Int(input[group * 4 + 2])], d = staticValues[Int(input[group * 4 + 3])]
        guard (a | b | c | d) < 64 else { return nil }
        output[group * 3] = a << 2 | b >> 4
        output[group * 3 + 1] = b << 4 | c >> 2
        output[group * 3 + 2] = c << 6 | d
    }
    return finishLastGroup(input, padding: padding, &output) ? bytes : nil
}

// The last group: 4 characters, or 3 or 2 and the padding. False if invalid.
@inline(__always)
func finishLastGroup(_ input: Span<UInt8>, padding: Int, _ output: inout MutableSpan<UInt8>) -> Bool {
    let count = input.count
    let a = staticValues[Int(input[count - 4])], b = staticValues[Int(input[count - 3])]
    let c = padding == 2 ? 0 : staticValues[Int(input[count - 2])]
    let d = padding >= 1 ? 0 : staticValues[Int(input[count - 1])]
    guard (a | b | c | d) < 64, padding < 2 || b << 4 == 0, padding < 1 || c << 6 == 0 else { return false }
    let last = output.count - (3 - padding)
    output[last] = a << 2 | b >> 4
    if padding < 2 { output[last + 1] = b << 4 | c >> 2 }
    if padding < 1 { output[last + 2] = c << 6 | d }
    return true
}
