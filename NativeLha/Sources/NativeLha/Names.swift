import Bytes
import Disk

/// How an archive's names are encoded, where the archive doesn't say.
package enum LhaNameEncoding: Sendable, Hashable {
    /// UTF-8 where they're valid UTF-8. Otherwise by the archive: Japanese (code page 932) if its names together are likely
    /// to be (`CodePage932.Evidence`), else by each entry's system: Mac Roman, Latin-1 (the Amiga and Unix), or code page 437.
    case automatic
    /// Japanese: Shift-JIS as Windows has it.
    case codePage932
    case codePage437
    /// Latin-1, as Windows has it (code page 1252).
    case codePage1252
    case macRoman
}

/// Turns stored names into paths: UTF-8, `/` between folders.
struct NameDecoder {
    let encoding: LhaNameEncoding
    /// Whether all of the archive's names together say they're Japanese.
    var isJapanese = false

    /// The separator LHA writes in folder headers (and some writers in level 0's paths). It's never part of a character of
    /// code page 932, nor of UTF-8, so names are split at it before they're decoded.
    static let separator: UInt8 = 0xFF

    init(encoding: LhaNameEncoding) {
        self.encoding = encoding
    }

    // MARK: Before decoding

    /// The most bytes `header`'s names take in UTF-8, with what's added between them.
    static func capacity(_ header: RawHeader, in bytes: RawSpan) -> Int {
        var capacity = 16
        for range in [header.name, header.folder] {
            capacity += range.count
            // No byte of any of the encodings is more than three in UTF-8.
            for offset in range where bytes.byte(at: offset) >= 0x80 { capacity += 2 }
        }
        // Two bytes of UTF-16 are at most three.
        capacity += (header.wideName.count + header.wideFolder.count) / 2 * 3
        return capacity + header.comment.count * 3
    }

    /// Counts what `header`'s names say about code page 932, unless something else says how they're encoded.
    static func addEvidence(_ header: RawHeader, in bytes: RawSpan, to evidence: inout CodePage932.Evidence) {
        guard header.codePage == nil, header.system != LhaSystem.amiga else { return }
        for range in [header.wideName.isEmpty ? header.name : 0..<0, header.wideFolder.isEmpty ? header.folder : 0..<0] {
            forEachPiece(cut(range, in: bytes), in: bytes) { piece in
                let text = Span<UInt8>(viewing: bytes.extracting(piece))
                if !isASCII(text), (try? UTF8Span(validating: text)) == nil { evidence.add(text) }
            }
        }
    }

    static func isASCII(_ text: Span<UInt8>) -> Bool {
        for index in text.indices where text[index] >= 0x80 { return false }
        return true
    }

    /// `range` up to a NUL, which ends a name (what follows is a comment of the Amiga's LhA).
    static func cut(_ range: Range<Int>, in bytes: RawSpan) -> Range<Int> {
        for offset in range where bytes.byte(at: offset) == 0 { return range.lowerBound..<offset }
        return range
    }

    /// The parts of `range` between separators; empty ones too.
    static func forEachPiece(_ range: Range<Int>, in bytes: RawSpan, _ body: (Range<Int>) -> Void) {
        var start = range.lowerBound
        for offset in range where bytes.byte(at: offset) == separator {
            body(start..<offset)
            start = offset + 1
        }
        body(start..<range.upperBound)
    }

    // MARK: Decoding

    /// Appends `header`'s folder and name as stored, decoded, with `/` between and after folders. Not cleaned: a link's
    /// target is still in it.
    func appendPath(_ header: RawHeader, in bytes: RawSpan, to names: inout [UInt8]) {
        // Backslashes separate folders in what LHarc, LArc, and LHA 2 for MS-DOS wrote: levels 0 and 1. Found after decoding:
        // in code page 932 that byte is also half of characters.
        let backslashes = header.level <= 1
        if !header.wideFolder.isEmpty {
            appendWide(header.wideFolder, in: bytes, to: &names)
        } else if !header.folder.isEmpty {
            append(Self.cut(header.folder, in: bytes), header, in: bytes, backslashes: backslashes, to: &names)
        }
        if let last = names.last, last != UInt8(ascii: "/"), !(header.folder.isEmpty && header.wideFolder.isEmpty) { names.append(UInt8(ascii: "/")) }
        if !header.wideName.isEmpty {
            appendWide(header.wideName, in: bytes, to: &names)
        } else {
            append(Self.cut(header.name, in: bytes), header, in: bytes, backslashes: backslashes, to: &names)
        }
    }

    /// The comment: its extended header's, or what follows a NUL in the name.
    func appendComment(_ header: RawHeader, in bytes: RawSpan, to names: inout [UInt8]) {
        if !header.comment.isEmpty {
            append(Self.cut(header.comment, in: bytes), header, in: bytes, backslashes: false, to: &names)
        } else {
            let end = Self.cut(header.name, in: bytes).upperBound
            guard end + 1 < header.name.upperBound else { return }
            append(Self.cut((end + 1)..<header.name.upperBound, in: bytes), header, in: bytes, backslashes: false, to: &names)
        }
    }

    private func append(_ range: Range<Int>, _ header: RawHeader, in bytes: RawSpan, backslashes: Bool, to names: inout [UInt8]) {
        var isFirst = true
        Self.forEachPiece(range, in: bytes) { piece in
            if !isFirst { names.append(UInt8(ascii: "/")) }
            isFirst = false
            let start = names.count
            appendText(Span<UInt8>(viewing: bytes.extracting(piece)), header, to: &names)
            guard backslashes else { return }
            for index in start..<names.count where names[index] == UInt8(ascii: "\\") { names[index] = UInt8(ascii: "/") }
        }
    }

    private func appendText(_ text: Span<UInt8>, _ header: RawHeader, to names: inout [UInt8]) {
        // What the header says, then what the caller does; UTF-8 where nothing says and it's valid.
        if Self.isASCII(text) || header.codePage == 65001
            || header.codePage == nil && encoding == .automatic && (try? UTF8Span(validating: text)) != nil {
            // Unsafe: the span's bytes, copied. Safe: read during the call.
            text.withUnsafeBufferPointer { unsafe names.append(contentsOf: $0) }
            return
        }
        switch header.codePage {
        case 932: if CodePage932.appendUTF8(of: text, to: &names) { return }
        case 437: return CodePage437.appendUTF8(of: text, to: &names)
        case 1252: return CodePage1252.appendUTF8(of: text, to: &names)
        default: break // None stated, or one without a table here.
        }
        switch encoding {
        case .automatic:
            if isJapanese, header.system != LhaSystem.amiga, CodePage932.appendUTF8(of: text, to: &names) { return }
            switch header.system {
            case LhaSystem.mac: MacText.appendUTF8(of: text, to: &names)
            case LhaSystem.amiga, LhaSystem.unix: CodePage1252.appendUTF8(of: text, to: &names)
            default: CodePage437.appendUTF8(of: text, to: &names)
            }
        case .codePage932: if !CodePage932.appendUTF8(of: text, to: &names) { CodePage437.appendUTF8(of: text, to: &names) }
        case .codePage437: CodePage437.appendUTF8(of: text, to: &names)
        case .codePage1252: CodePage1252.appendUTF8(of: text, to: &names)
        case .macRoman: MacText.appendUTF8(of: text, to: &names)
        }
    }

    /// UTF-16 names (UNLHA32's), little-endian, their folders separated by 0xFFFF.
    private func appendWide(_ range: Range<Int>, in bytes: RawSpan, to names: inout [UInt8]) {
        var units: [UInt16] = []
        units.reserveCapacity(range.count / 2)
        for offset in stride(from: range.lowerBound, to: range.upperBound - 1, by: 2) {
            let unit = UInt16(bytes.byte(at: offset)) | UInt16(bytes.byte(at: offset + 1)) << 8
            if unit == 0 { break }
            units.append(unit == 0xFFFF ? 0x2F : unit)
        }
        names.append(contentsOf: String(decoding: units, as: UTF16.self).utf8)
    }

    // MARK: Cleaning

    /// Cleans the path that `names` ends with from `start` on, in place: empty and `.` folders go (a leading `/` with them),
    /// as does a trailing `/`. `..` stays: extraction refuses it.
    static func clean(_ names: inout [UInt8], from start: Int, to end: Int) -> Int {
        var write = start, read = start
        while read < end {
            var next = read
            while next < end, names[next] != UInt8(ascii: "/") { next += 1 }
            let length = next - read
            if length > 0, !(length == 1 && names[read] == UInt8(ascii: ".")) {
                if write > start {
                    names[write] = UInt8(ascii: "/")
                    write += 1
                }
                if write != read { for index in 0..<length { names[write + index] = names[read + index] } }
                write += length
            }
            read = next + 1
        }
        return write
    }
}

/// Mac OS Roman text whole, not a file name of it: `MacNames` also makes a name safe as one.
enum MacText {
    static func appendUTF8(of text: Span<UInt8>, to names: inout [UInt8]) {
        let start = names.count
        // A path's pieces are names: what `MacNames` can't make one of (nothing) adds nothing.
        if !MacNames.appendMacRoman(text.bytes, to: &names) { names.removeSubrange(start...) }
    }
}
