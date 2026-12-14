import Bytes
import BytesMacros
import Disk
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// StuffIt's split files (StuffIt's "Segment"): one Mac file, often an archive, cut into parts. Each part is a 100-byte
/// header, then the next piece of the file: its resource fork, then its data fork, with no checksum. Read as XADMaster's
/// `XADStuffItSplitParser` reads them (no sample has been found: `Tools/test-data-generators/stuffit-samples/NOTES.md`).
///
/// The header: `B0 56 00`, the part's number (1–255), the file's name (a length of 1–63, then Mac Roman), and at 68
/// its type, creator, Finder flags, creation and modification dates (Mac local seconds), resource and data fork
/// lengths (big-endian).
enum StuffItSplit {
    static let headerSize = 100

    @BinaryRecord(.bigEndian)
    struct Fields {
        @Field(Byte.self, expecting: 0xB0) var signature0: UInt8
        @Field(Byte.self, expecting: 0x56) var signature1: UInt8
        /// XADMaster's assumption: fewer than 256 parts.
        @Field(Byte.self, expecting: 0) var signature2: UInt8
        @Field(Byte.self) var part: Int
        @Field(Byte.self) var nameLength: Int
        @Field(Byte.self, count: 63) var name: InlineArray<63, UInt8>
        @Field(Byte4.self) var type: FourCharacterCode
        @Field(Byte4.self) var creator: FourCharacterCode
        @Field(Byte2.self) var flags: UInt16
        @Field(Byte4.self) var created: UInt32
        @Field(Byte4.self) var modified: UInt32
        @Field(Byte4.self) var resourceLength: Int
        @Field(Byte4.self) var dataLength: Int

        /// XADMaster's checks: a part number, a name of 1–63 bytes, none of them zero.
        func validate() throws(BytesError) {
            guard part > 0, (1...63).contains(nameLength) else { throw .invalidValue }
            for index in 0..<nameLength where name[index] == 0 {
                throw .invalidValue
            }
        }
    }

    /// A part's header, if `head` starts with one.
    static func fields(_ head: RawSpan) -> Fields? {
        guard head.byteCount >= headerSize else { return nil }
        var reader = AlignedBytesReader(head)
        return try? reader.read(Fields.self)
    }

    /// The bytes every part of one file shares: the name (its length first) and the 26 bytes at 68 (Finder fields,
    /// dates, fork lengths).
    static func identity(_ head: RawSpan, _ fields: Fields) -> [UInt8] {
        [UInt8](copying: head.extracting(4..<(5 + fields.nameLength))) + [UInt8](copying: head.extracting(68..<94))
    }

    /// The file the parts make, as MacBinary's header describes one (the resource fork first, then the data fork, in
    /// the joined file).
    static func header(_ fields: Fields) -> MacBinary.Header {
        var finderInfo = FinderInfo()
        finderInfo.type = fields.type
        finderInfo.creator = fields.creator
        // As Apple's decoders keep them (no Apple tool reads split files).
        finderInfo.flags = fields.flags & FinderInfo.keptFlags
        let name = fields.name
        return MacBinary.Header(
            version: 0, name: [UInt8](copying: name.span.bytes.extracting(first: fields.nameLength)), finderInfo: finderInfo,
            created: Timestamp(macLocal: fields.created), modified: Timestamp(macLocal: fields.modified),
            data: fields.resourceLength..<(fields.resourceLength + fields.dataLength), resource: 0..<fields.resourceLength
        )
    }

    /// The parts of the file `path` is a part of, in order: the files beside it whose names start with its name less
    /// its extension and whose headers share its identity, numbered from 1 up to the first missing number (XADMaster's
    /// rule).
    static func parts(of path: FilePath, identity: [UInt8]) -> [FilePath] {
        let directory = path.removingLastComponent()
        let stem = Array((path.lastComponent?.stem ?? "").utf8)
        var found = [FilePath?](repeating: nil, count: 256)
        // Unsafe: the directory stream, closed at the end of this call; each entry's name read before the next.
        guard let stream = unsafe opendir(directory.isEmpty ? "." : directory.string) else { return [] }
        defer { unsafe closedir(stream) }
        while let entry = unsafe readdir(stream) {
            // Unsafe: the entry's name, a C string ending at its NUL (Linux's `dirent` has no `d_namlen`). Safe: copied
            // before `readdir` runs again.
            let name = unsafe withUnsafeBytes(of: entry.pointee.d_name) { unsafe [UInt8]($0.prefix { $0 != 0 }) }
            guard name.starts(with: stem), let component = FilePath.Component(String(decoding: name, as: UTF8.self)) else { continue }
            let candidate = directory.appending(component)
            guard let head = Self.head(of: candidate), let fields = Self.fields(head.span.bytes), Self.identity(head.span.bytes, fields) == identity else { continue }
            found[fields.part] = candidate
        }
        var parts: [FilePath] = []
        for number in 1..<256 {
            guard let part = found[number] else { break }
            parts.append(part)
        }
        return parts
    }

    /// A file's first 100 bytes, or `nil` if it's shorter or can't be read.
    static func head(of path: FilePath) -> [UInt8]? {
        guard let descriptor = try? FileDescriptor.open(path, .readOnly) else { return nil }
        defer { try? descriptor.close() }
        var bytes = [UInt8](repeating: 0, count: headerSize)
        // Unsafe: the array's storage, to `read`. Safe: at most its count.
        let read = try? bytes.withUnsafeMutableBytes { try unsafe descriptor.read(fromAbsoluteOffset: 0, into: $0) }
        return read == headerSize ? bytes : nil
    }

    /// The parts' pieces joined into an unlinked temporary file, mapped, with the file's header.
    ///
    /// - Throws: ``MacEncodingError/truncated(_:)`` when parts are missing (the pieces end before the forks' lengths);
    ///   ``MacEncodingError/invalid(_:)`` when they run past them; ``MacEncodingError/disk(_:)`` when a part can't be
    ///   read or the temporary file written; ``MacEncodingError/cancelled``.
    static func join(_ parts: [FilePath], fields: Fields) throws(MacEncodingError) -> (file: MappedFile, header: MacBinary.Header) {
        let header = Self.header(fields)
        let total = header.resource.count + header.data.count
        let descriptor: FileDescriptor
        do throws(DiskError) {
            descriptor = try MappedFile.unlinkedTemporaryFile()
        } catch {
            throw .disk(error)
        }
        defer { MappedFile.closeTemporaryFile(descriptor) }
        var written = 0
        for part in parts {
            if Task.isCancelled { throw .cancelled }
            let mapped: MappedFile
            do throws(DiskError) {
                mapped = try MappedFile(path: part, access: .sequential)
            } catch {
                throw MacEncodingError(error)
            }
            let piece = mapped.count - headerSize
            guard piece >= 0, written + piece <= total else { throw .invalid("StuffIt split file: the parts hold more than its forks") }
            do {
                // Unsafe: the part's bytes after its header, to `write`. Safe: the mapping is alive for the call.
                _ = try unsafe descriptor.writeAll(toAbsoluteOffset: Int64(written), mapped.buffer(headerSize..<mapped.count))
            } catch {
                throw .disk(.system("write", path: "a temporary file", (error as? Errno) ?? .ioError))
            }
            written += piece
        }
        guard written == total else { throw .truncated("StuffIt split file (\(parts.count) parts found)") }
        do throws(Errno) {
            return try (MappedFile(descriptor, count: total, access: .random), header)
        } catch {
            throw .disk(.system("mmap", path: "a temporary file", error))
        }
    }
}
