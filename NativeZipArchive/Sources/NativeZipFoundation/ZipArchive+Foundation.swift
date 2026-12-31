internal import BytesFoundation
internal import Disk
public import Foundation
public import NativeZip

// Foundation's types for NativeZip, in a module of their own: Foundation costs every launch of a tool that links it.

public extension ZipArchive {
    /// The archive's file URL.
    var url: URL { URL(filePath: path.string) }

    /// Opens and indexes the archive at a file URL.
    init(url: URL) throws(ZipError) {
        try self.init(path: FilePath(url.path(percentEncoded: false)))
    }

    /// The entry's full decompressed contents, verified.
    ///
    /// Holds the whole entry in memory; use `contents(of:using:password:_:)` to stream large entries.
    ///
    /// - Parameters:
    ///   - entry: The entry to read.
    ///   - password: The password, for encrypted entries.
    /// - Returns: The decompressed bytes.
    /// - Throws: The errors of `contents(of:using:password:_:)`.
    func contents(of entry: ZipEntry, password: String? = nil) throws(ZipError) -> Data {
        var result = Data(capacity: Int(min(entry.uncompressedSize, 1 << 30)))
        try contents(of: entry, password: password) { chunk in
            result.append(copying: chunk)
        }
        return result
    }
}
