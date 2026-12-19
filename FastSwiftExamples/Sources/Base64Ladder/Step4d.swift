// Step 4d, the safe way to drop the checks: each group is a 4-character sub-span and a 3-byte sub-span. Making a
// sub-span is one range check, and its count is then a constant, so the four constant indices need none.
// (`_mutatingExtracting` is the underscored spelling of `MutableSpan.extracting`, which this toolchain deprecated.)
@inline(never)
public func decodeStep4d(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    guard count > 0 else { return [] }
    let padding = (input[count - 1] == UInt8(ascii: "=") ? 1 : 0) + (input[count - 2] == UInt8(ascii: "=") ? 1 : 0)
    var bytes = [UInt8](repeating: 0, count: count / 4 * 3 - padding)
    var output = bytes.mutableSpan
    for group in 0..<count / 4 - 1 {
        let characters = input.extracting(group * 4..<group * 4 + 4)
        let a = staticValues[Int(characters[0])], b = staticValues[Int(characters[1])]
        let c = staticValues[Int(characters[2])], d = staticValues[Int(characters[3])]
        guard (a | b | c | d) < 64 else { return nil }
        var triple = output._mutatingExtracting(group * 3..<group * 3 + 3)
        triple[0] = a << 2 | b >> 4
        triple[1] = b << 4 | c >> 2
        triple[2] = c << 6 | d
    }
    return finishLastGroup(input, padding: padding, &output) ? bytes : nil
}
