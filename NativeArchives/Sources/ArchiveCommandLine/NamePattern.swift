#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Shell-style name patterns (`*`, `?`, `[…]`), as Info-ZIP `unzip` matches entry names: libc's `fnmatch(3)` without
/// `FNM_PATHNAME`, so `*` also matches `/`.
package enum NamePattern {
    /// Whether `name` matches `pattern`.
    ///
    /// - Parameters:
    ///   - pattern: The pattern.
    ///   - name: The entry's name.
    ///   - ignoringCase: Whether letters match either case (`FNM_CASEFOLD`).
    /// - Returns: `true` where `fnmatch` matches.
    package static func matches(_ pattern: String, _ name: String, ignoringCase: Bool) -> Bool {
        // Unsafe: C strings, bridged for the call only.
        unsafe fnmatch(pattern, name, ignoringCase ? caseFold : 0) == 0
    }

    #if canImport(Glibc)
    /// `FNM_CASEFOLD`: a GNU extension, which Swift's Glibc module (imported without `_GNU_SOURCE`) leaves out;
    /// glibc's value, as Darwin's.
    private static let caseFold: Int32 = 1 << 4
    #else
    private static let caseFold = FNM_CASEFOLD
    #endif
}
