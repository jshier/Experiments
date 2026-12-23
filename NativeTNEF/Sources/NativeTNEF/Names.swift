import Bytes
import Disk
#if canImport(Darwin)
import CoreFoundation
#endif

/// How a stored string's bytes are read.
struct StoredName: Sendable {
    var range = 0..<0
    var isUnicode = false
    /// The code page of an 8-bit string from another message than the one naming it (an embedded message's subject).
    var codePage: UInt32?
    var isEmpty: Bool { range.isEmpty }
}

enum Names {
    /// Whether 8-bit strings in `codePage` are read by a table of Bytes'. Where one isn't, a UTF-16 name is the better one.
    static func hasTable(_ codePage: UInt32) -> Bool {
        codePage == 1252 || codePage == 932 || codePage == 437 || codePage == 65001
    }

    /// Appends `name` as one path component: its last part (after `/` or `\`), cut at the first NUL and at 255 bytes (its
    /// extension kept). Returns `false`, with nothing appended, if nothing usable is left (empty, `.`, `..`). `isUnread` is
    /// set where the code page couldn't be read, and 1252 was in its place.
    static func append(_ name: StoredName, codePage: UInt32, in bytes: RawSpan, to utf8: inout [UInt8], isUnread: inout Bool) -> Bool {
        let start = utf8.count
        let raw = bytes.extracting(name.range)
        if name.isUnicode {
            appendUTF16(raw, to: &utf8)
        } else {
            var end = 0
            while end < raw.byteCount, raw.byte(at: end) != 0 { end += 1 }
            isUnread = !appendCodePage(raw.extracting(0..<end), name.codePage ?? codePage, to: &utf8)
        }
        // The last component, `\` and `/` looked for in the decoded text (`\` is half of 932's characters).
        var from = start
        for index in start..<utf8.count where utf8[index] == UInt8(ascii: "/") || utf8[index] == UInt8(ascii: "\\") { from = index + 1 }
        utf8.removeSubrange(start..<from)
        // A control character has no business in a name shown to people.
        for index in start..<utf8.count where utf8[index] < 0x20 || utf8[index] == 0x7F { utf8[index] = UInt8(ascii: "_") }
        cut(&utf8, from: start, to: MacNames.maximumByteCount)
        return MacNames.finishComponent(from: start, in: &utf8)
    }

    /// The bytes of a name's extension, its dot included: none for a name without one, or one too long to be one.
    static func extensionLength(_ utf8: [UInt8], from start: Int) -> Int {
        var index = utf8.count - 1
        while index > start {
            if utf8[index] == UInt8(ascii: ".") { return utf8.count - index <= 32 ? utf8.count - index : 0 }
            index -= 1
        }
        return 0
    }

    /// Cuts the component appended from `start` to `limit` bytes, at a character, before its extension.
    static func cut(_ utf8: inout [UInt8], from start: Int, to limit: Int) {
        guard utf8.count - start > limit else { return }
        let suffix = extensionLength(utf8, from: start)
        var end = start + max(limit - suffix, 0)
        while end > start, utf8[end] & 0xC0 == 0x80 { end -= 1 }
        utf8.removeSubrange(end..<(utf8.count - suffix))
    }

    private static func appendUTF16(_ raw: RawSpan, to utf8: inout [UInt8]) {
        var offset = 0
        while offset + 2 <= raw.byteCount {
            var value = UInt32(raw.le16(at: offset))
            offset += 2
            if value == 0 { break }
            if value & 0xF800 == 0xD800 {
                let low = offset + 2 <= raw.byteCount ? UInt32(raw.le16(at: offset)) : 0
                if value < 0xDC00, low & 0xFC00 == 0xDC00 {
                    value = 0x10000 + (value - 0xD800) << 10 + (low - 0xDC00)
                    offset += 2
                } else {
                    value = 0xFFFD
                }
            }
            append(Unicode.Scalar(value) ?? "\u{FFFD}", to: &utf8)
        }
    }

    private static func append(_ scalar: Unicode.Scalar, to utf8: inout [UInt8]) {
        UTF8.encode(scalar) { utf8.append($0) }
    }

    /// Appends an 8-bit string in a Windows code page. Returns `false` where it can't be read as that, and was read as 1252.
    private static func appendCodePage(_ raw: RawSpan, _ codePage: UInt32, to utf8: inout [UInt8]) -> Bool {
        if raw.byteCount == 0 { return true }
        // Unsafe: the bytes as a `Span<UInt8>`. Safe: `UInt8` is valid for any byte, within `raw`.
        let bytes = unsafe Span<UInt8>(_bytes: raw)
        let start = utf8.count
        switch codePage {
        case 65001:
            if (try? UTF8Span(validating: bytes)) != nil {
                for index in bytes.indices { utf8.append(bytes[index]) }
                return true
            }
        case 932:
            if CodePage932.appendUTF8(of: bytes, to: &utf8) { return true }
            utf8.removeSubrange(start...)
        case 437:
            CodePage437.appendUTF8(of: bytes, to: &utf8)
            return true
        case 1252:
            CodePage1252.appendUTF8(of: bytes, to: &utf8)
            return true
        default:
            if let converted = converted(raw, codePage: codePage) {
                utf8.append(contentsOf: converted)
                return true
            }
        }
        CodePage1252.appendUTF8(of: bytes, to: &utf8)
        return false
    }

    /// `raw` in a code page Bytes has no table for (1250, 1251, 949, …), as UTF-8, by Core Foundation; `nil` where it can't
    /// be, and on other platforms.
    private static func converted(_ raw: RawSpan, codePage: UInt32) -> [UInt8]? {
        #if canImport(Darwin)
        // UTF-16 and UTF-32 aren't code pages of 8-bit strings: their zeros would end them.
        guard ![1200, 1201, 12000, 12001].contains(codePage) else { return nil }
        let encoding = CFStringConvertWindowsCodepageToEncoding(codePage)
        guard encoding != kCFStringEncodingInvalidId else { return nil }
        // Unsafe: the span's bytes, copied by Core Foundation into the string. Safe: valid inside `withUnsafeBytes`.
        let made: CFString? = raw.withUnsafeBytes { buffer in
            unsafe CFStringCreateWithBytes(nil, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, encoding, false)
        }
        guard let string = made else { return nil }
        let range = CFRange(location: 0, length: CFStringGetLength(string))
        let target = CFStringBuiltInEncodings.UTF8.rawValue
        var used: CFIndex = 0
        // Unsafe: measuring into a local, no buffer. Safe: `nil` and 0 for it.
        _ = unsafe CFStringGetBytes(string, range, target, 0, false, nil, 0, &used)
        var result = [UInt8](repeating: 0, count: used)
        // Unsafe: the bytes into `result`. Safe: `used` bytes of room, valid inside the closure.
        _ = result.withUnsafeMutableBufferPointer { unsafe CFStringGetBytes(string, range, target, 0, false, $0.baseAddress, used, nil) }
        return result
        #else
        return nil
        #endif
    }
}

/// The paths given so far, as any volume might compare them (Disk's `NameFold`): a later `a.txt` in a folder that has one
/// becomes `a 2.txt`, as macOS numbers copies. An open-addressed table of the folded names' hashes (seeded, so a sender
/// can't choose them to collide): three arrays, whatever the entry count.
struct NameTable {
    private var slots: [Int32]
    private var hashes: [UInt64] = []
    /// For each name, the number its next namesake takes.
    var next: [Int32] = []
    private var scratch: NameFold.Scratch?
    private let mask: Int

    init(count: Int) {
        var size = 8
        while size < count * 2 { size *= 2 }
        slots = Array(repeating: -1, count: size)
        mask = size - 1
        hashes.reserveCapacity(count)
        next.reserveCapacity(count)
    }

    /// Adds `name` if none given before is it: its place, and whether it was new.
    mutating func insert(_ name: RawSpan) -> (index: Int, isNew: Bool) {
        let hash = NameFold.hash(name, scratch: &scratch)
        var slot = Int(truncatingIfNeeded: hash) & mask
        while slots[slot] >= 0 {
            let index = Int(slots[slot])
            if hashes[index] == hash { return (index, false) }
            slot = (slot + 1) & mask
        }
        let index = hashes.count
        slots[slot] = Int32(index)
        hashes.append(hash)
        next.append(2)
        return (index, true)
    }
}
