#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

/// Times in formats that users write: `strftime`'s.
public enum CTime {
    /// - Parameters:
    ///   - seconds: Since 1970.
    ///   - format: What `strftime` takes, up to a zero if there's one.
    ///   - isUTC: Or else in this machine's time zone.
    ///   - capacity: The room for the text and a zero after it, as the tool that's replaced has it.
    /// - Returns: The text, or nothing if there's more of it than there's room for.
    public static func text(_ seconds: Int, _ format: [UInt8], isUTC: Bool, capacity: Int = 256) -> [UInt8] {
        var seconds = time_t(seconds), parts = unsafe tm()
        // Unsafe, all of this: C reads the time and the format, and fills the parts and the room. Safe: each is of the type it takes, the format has a zero after it,
        // and the room's size is told. (A year that doesn't fit leaves the parts as they are: 1900.)
        _ = unsafe isUTC ? gmtime_r(&seconds, &parts) : localtime_r(&seconds, &parts)
        return (format + [0]).withUnsafeBytes { format in
            unsafe [UInt8](unsafeUninitializedCapacity: capacity) { room, count in
                let start = unsafe UnsafeMutableRawPointer(room.baseAddress!).assumingMemoryBound(to: CChar.self)
                unsafe count = strftime(start, capacity, format.baseAddress!.assumingMemoryBound(to: CChar.self), &parts)
            }
        }
    }
}
