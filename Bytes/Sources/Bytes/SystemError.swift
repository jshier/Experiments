#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

public extension String {
    /// What the system says about an error number: `strerror`'s text, for any thread at any time (`strerror` itself may share its memory between them).
    ///
    /// ```swift
    /// String(systemError: ENOENT) // "No such file or directory"
    /// ```
    ///
    /// - Parameter code: An `errno`. One the system doesn't know has a text too (`Unknown error: 1234`).
    init(systemError code: Int32) {
        #if canImport(Darwin)
        // (The longest text, with room to spare; what's longer would be cut.)
        self = withUnsafeTemporaryAllocation(of: CChar.self, capacity: 256) { text in
            // Unsafe: C's text in memory of this call's. Safe: `strerror_r` writes no more than it's told there's room for, a zero at the end, also for a
            // number it doesn't know; the first byte is one in any case; and the text is copied before the memory goes.
            unsafe text.initialize(repeating: 0)
            _ = unsafe strerror_r(code, text.baseAddress!, text.count)
            return unsafe String(cString: text.baseAddress!)
        }
        #elseif canImport(Glibc) || canImport(Musl)
        // Unsafe: C's text. Safe: it ends in a zero, and is copied at once from memory that's static or this thread's own (glibc since 2.32, and musl).
        self = unsafe String(cString: strerror(code))
        #else
        self = "Error \(code)"
        #endif
    }
}
