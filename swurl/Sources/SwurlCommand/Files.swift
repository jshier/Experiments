import Darwin
import FileBytes
import Synchronization

/// Writes all of `bytes`; `false` with `errno` when it can't.
@discardableResult
func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
    let failure = FileIO.writeAll(descriptor, bytes.span.bytes)
    errno = failure
    return failure == 0
}

/// The directories of `path` made, those that aren't there.
///
/// - Returns: `false` with `errno` when one can't be.
func createDirectories(of path: [UInt8]) -> Bool {
    for (index, byte) in path.enumerated() where byte == UInt8(ascii: "/") && index > 0 {
        let failed = unsafe FileIO.withPath(Array(path[..<index])) { unsafe mkdir($0, 0o750) } != 0
        // One that's there already is what's wanted; one that can't be made for another reason may still exist
        // (a read-only parent), which the next step finds out.
        if failed, errno != EEXIST, errno != EACCES, errno != EROFS, errno != EISDIR { return false }
    }
    return true
}

/// A file's contents, `-` being standard input; `nil` with `errno`: `EFBIG` for more than `maximumByteCount`.
///
/// - Parameter maximumByteCount: More is an error: the files options name are text someone wrote, and `/dev/zero` has no end.
func contents(of path: [UInt8], maximumByteCount: Int = 64 << 20) -> [UInt8]? {
    do throws(FileError) {
        guard path == [UInt8(ascii: "-")] else { return try FileIO.contents(of: path, limit: maximumByteCount) }
        var contents: [UInt8] = []
        try FileIO.readAll(STDIN_FILENO, limit: maximumByteCount, into: &contents)
        return contents
    } catch {
        errno = error.errorNumber
        return nil
    }
}

/// `SSLKEYLOGFILE`: where the secrets of connections go, for Wireshark and the like to read what was recorded of them. It's opened with the first of them, so a run without TLS
/// leaves none, and added to, as several programs may have the same.
///
/// A file that isn't there is made for its owner alone. (curl's is for everybody the umask lets.) One that can't be opened or written is none: that's no reason for a
/// transfer to fail, as curl has it.
final class KeyLogFile: Sendable {
    private let path: [UInt8]
    /// `nil` until the first line, and -1 if it can't be opened.
    private let descriptor = Mutex<Int32?>(nil)

    init(_ path: [UInt8]) { self.path = path }

    /// Adds a line, whole: other threads and programs add theirs between. (It's never closed: the program's end does that.)
    func write(_ line: RawSpan) {
        let descriptor = descriptor.withLock { descriptor in
            if let descriptor { return descriptor }
            let opened = FileIO.open(path, O_WRONLY | O_CREAT | O_APPEND, mode: 0o600)
            descriptor = opened
            return opened
        }
        if descriptor >= 0 { _ = FileIO.writeAll(descriptor, line) }
    }
}
