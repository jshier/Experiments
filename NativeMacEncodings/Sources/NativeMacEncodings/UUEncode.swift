import Bytes
import BytesBase64
import Disk

/// uuencode (`.uu`, `.uue`) and its Base64 form (`uuencode -m`): `begin MODE NAME` (or `begin-base64 MODE NAME`), lines
/// of data, then `end` (or `====`). Text around and between files is ignored, so one input can hold several (mail).
///
/// - **uuencode**: each line is a length character (32 + the bytes the line holds, 0–63; `` ` `` for 0) then 4
///   characters for every 3 bytes, each 32 + a 6-bit value (`` ` `` for 0). A line of length 0 ends the data.
/// - **Base64**: lines of RFC 4648 Base64, decoded by BytesBase64's vectorized decoder; `====` ends the data.
enum UUEncode {
    /// One encoded file: its `begin` line's fields and where its data lines are.
    struct Section: Sendable {
        var isBase64: Bool
        /// The `begin` line's mode (octal, at most 4 digits).
        var mode: UInt16
        /// The rest of the `begin` line: the name as written (any bytes).
        var name: [UInt8]
        /// From the line after `begin` to the start of the `end` (or `====`) line, or the input's end.
        var body: Range<Int>
        /// Whether the end line was found.
        var terminated: Bool
    }

    /// Every file in `input`: each `begin` line (`begin ` or `begin-base64 `, at a line's start, a mode of 1–4 octal
    /// digits, a space, a name) and its data, up to its end line (or the input's end). A line that starts with `begin`
    /// but isn't one is text like any other (uudecode stops there: "unable to parse file mode").
    ///
    /// Finding the end lines costs a search, not a walk through the lines: `end` can't appear in uuencoded lines (no
    /// lowercase letters in their alphabet) and `====` can't in Base64 lines (at most two `=`, at the very end).
    static func sections(in input: RawSpan) -> [Section] {
        var sections: [Section] = []
        var offset = 0
        while let begin = input.firstByteOffset(of: [0x62, 0x65, 0x67, 0x69] as Byte4, from: offset) { // "begi"
            offset = begin &+ 4
            guard isLineStart(input, begin), let header = parseBegin(input, at: begin) else { continue }
            let terminator: Byte4 = header.isBase64 ? [0x3D, 0x3D, 0x3D, 0x3D] : [0x65, 0x6E, 0x64, 0x0A] // "====", "end\n"
            var end = input.byteCount
            var terminated = false
            var search = header.bodyStart
            while search < input.byteCount {
                let found: Int? = if header.isBase64 {
                    input.firstByteOffset(of: terminator, from: search)
                } else {
                    // "end" then a line break or the input's end: "end" alone has to be found by its three bytes.
                    input.firstByteOffset(of: [0x65, 0x6E, 0x64] as Byte3, from: search)
                }
                guard let candidate = found else { break }
                if isLineStart(input, candidate) {
                    end = candidate
                    terminated = true
                    break
                }
                search = candidate &+ 1
            }
            sections.append(Section(isBase64: header.isBase64, mode: header.mode, name: header.name, body: header.bodyStart..<end, terminated: terminated))
            offset = terminated ? min(input.byteCount, end &+ 3) : input.byteCount
        }
        return sections
    }

    /// Whether `offset` starts a line: the input's start, or just after a line feed or carriage return.
    static func isLineStart(_ input: RawSpan, _ offset: Int) -> Bool {
        guard offset > 0 else { return true }
        let before = input.byte(at: offset &- 1)
        return before == 0x0A || before == 0x0D
    }

    /// The `begin` line at `offset`, if it is one.
    static func parseBegin(_ input: RawSpan, at offset: Int) -> (isBase64: Bool, mode: UInt16, name: [UInt8], bodyStart: Int)? {
        let lineEnd = input.firstByteOffset(where: { Self.isLineBreak($0) }, from: offset) ?? input.byteCount
        let line = input.extracting(offset..<lineEnd)
        let plain = ("begin " as StaticString).bytes, base64 = ("begin-base64 " as StaticString).bytes
        let isBase64: Bool
        if line.byteCount > base64.byteCount, line.extracting(first: base64.byteCount).bytesEqual(base64) {
            isBase64 = true
        } else if line.byteCount > plain.byteCount, line.extracting(first: plain.byteCount).bytesEqual(plain) {
            isBase64 = false
        } else {
            return nil
        }
        var position = isBase64 ? base64.byteCount : plain.byteCount
        var mode: UInt16 = 0
        var digits = 0
        while position < line.byteCount {
            let byte = line.byte(at: position)
            guard byte >= 0x30, byte <= 0x37 else { break }
            mode = mode << 3 | UInt16(byte &- 0x30)
            digits &+= 1
            position &+= 1
        }
        // At least one digit, at most four (setuid, setgid, sticky, then the permissions), then one space and a name.
        guard digits >= 1, digits <= 4, position < line.byteCount, line.byte(at: position) == 0x20,
              position &+ 1 < line.byteCount else { return nil }
        let name = [UInt8](copying: line.extracting((position &+ 1)...))
        // The body starts after the line break (CRLF as one).
        var bodyStart = lineEnd
        if bodyStart < input.byteCount, input.byte(at: bodyStart) == 0x0D { bodyStart &+= 1 }
        if bodyStart < input.byteCount, input.byte(at: bodyStart) == 0x0A { bodyStart &+= 1 }
        return (isBase64, mode, name, bodyStart)
    }

    /// Line feeds and carriage returns.
    @inline(__always)
    static func isLineBreak(_ lanes: ByteLanes) -> ByteMatches {
        lanes.matching(0x0A) | lanes.matching(0x0D)
    }

    /// Line breaks, spaces, and tabs: what Base64 lines may hold besides their characters.
    @inline(__always)
    static func isSpace(_ lanes: ByteLanes) -> ByteMatches {
        (lanes.matching(0x0A) | lanes.matching(0x0D)) | (lanes.matching(0x20) | lanes.matching(0x09))
    }
}

/// One uuencoded or Base64 file's data, decoded as much as fits at a time: lines' characters gathered into a staging
/// buffer, then decoded together by ``SixBit``'s kernel (uuencode) or BytesBase64 (Base64), so the kernels run over
/// thousands of characters rather than one line's 60. No allocation: the staging memory is the caller's.
///
/// `@safe`: it holds buffers over the caller's mapping and staging memory, used only through spans made inside each call;
/// the caller keeps both alive while the decoder is used (``init(input:section:staging:)``'s contract).
@safe
struct UUDecoder: ~Copyable {
    private let input: UnsafeRawBufferPointer
    private let section: UUEncode.Section
    /// The next byte of the body to read.
    private var position: Int
    /// Keeps the text asked for ahead of `position` (``readAhead(of:)``).
    private var readAhead: MappedFile.ReadAhead?
    /// The data ended (a line of length 0, or `====`).
    private(set) var finished = false
    /// The line being read, counting from the body's first (for errors).
    private var line = 0

    private let staging: UnsafeMutableRawPointer
    private let stagingCapacity: Int
    /// Base64 characters gathered and not yet decoded (the last 0–3 of a pass, carried to the front).
    private var carried = 0

    /// The staging bytes extraction gives a decoder.
    static let stagingByteCount = 64 << 10

    /// - Parameters:
    ///   - input: The whole input: a mapping the caller keeps alive.
    ///   - staging: Memory for characters gathered: at least 128 bytes, the caller's alone, alive while the decoder is
    ///     used.
    init(input: UnsafeRawBufferPointer, section: UUEncode.Section, staging: UnsafeMutableRawBufferPointer) {
        // Unsafe: stores the caller's buffers. Safe: the caller keeps the mapping and the staging memory alive while
        // this uses them (this initializer's contract).
        unsafe self.input = input
        self.section = section
        position = section.body.lowerBound
        precondition(staging.count >= 128, "uuencode staging under 128 bytes")
        unsafe self.staging = staging.baseAddress!
        stagingCapacity = staging.count
    }

    /// Decodes as much as fits in `output` (at least 64 bytes of room, or a piece's room).
    ///
    /// - Returns: The bytes decoded: 0 once the data has ended.
    /// - Throws: ``MacEncodingError/invalid(_:)`` for a character outside the alphabet or a line shorter than its
    ///   length says; ``MacEncodingError/truncated(_:)`` if the input ends before the data does.
    mutating func read(into output: inout OutputRawSpan) throws(MacEncodingError) -> Int {
        if finished { return 0 }
        if readAhead != nil { readAhead!.advance(to: min(position, section.body.upperBound)) }
        return section.isBase64 ? try readBase64(into: &output) : try readUU(into: &output)
    }

    /// For a decoder about to read all of its section of `file` (the whole input): it's asked for ahead of it.
    mutating func readAhead(of file: MappedFile) {
        readAhead = MappedFile.ReadAhead(file, position..<section.body.upperBound, readsWhole: true)
    }

    // MARK: uuencode

    private mutating func readUU(into output: inout OutputRawSpan) throws(MacEncodingError) -> Int {
        // Unsafe: spans over the mapping and the staging buffer. Safe: the mapping is the caller's, alive while this
        // reads it; the staging buffer is `self`'s; both spans end with this call.
        let text = unsafe RawSpan(_unsafeBytes: input)
        // The pointer bound first: a span made from `staging.base` directly crashed Swift 6.4.4's optimizer
        // (CopyPropagation's ownership check), as in `BinHexStream.gather`.
        let base = unsafe staging
        var staged = unsafe MutableRawSpan(_unsafeStart: base, byteCount: stagingCapacity)
        let end = section.body.upperBound
        let start = output.byteCount
        var characters = 0
        // Bytes the staged characters decode to (a whole number of groups: 3 per 4 characters).
        var stagedBytes = 0
        while position < end, !finished {
            // Room for the longest line in the staging buffer (84 characters) and in the output (63 bytes) after what's
            // staged: otherwise decode what's staged and return.
            guard characters &+ 84 <= stagingCapacity, stagedBytes &+ 63 <= output.freeCapacity else { break }
            let lineEnd = text.extracting(position..<end).firstByteOffset(where: { UUEncode.isLineBreak($0) }).map { position &+ $0 } ?? end
            let lineStart = position
            position = lineEnd &+ 1
            line &+= 1
            guard lineEnd > lineStart else { continue } // an empty line (CRLF's second half, or a blank line)
            let length = Int((text.byte(at: lineStart) &- 0x20) & 0x3F)
            if length == 0 {
                finished = true
                break
            }
            let needed = (length &+ 2) / 3 &* 4
            guard lineEnd &- lineStart &- 1 >= needed else { throw .invalid("uuencoded line \(line) (shorter than its length says)") }
            staged.copyBytes(from: text.extracting((lineStart &+ 1)..<(lineStart &+ 1 &+ needed)), toByteOffset: characters)
            characters &+= needed
            stagedBytes &+= needed / 4 &* 3
            if length % 3 != 0 {
                // A line that isn't a whole number of groups (the last, usually): its last group cut to the characters
                // its bytes need (2 for 1, 3 for 2), decoded as a last group, so it ends this pass.
                characters &-= length % 3 == 1 ? 2 : 1
                try flushUU(staged, characters, into: &output)
                characters = 0
                stagedBytes = 0
            }
        }
        if characters > 0 { try flushUU(staged, characters, into: &output) }
        if position >= end, !finished {
            guard section.terminated else { throw .truncated("uuencoded file (no end line)") }
            // The end line came without a line of length 0 before it: the data ends there too (uudecode accepts it).
            finished = true
        }
        return output.byteCount &- start
    }

    /// Decodes the first `characters` staged into `output`.
    private func flushUU(_ staged: borrowing MutableRawSpan, _ characters: Int, into output: inout OutputRawSpan) throws(MacEncodingError) {
        let text = staged.bytes.extracting(first: characters)
        let valid = output.withAlignedBytesWriter { writer in SixBit.decode(text, .uuencode, into: &writer) }
        guard valid else { throw .invalid("uuencoded data near line \(line) (a character outside uuencode's alphabet)") }
    }

    // MARK: Base64

    private mutating func readBase64(into output: inout OutputRawSpan) throws(MacEncodingError) -> Int {
        // Unsafe: as in `readUU` (and the pointer bound first, as there).
        let text = unsafe RawSpan(_unsafeBytes: input)
        let base = unsafe staging
        var staged = unsafe MutableRawSpan(_unsafeStart: base, byteCount: stagingCapacity)
        let end = section.body.upperBound
        let start = output.byteCount
        // At most as many characters as the output has room for, in whole groups.
        let capacity = min(stagingCapacity, output.freeCapacity / 3 &* 4)
        var characters = carried
        while position < end, characters < capacity {
            let window = text.extracting(position..<min(end, position &+ (capacity &- characters)))
            let run = window.firstByteOffset(where: { UUEncode.isSpace($0) }) ?? window.byteCount
            if run > 0 {
                staged.copyBytes(from: window.extracting(first: run), toByteOffset: characters)
                characters &+= run
                position &+= run
            } else {
                position &+= 1
            }
        }
        let last = position >= end
        if last, !section.terminated { throw .truncated("Base64 file (no ==== line)") }
        var usable = last ? characters : characters & ~3
        if last {
            // Padding: the decoder takes the characters without it.
            while usable > 0, staged.bytes.byte(at: usable &- 1) == 0x3D {
                usable &-= 1
            }
        }
        do throws(LocatedBytesError) {
            let decoding = staged.bytes.extracting(first: usable)
            try output.withAlignedBytesWriter { writer throws(LocatedBytesError) in
                try Base64.decode(decoding, into: &writer, padding: false)
            }
        } catch {
            throw .invalid("Base64 data (\(error.error) at character \(error.byteOffset) of a pass)")
        }
        if last {
            finished = true
            carried = 0
        } else {
            // The 0–3 characters of a group cut by the pass, to the front.
            let rest = characters &- usable
            if rest > 0 { staged.copyBytes(within: usable..<characters, toByteOffset: 0) }
            carried = rest
        }
        return output.byteCount &- start
    }
}
