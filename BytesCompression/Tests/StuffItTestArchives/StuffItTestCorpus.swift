import Bytes

extension StuffItTestFork {
    /// The forks of the classic archive in `bytes`: the archive itself (magic at 0), or one wrapped in MacBinary (the
    /// archive is the MacBinary's data fork: a 128-byte header, the data fork's length at offset 83, big-endian). The
    /// forks' ranges are in `bytes`. `nil` if neither holds a classic archive.
    public static func classicForks(inFile bytes: [UInt8]) -> [StuffItTestFork]? {
        if let forks = forks(bytes) { return forks }
        guard let range = macBinaryDataFork(bytes), let forks = forks(Array(bytes[range])) else { return nil }
        return forks.map { fork in
            var fork = fork
            fork.range = (fork.range.lowerBound + range.lowerBound)..<(fork.range.upperBound + range.lowerBound)
            return fork
        }
    }

    /// A MacBinary file's data fork, by its header's checks (zero bytes at 0 and 74, a name of 1–63 bytes, the fork
    /// within the file).
    static func macBinaryDataFork(_ bytes: [UInt8]) -> Range<Int>? {
        guard bytes.count >= 128, bytes[0] == 0, bytes[74] == 0, (1...63).contains(bytes[1]) else { return nil }
        let length = bytes[83..<87].reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, 128 + length <= bytes.count else { return nil }
        return 128..<(128 + length)
    }
}
