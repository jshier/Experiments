internal import Darwin
internal import FileBytes

/// What a ``KeptFile`` is a copy of.
public protocol KeptContents {
    /// Another number whenever something may have changed.
    var changeCount: Int { get }
    /// What the file is to have, and the last second for which that's so if nothing changes.
    func contents(now: Int) -> (bytes: [UInt8], until: Int)
}

/// A file a command keeps up to date after each transfer, as curl does (`-c`, `--hsts`, `--alt-svc`): one that's cut short has kept what it learned.
///
/// It's written the first time in any case, then only when it would have something else in it. (Writing a file and giving it its name took 30 times the instructions
/// of a small request.) So is one that somebody else changed or removed. What isn't a regular file is written to each time: someone may be reading.
public struct KeptFile: Sendable {
    let path: [UInt8]
    private let isStandardOutput: Bool
    private var written: [UInt8] = []
    /// The file as it was after that; nil if there's none, or it's no regular one.
    private var identity: FileIO.Identity?
    private var changeCount = 0, until = 0

    /// - Parameter writesDash: Whether `-` is standard output, not a file of that name.
    public init(path: [UInt8], writesDash: Bool = false) {
        self.path = path
        isStandardOutput = writesDash && path == [UInt8(ascii: "-")]
    }

    /// Writes what `kept` has now, if the file hasn't got it. (Nobody's told if that fails: curl says so only with `-v`. The next time tries again.)
    ///
    /// - Returns: Whether it was written.
    @discardableResult
    public mutating func save(_ kept: some KeptContents, now: Int) -> Bool {
        guard !path.isEmpty else { return false }
        if isStandardOutput {
            let bytes = kept.contents(now: now).bytes
            return FileIO.writeAll(STDOUT_FILENO, bytes.span.bytes) == 0
        }
        let isThere = identity != nil && FileIO.identity(path) == identity
        if isThere, kept.changeCount == changeCount, now <= until { return false }
        // (Asked before: what changes in between, on another thread, is written the next time.)
        let count = kept.changeCount, (bytes, end) = kept.contents(now: now)
        (until, changeCount) = (end, count)
        if isThere, bytes == written { return false }
        identity = nil
        do { try FileIO.replace(path, with: bytes.span.bytes) } catch { return false }
        identity = FileIO.identity(path)
        written = bytes
        return true
    }
}
