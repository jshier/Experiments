// Step 4c, one length check, then unchecked access: a single `precondition` before the loop covers every index in
// it, so the loop reads and writes through `unchecked` subscripts (`unsafe`).
@inline(never)
public func decodeStep4c(_ input: Span<UInt8>) -> [UInt8]? {
    let count = input.count
    guard count % 4 == 0 else { return nil }
    guard count > 0 else { return [] }
    let padding = (input[count - 1] == UInt8(ascii: "=") ? 1 : 0) + (input[count - 2] == UInt8(ascii: "=") ? 1 : 0)
    var bytes = [UInt8](repeating: 0, count: count / 4 * 3 - padding)
    var output = bytes.mutableSpan
    let groups = count / 4 - 1
    // The one check. Inside the loop group < groups, so the input indices are at most groups * 4 - 1 (below
    // count - 4, the last group being handled apart) and the output indices at most groups * 3 - 1.
    precondition(groups * 4 <= input.count && groups * 3 <= output.count)
    for group in 0..<groups {
        // Safe: the precondition above covers every index below (input up to groups * 4 - 1, output up to groups * 3 - 1).
        let a = unsafe staticValues[Int(input[unchecked: group * 4])]
        let b = unsafe staticValues[Int(input[unchecked: group * 4 + 1])]
        let c = unsafe staticValues[Int(input[unchecked: group * 4 + 2])]
        let d = unsafe staticValues[Int(input[unchecked: group * 4 + 3])]
        guard (a | b | c | d) < 64 else { return nil }
        unsafe output[unchecked: group * 3] = a << 2 | b >> 4
        unsafe output[unchecked: group * 3 + 1] = b << 4 | c >> 2
        unsafe output[unchecked: group * 3 + 2] = c << 6 | d
    }
    return finishLastGroup(input, padding: padding, &output) ? bytes : nil
}
