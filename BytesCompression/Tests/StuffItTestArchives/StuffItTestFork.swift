import Bytes

/// A fork of a classic StuffIt archive (1.5–4.5), as the codecs' tests and benchmarks take it: found by walking the
/// archive's 112-byte entry headers, nothing more (the archive layer proper is NativeStuffIt's).
public struct StuffItTestFork: Sendable {
    /// "rsrc" or "data".
    public var fork: String
    /// The method: the low 4 bits, as XADMaster decodes it (bit 0x80 is encryption; 0x10 means something only on a folder).
    public var method: Int
    public var encrypted: Bool
    /// The decoded size and the compressed bytes' range in the archive.
    public var size: Int
    public var range: Range<Int>
    /// The CRC-16/ARC of the decoded fork.
    public var crc: UInt16

    /// The forks of the classic archive in `bytes` (magic at 0), or `nil` if it isn't one or a header's CRC fails.
    public static func forks(_ bytes: [UInt8]) -> [StuffItTestFork]? {
        func be16(_ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
        func be32(_ offset: Int) -> Int { be16(offset) << 16 | be16(offset + 2) }
        guard bytes.count >= 22, bytes[10..<14].elementsEqual("rLau".utf8),
              bytes[0..<4].elementsEqual("SIT!".utf8) || bytes[0..<2].elementsEqual("ST".utf8) else { return nil }
        let end = min(be32(6), bytes.count)
        var forks: [StuffItTestFork] = []
        var at = 22
        while at + 112 <= end {
            guard be16(at + 110) == Int(CRC16ARC.checksum(bytes.span.bytes.extracting(at..<(at + 110))))
            else { return nil }
            let methods = (resource: Int(bytes[at]), data: Int(bytes[at + 1]))
            let start = at + 112
            // Folder start and end markers: no forks.
            if [0x20, 0x21].contains(methods.resource & 0x6F) || [0x20, 0x21].contains(methods.data & 0x6F) {
                at = start
                continue
            }
            let resourceLength = be32(at + 92), dataLength = be32(at + 96)
            for (fork, method, size, range, crc) in [
                ("rsrc", methods.resource, be32(at + 84), start..<(start + resourceLength), be16(at + 100)),
                ("data", methods.data, be32(at + 88), (start + resourceLength)..<(start + resourceLength + dataLength), be16(at + 102)),
            ] where size > 0 || !range.isEmpty {
                guard range.upperBound <= bytes.count else { return nil }
                forks.append(StuffItTestFork(
                    fork: fork, method: method & 0x0F, encrypted: method & 0x80 != 0, size: size,
                    range: range, crc: UInt16(crc)
                ))
            }
            at = start + resourceLength + dataLength
        }
        return forks
    }
}
