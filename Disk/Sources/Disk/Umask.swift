// `public`: the mask is a `mode_t` (Darwin's `UInt16`, Linux's `UInt32`), to combine with `st_mode` as it is.
#if canImport(Darwin)
public import Darwin
#elseif canImport(Glibc)
public import Glibc
#endif

/// The process's file creation mask, read without changing it: what `open` and `mkdir` take from the modes they're
/// given. Extractors apply it to archived modes, as `tar` and `cp` do.
///
/// Setting the mask to read it (`umask` twice) would change process-wide state that other threads create files under
/// in the meantime, so the mask is never set.
public enum Umask {
    /// The mask's permission bits (at most 0o777), read now.
    ///
    /// Darwin reads it with `getumask()`. Linux reads `Umask:` in `/proc/self/status` (Linux 4.7 and later), since
    /// glibc's `getumask` exists only on the Hurd. Where that can't be read, the value is 0o077, which is never more
    /// permissive than the user's own mask.
    public static var current: mode_t {
        #if canImport(Darwin)
        getumask() & 0o777
        #else
        processStatusUmask() ?? 0o077
        #endif
    }

    #if !canImport(Darwin)
    /// `Umask:`'s octal digits in `/proc/self/status`, or `nil` where the file or the line can't be read.
    private static func processStatusUmask() -> mode_t? {
        guard let status = readSmallFile("/proc/self/status") else { return nil }
        for line in status.split(separator: 0x0A) where line.starts(with: Array("Umask:".utf8)) {
            var mask: mode_t = 0
            var digits = 0
            for byte in line.dropFirst(6) where byte != 0x09 && byte != 0x20 {
                guard byte >= 0x30, byte <= 0x37, digits < 6 else { return nil }
                mask = mask << 3 | mode_t(byte - 0x30)
                digits += 1
            }
            return digits > 0 ? mask & 0o777 : nil
        }
        return nil
    }
    #endif
}
