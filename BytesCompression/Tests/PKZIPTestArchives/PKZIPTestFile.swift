public import Bytes
public import BytesCompression

/// An entry of a ZIP archive that needs no directory to be read (its sizes are in its local header, as hwzip writes them), for
/// the codecs' tests and benchmarks over the zip-legacy set.
public struct PKZIPTestFile: Sendable {
    public let packed: [UInt8]
    /// `nil` for a stored entry.
    public let coding: PKZIPCoding?
    public let size: Int
    public let crc: UInt32

    /// `archive`'s entries, by their local headers.
    public static func files(_ archive: [UInt8]) throws(BytesError) -> [PKZIPTestFile] {
        var files: [PKZIPTestFile] = []
        var reader = LittleEndianBytesReader(archive.span.bytes)
        while try reader.read(UInt32.self) == 0x0403_4B50 {
            _ = try reader.read(UInt16.self)
            let flags = try reader.read(UInt16.self), method = try reader.read(UInt16.self)
            _ = try reader.read(UInt32.self)
            let crc = try reader.read(UInt32.self), packed = try reader.read(UInt32.self), size = try reader.read(UInt32.self)
            let name = try reader.read(UInt16.self), extra = try reader.read(UInt16.self)
            try reader.skip(byteCount: Int(name) + Int(extra))
            try files.append(PKZIPTestFile(
                packed: [UInt8](copying: reader.read(byteCount: Int(packed))), coding: PKZIPCoding(zipMethod: method, flags: flags),
                size: Int(size), crc: crc
            ))
        }
        return files
    }
}
