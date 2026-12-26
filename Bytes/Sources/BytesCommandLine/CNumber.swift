#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

/// Numbers as C's functions read them from the start of a text, for tools that replace one written with them: with all that those take (` 5`, `+5`, `0x10`, `010`).
///
/// Each gives the number and what comes after it, or `nil` where there's no number at all (for which C gives 0). One that's too large is the largest there is.
public enum CNumber {
    private static func read<Value>(_ text: String, _ convert: (UnsafePointer<CChar>, inout UnsafeMutablePointer<CChar>?) -> Value) -> (value: Value, rest: Substring)? {
        let (value, count) = text.withCString { start in
            var end: UnsafeMutablePointer<CChar>?
            let value = unsafe convert(start, &end)
            // Unsafe: C tells where the number ends. Safe: that's within the text, whose length is all that leaves here.
            return unsafe (value, end.map { unsafe UnsafePointer($0) - start } ?? 0)
        }
        guard count > 0 else { return nil }
        return (value, text[text.utf8.index(text.startIndex, offsetBy: count)...])
    }

    /// `strtoul`: `-1` is the largest number.
    ///
    /// - Parameter base: 0 for the one that the text says: `0x` for 16, `0` for 8.
    public static func unsigned(_ text: String, base: Int32) -> (value: UInt, rest: Substring)? {
        // Unsafe, this and the next two: C reads the text. Safe: it ends in a zero.
        unsafe read(text) { unsafe strtoul($0, &$1, base) }
    }

    /// `strtol`.
    ///
    /// - Parameter base: 0 for the one that the text says: `0x` for 16, `0` for 8.
    public static func signed(_ text: String, base: Int32) -> (value: Int, rest: Substring)? { unsafe read(text) { unsafe strtol($0, &$1, base) } }

    /// `strtod`: `inf`, `nan`, and hexadecimal digits too.
    public static func double(_ text: String) -> (value: Double, rest: Substring)? { unsafe read(text) { unsafe strtod($0, &$1) } }
}
