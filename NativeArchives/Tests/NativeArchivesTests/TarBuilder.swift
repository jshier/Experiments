/// An archive member, in order, as hand-made test archives hold them (duplicates, entries beneath links, names that
/// aren't UTF-8 included): ``TarBuilder`` writes them as ustar, `ContentsLinkRegressionTests.zip` as a ZIP.
enum ArchiveMember {
    /// A file and its contents, as text.
    case file(String, String)
    /// A folder (written with a trailing `/`).
    case folder(String)
    /// A symbolic link and its target.
    case link(String, String)
    /// A hard link and the earlier name it links to.
    case hardLink(String, String)
    /// A file whose name and contents are any bytes (a name: any but NUL, up to 100).
    case bytes(name: [UInt8], contents: [UInt8])

    /// The member's name, ustar type flag, contents, and link target, as bytes.
    var parts: (name: [UInt8], type: UInt8, contents: [UInt8], target: [UInt8]) {
        switch self {
        case let .file(name, contents): (Array(name.utf8), 0x30, Array(contents.utf8), [])
        case let .folder(name): (Array((name + "/").utf8), 0x35, [], [])
        case let .link(name, target): (Array(name.utf8), 0x32, [], Array(target.utf8))
        case let .hardLink(name, target): (Array(name.utf8), 0x31, [], Array(target.utf8))
        case let .bytes(name, contents): (name, 0x30, contents, [])
        }
    }
}

/// The tests' one ustar writer.
enum TarBuilder {
    /// The modification time the command-line tests' archives carry (seconds since 1970, octal `15000000000`).
    static let commandLineTime = 0o150_0000_0000

    /// A ustar archive of `members`, in order, each modified at `modificationTime` (owner 0, mode 644, a folder's 755).
    static func tar(_ members: [ArchiveMember], modificationTime: Int = 0) -> [UInt8] {
        func octal(_ value: Int, width: Int) -> [UInt8] {
            let digits = String(value, radix: 8)
            return Array((String(repeating: "0", count: max(0, width - digits.count)) + digits).utf8) + [0]
        }
        var out: [UInt8] = []
        out.reserveCapacity(members.reduce(2) { $0 + 1 + ($1.parts.contents.count + 511) / 512 } * 512)
        for member in members {
            let (name, type, data, target) = member.parts
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ bytes: [UInt8], at offset: Int) {
                header.replaceSubrange(offset..<offset + bytes.count, with: bytes)
            }
            put(name, at: 0)
            put(octal(type == 0x35 ? 0o755 : 0o644, width: 7), at: 100)
            put(octal(0, width: 7), at: 108)
            put(octal(0, width: 7), at: 116)
            put(octal(data.count, width: 11), at: 124)
            put(octal(modificationTime, width: 11), at: 136)
            put([UInt8](repeating: 0x20, count: 8), at: 148)
            header[156] = type
            put(target, at: 157)
            put(Array("ustar\u{0}00".utf8), at: 257)
            put(octal(header.reduce(0) { $0 + Int($1) }, width: 6) + [0x20], at: 148)
            out += header
            out += data
            out += [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
        }
        return out + [UInt8](repeating: 0, count: 1024)
    }
}
