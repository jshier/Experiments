public import Bytes
public import HTTPBytes

/// What ``HTTP1ChunkedDecoder/next(in:)`` found.
public enum HTTP1ChunkEvent: ~Escapable {
    /// Body bytes: a slice of the input, never copied.
    case data(RawSpan)
    /// A trailer field (RFC 9112 §7.1.2), after the last chunk.
    case trailer(HTTPFieldView)
    /// The body's end: the chunked coding's last byte has been consumed.
    case end
    /// The input ends before the next event does.
    case needsMore
}

/// Chunked transfer coding (RFC 9112 §7.1), decoded without copying: each ``HTTP1ChunkEvent/data(_:)`` is a slice of the
/// bytes given, from which the caller reads (or hands to a content decoder) directly.
///
/// ```swift
/// var decoder = HTTP1ChunkedDecoder()
/// loop: while true {
///     switch try decoder.next(in: &unread) {
///     case .data(let bytes): consume(bytes)
///     case .trailer(let field): …
///     case .end: break loop                         // what's left of `unread` comes after the body
///     case .needsMore: unread = await more(after: unread)
///     }
/// }
/// ```
///
/// Each call takes the bytes that its event used from those not yet read (``next(in:consumed:)`` says how many they are instead). Chunk-size lines (hexadecimal size, then extensions, which are checked for control characters and their
/// length limit, and ignored) and the CR LF after each chunk's data are consumed along with the data event that
/// follows them, so a call returns data whenever there is some.
@frozen
public struct HTTP1ChunkedDecoder: Sendable {
    /// The most bytes of chunk extensions on one chunk-size line (RFC 9112 §7.1.1 lets a recipient limit them; they're
    /// a way to make a server buffer without limit otherwise).
    public var maximumExtensionByteCount: Int
    /// Whether lines may end in a bare LF.
    public var allowsBareLineFeed: Bool
    /// The most trailer fields.
    public var maximumTrailerCount: Int
    /// The most bytes of chunk extensions in a whole body.
    public var maximumTotalExtensionByteCount: Int
    @usableFromInline var extensionByteCount = 0
    /// The most bytes the trailer section may have (``HTTP1Error/headTooLarge`` beyond it; 16 KiB by default).
    public var maximumTrailerSectionByteCount = 16_384
    @usableFromInline var trailerByteCount = 0

    @usableFromInline var remaining = 0
    @usableFromInline var phase = Phase.size
    @usableFromInline var trailerCount = 0
    /// Whether ``next(in:consumed:)`` stops after the last chunk's line, returning ``HTTP1ChunkEvent/needsMore`` with
    /// the line consumed, before reading the trailer section (``HTTP1Dechunker``'s ``HTTP1Dechunker/Trailers/leave``).
    @usableFromInline var pausesAtTrailers = false

    /// The last size line read as one word: its digits and CR, where they are in the word, its size, and how many digits. Senders
    /// mostly repeat one size, and a line that's the same needs no arithmetic: the next chunk's place then doesn't wait for this
    /// one's digits (7 cycles a chunk instead of 24: HTTPBytes/RESULTS.md, 2026-12-27).
    @usableFromInline var lastLine: UInt64 = 0
    @usableFromInline var lastMask: UInt64 = ~0
    @usableFromInline var lastSize = 0
    @usableFromInline var lastDigitCount = 0

    /// Whether a size may have anything after it on its line, from a blank or a `;` on, that isn't a control character: blanks that old servers pad
    /// it with (`1a  \r\n`), extensions that aren't any (`1a;\r\n`). For clients: what a server lets pass, the proxy before it may have read
    /// otherwise. (``hasLooseSizeLines`` says when it mattered.)
    public var allowsLooseSizeLines: Bool
    /// Whether a size line was read that RFC 9112 doesn't allow: nothing more should come on that connection.
    public var hasLooseSizeLines: Bool { sawLooseSizeLine }
    @usableFromInline var sawLooseSizeLine = false

    @frozen @usableFromInline
    enum Phase: Sendable { case size, data, dataEnd, trailers, done }

    @inlinable
    public init(maximumExtensionByteCount: Int = 4096, maximumTotalExtensionByteCount: Int = 16_384, allowsBareLineFeed: Bool = false,
                allowsLooseSizeLines: Bool = false, maximumTrailerCount: Int = 64) {
        self.maximumExtensionByteCount = maximumExtensionByteCount
        self.maximumTotalExtensionByteCount = maximumTotalExtensionByteCount
        self.allowsBareLineFeed = allowsBareLineFeed
        self.allowsLooseSizeLines = allowsLooseSizeLines
        self.maximumTrailerCount = maximumTrailerCount
    }

    /// The next event in `bytes`, the body's unread bytes. What it used is taken from them: nothing for ``HTTP1ChunkEvent/needsMore``, which wants these bytes again with more after
    /// them, nor if it throws.
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    public mutating func next(in bytes: inout RawSpan) throws(HTTP1Error) -> HTTP1ChunkEvent {
        let given = bytes
        var consumed = 0
        let event = try next(in: given, consumed: &consumed)
        bytes = given.extracting(droppingFirst: consumed)
        return event
    }

    /// The next event in `bytes`, the body's bytes not yet consumed, for whoever keeps count of them.
    ///
    /// - Parameters:
    ///   - bytes: The unconsumed bytes.
    ///   - consumed: Set to how many of `bytes` the event used (0 for ``HTTP1ChunkEvent/needsMore``).
    @inlinable @inline(__always)
    @_lifetime(copy bytes)
    public mutating func next(in bytes: RawSpan, consumed: inout Int) throws(HTTP1Error) -> HTTP1ChunkEvent {
        // The usual way from one chunk's data to the next's, at once: CR LF, one to seven digits, CR LF, and data. Whatever
        // isn't that (or ends too soon to tell) goes through the states, which decide everything exactly.
        let count = bytes.byteCount
        // (Unsafe, here and in this block: unchecked reads, and slices. Safe: none goes past the 24 bytes that are there, and data ends at `count` at the latest.)
        if _fastPath(count >= 24), unsafe phase == .dataEnd ? bytes.word(0, as: UInt16.self) == .crlf : phase == .size {
            let start = phase == .dataEnd ? 2 : 0
            let word = unsafe bytes.word(start, as: UInt64.self)
            var size = lastSize, digitCount = lastDigitCount
            if (word ^ lastLine) & lastMask != 0 {
                (size, digitCount) = Self.lineSize(word)
                if size > 0 {
                    lastMask = ~0 &>> UInt64(56 &- 8 &* digitCount)
                    lastLine = word & lastMask
                    (lastSize, lastDigitCount) = (size, digitCount)
                }
            }
            // At most 2 + 7 + 2 of the 24 bytes, so some of the data is there.
            if unsafe _fastPath(size > 0 && bytes.byte(start &+ digitCount &+ 1) == .lf) {
                let position = start &+ digitCount &+ 2
                // (Two ways, not the smaller: what follows a whole chunk then doesn't wait for the count.)
                if _fastPath(size <= count &- position) {
                    remaining = 0
                    phase = .dataEnd
                    consumed = position &+ size
                    return unsafe .data(bytes.slice(position, position &+ size))
                }
                remaining = size &- (count &- position)
                phase = .data
                consumed = count
                return unsafe .data(bytes.slice(position, count))
            }
        }
        // (Its own variable: one that's passed `inout` is kept in memory, and the way above would wait for it there.)
        consumed = 0
        var used = 0
        let event = try nextByState(in: bytes, consumed: &used)
        consumed = used
        return event
    }

    /// ``shortSize(_:)``, sizes under 64 KiB by way of their number of digits, which branches choose: predicted, unlike the shifts by
    /// that number, they leave the next chunk's place waiting for little but the digits.
    @inlinable @inline(__always)
    static func lineSize(_ word: UInt64) -> (size: Int, digitCount: Int) {
        let crlf: UInt64 = 0x0A0D, low: UInt64 = 0x0F
        if (word &>> 24) & 0xFFFF == crlf, let values = digitValues(word & 0xFF_FFFF, count: 3) {
            return (Int(truncatingIfNeeded: (values & low) &<< 8 | (values &>> 4) & 0xF0 | values &>> 16), 3)
        }
        if (word &>> 32) & 0xFFFF == crlf, let values = digitValues(word & 0xFFFF_FFFF, count: 4) {
            return (Int(truncatingIfNeeded: (values & low) &<< 12 | (values & 0xF00) | (values &>> 12) & 0xF0 | values &>> 24), 4)
        }
        if (word &>> 16) & 0xFFFF == crlf, let values = digitValues(word & 0xFFFF, count: 2) {
            return (Int(truncatingIfNeeded: (values & low) &<< 4 | values &>> 8), 2)
        }
        return shortSize(word)
    }

    /// The values of `count` hexadecimal digits, each in its byte; `nil` if one isn't.
    @inlinable @inline(__always)
    static func digitValues(_ text: UInt64, count: UInt64) -> UInt64? {
        let ones: UInt64 = 0x0101_0101 &>> (32 &- 8 &* count)
        // As in `shortSize`.
        let letters = (text &>> 6) & ones
        let values = (text & (ones &* 0x0F)) &+ letters &+ (letters &<< 3)
        let highs = (text | (letters &<< 5)) & (ones &* 0xF0)
        let carries = ((values &+ (ones &* 6)) &>> 4) & ones
        let wrong = (highs ^ (ones &* 0x30 &+ (letters &* 0x30))) | (values & (ones &* 0x10)) | (carries ^ letters)
        return _fastPath(wrong == 0) ? values : nil
    }

    /// The size in `word`, the first eight bytes of a size line, if they are one to seven hexadecimal digits and a CR, and how
    /// many digits; otherwise a size of 0. All digits at once (there's no other user of a number that a CR ends, in one word).
    @inlinable @inline(__always)
    static func shortSize(_ word: UInt64) -> (size: Int, digitCount: Int) {
        let ones: UInt64 = 0x0101_0101_0101_0101
        let highBits = ones &* 0x80, lowHalves = ones &* 0x0F, highHalves = ones &* 0xF0, zeros = ones &* 0x30
        // The first CR: the lowest zero byte of the difference (borrows only disturb the bytes above it).
        let difference = word ^ (ones &* 0x0D)
        let ends = (difference &- ones) & ~difference & highBits
        let digitCount = ends.trailingZeroBitCount &>> 3
        // No CR, or no digits before it.
        guard digitCount &- 1 < 7, digitCount > 0 else { return (0, 0) }
        // The digits at the top, zeros (as characters) before them.
        let shift = UInt64(64 &- 8 &* digitCount)
        let text = (word &<< shift) | (zeros & ~(~0 &<< shift))
        // Letters have bit 6, and count from 9; in lowercase their high half is 6, a digit's 3.
        let letters = (text &>> 6) & ones
        let values = (text & lowHalves) &+ (letters &* 9)
        let highs = (text | (letters &<< 5)) & highHalves
        // A digit's value is under 10 and a letter's from 10 to 15: adding 6 carries for exactly the letters.
        let carries = ((values &+ (ones &* 6)) &>> 4) & ones
        let wrong = (highs ^ (zeros &+ (letters &* 0x30))) | (values & (ones &* 0x10)) | (carries ^ letters)
        guard wrong == 0
        else { return (0, 0) }
        // The first digit is the highest: half-bytes together, two by two.
        var size = values.byteSwapped
        size = (size | (size &>> 4)) & 0x00FF_00FF_00FF_00FF
        size = (size | (size &>> 8)) & 0x0000_FFFF_0000_FFFF
        size = (size | (size &>> 16)) & 0xFFFF_FFFF
        return (Int(truncatingIfNeeded: size), digitCount)
    }

    /// ``next(in:consumed:)``, state by state.
    @inlinable @inline(never)
    @_lifetime(copy bytes)
    mutating func nextByState(in bytes: RawSpan, consumed: inout Int) throws(HTTP1Error) -> HTTP1ChunkEvent {
        let count = bytes.byteCount
        var position = 0
        consumed = 0
        while true {
            switch phase {
            case .size:
                guard let (size, next) = try sizeLine(bytes, at: position) else {
                    // What this call consumed before the size line (the CR LF after the last chunk's data).
                    consumed = position
                    return .needsMore
                }
                // Lines are short without extensions (the size, CR LF): what's beyond 18 bytes counts toward the
                // body's limit (RFC 9112 §7.1.1: a recipient ought to limit the total, not only each line's).
                extensionByteCount &+= Swift.max(0, next &- position &- 18)
                guard extensionByteCount <= maximumTotalExtensionByteCount else { throw .chunkExtensionsTooLong }
                position = next
                remaining = size
                phase = size == 0 ? .trailers : .data
                if size == 0, pausesAtTrailers {
                    // `HTTP1Dechunker` leaving the trailer section to its caller: stop before it, once (the caller then
                    // reads the trailers with this decoder, which goes on normally).
                    pausesAtTrailers = false
                    consumed = position
                    return .needsMore
                }
            case .data:
                guard position < count else {
                    // A size line consumed, its data not here yet.
                    consumed = position
                    return .needsMore
                }
                let take = Swift.min(remaining, count &- position)
                remaining &-= take
                if remaining == 0 { phase = .dataEnd }
                consumed = position &+ take
                return .data(bytes.extracting(position..<position &+ take))
            case .dataEnd:
                // (Unsafe: unchecked reads. Safe: the two bytes are there, or `position` is compared with `count` first.)
                guard position &+ 2 <= count else {
                    if position < count, unsafe bytes.byte(position) != .cr, unsafe !(allowsBareLineFeed && bytes.byte(position) == .lf) {
                        throw .invalidChunkEnd
                    }
                    if allowsBareLineFeed, position < count, unsafe bytes.byte(position) == .lf {
                        position &+= 1
                        phase = .size
                        continue
                    }
                    consumed = position
                    return .needsMore
                }
                if unsafe bytes.byte(position) == .cr, unsafe bytes.byte(position &+ 1) == .lf {
                    position &+= 2
                } else if allowsBareLineFeed, unsafe bytes.byte(position) == .lf {
                    position &+= 1
                } else {
                    throw .invalidChunkEnd
                }
                phase = .size
            case .trailers:
                var scanner = HeadScanner()
                switch try scanner.fieldLine(bytes, at: position, allowsBareLineFeed: allowsBareLineFeed) {
                case let .field(nameEnd, valueStart, valueEnd, next):
                    guard trailerCount < maximumTrailerCount else { throw .tooManyFields }
                    trailerByteCount &+= next &- position
                    guard trailerByteCount <= maximumTrailerSectionByteCount else { throw .headTooLarge }
                    trailerCount &+= 1
                    consumed = next
                    let name = bytes.extracting(position..<nameEnd)
                    return .trailer(HTTPFieldView(name: name, value: bytes.extracting(valueStart..<valueEnd),
                                                  knownName: HTTPFieldName(caseInsensitive: name)))
                case let .end(next):
                    phase = .done
                    consumed = next
                    return .end
                case .needsMore:
                    // A trailer line that hasn't ended yet counts too: otherwise one endless line would be buffered forever.
                    guard trailerByteCount &+ (count &- position) <= maximumTrailerSectionByteCount else { throw .headTooLarge }
                    consumed = position
                    return .needsMore
                }
            case .done:
                return .end
            }
        }
    }

    /// Takes back the last `count` bytes of the data event just returned, which the caller didn't use: they come again,
    /// as data, on the next call (``HTTP1Dechunker`` with a full output, HTTPPayload's body decoder).
    @inlinable
    package mutating func giveBack(_ count: Int) {
        remaining &+= count
        phase = .data
    }

    /// A chunk-size line at `start`: its size and the offset after it, or `nil` if it isn't all there.
    @inlinable
    mutating func sizeLine(_ bytes: RawSpan, at start: Int) throws(HTTP1Error) -> (Int, Int)? {
        let count = bytes.byteCount
        // 15 hexadecimal digits at most: no overflow, and no chunk anyone can send is larger. A 16th is left unread and
        // fails below as an extension that doesn't start with `;`.
        var digits = BigEndianBytesReader(bytes.extracting(droppingFirst: start))
        let size: Int
        do throws(BytesError) {
            size = try digits.read(Int.self, asciiHexDigitsUpTo: 15)
        } catch {
            if error == .insufficientData { return nil }
            throw .invalidChunkSize
        }
        // The digits run to the end (more may follow) or stop at a byte that isn't one.
        var position = start &+ digits.byteOffset
        guard position < count else { return nil }
        // Extensions or the line end.
        // (Unsafe, here and below: unchecked reads. Safe: each offset is compared with `count` first, and what the two functions give is below it.)
        let first = unsafe bytes.byte(position)
        if first != .cr && first != .lf {
            let end: Int?
            do throws(HTTP1Error) {
                end = try Self.extensionsEnd(bytes, from: position, limit: maximumExtensionByteCount)
            } catch {
                guard allowsLooseSizeLines, error == .invalidChunkSize else { throw error }
                end = try Self.looseLineEnd(bytes, from: position, limit: maximumExtensionByteCount)
                sawLooseSizeLine = true
            }
            guard let end else { return nil }
            position = end
        }
        switch unsafe bytes.byte(position) {
        case .cr:
            guard position &+ 1 < count else { return nil }
            guard unsafe bytes.byte(position &+ 1) == .lf else { throw .invalidChunkSize }
            return (size, position &+ 2)
        case .lf:
            guard allowsBareLineFeed else { throw .invalidChunkSize }
            return (size, position &+ 1)
        default:
            throw .invalidChunkSize
        }
    }

    /// The offset of the CR (or LF) ending a size line's extensions that start at `start`, checked against RFC 9112
    /// §7.1.1's grammar: `*( BWS ";" BWS ext-name [ BWS "=" BWS ext-val ] )`, a name a token, a value a token or a
    /// quoted string; whitespace only before a `;` or around `=` (so `a \r\n` is malformed, as llhttp holds). `nil` if
    /// the bytes end first; at most `limit` bytes. Out of line: extensions are rare, and this keeps the decode loop small.
    @usableFromInline
    static func extensionsEnd(_ bytes: RawSpan, from start: Int, limit: Int) throws(HTTP1Error) -> Int? {
        // (Unsafe, in all of this: unchecked reads. Safe: each offset is compared with `end` first, which is in the bytes.)
        let end = limit < bytes.byteCount &- start ? start &+ limit &+ 1 : bytes.byteCount
        var position = start
        @inline(__always) func skipWhitespace() {
            while position < end, case let byte = unsafe bytes.byte(position), byte == .space || byte == .tab {
                position &+= 1
            }
        }
        @inline(__always) func token() -> Int {
            let first = position
            while position < end, unsafe isTokenByte(bytes.byte(position)) {
                position &+= 1
            }
            return position &- first
        }
        while true {
            let beforeWhitespace = position
            skipWhitespace()
            guard position < end else { break }
            let byte = unsafe bytes.byte(position)
            if byte == .cr || byte == .lf {
                // The line's end, but not after whitespace that no `;` followed.
                guard position == beforeWhitespace else { throw .invalidChunkSize }
                return position
            }
            guard byte == 0x3B else { throw .invalidChunkSize }
            position &+= 1
            skipWhitespace()
            guard token() > 0 || position == end else { throw .invalidChunkSize }
            // Whitespace after a name only before `=` (BWS "=" BWS); otherwise it's left for the loop's check, which
            // allows it only before a `;`.
            let afterName = position
            skipWhitespace()
            guard position < end else { break }
            guard unsafe bytes.byte(position) == 0x3D else {
                position = afterName
                continue
            }
            position &+= 1
            skipWhitespace()
            guard position < end else { break }
            if unsafe bytes.byte(position) == 0x22 {
                // quoted-string: qdtext (tab, space, 0x21, 0x23–0x5B, 0x5D–0x7E, 0x80–0xFF) or a backslash pair.
                position &+= 1
                var closed = false
                while position < end {
                    let character = unsafe bytes.byte(position)
                    if character == 0x22 { position &+= 1; closed = true; break }
                    if character == 0x5C {
                        guard position &+ 1 < end else { position = end; break }
                        let escaped = unsafe bytes.byte(position &+ 1)
                        guard escaped == .tab || escaped >= 0x20 && escaped != 0x7F else { throw .invalidChunkSize }
                        position &+= 2
                        continue
                    }
                    guard character == .tab || character >= 0x20 && character != 0x7F else { throw .invalidChunkSize }
                    position &+= 1
                }
                if !closed { break }
            } else {
                guard token() > 0 || position == end else { throw .invalidChunkSize }
            }
        }
        // The bytes ran out (or the limit): more may come, unless the limit was reached.
        guard end &- start <= limit else { throw .chunkExtensionsTooLong }
        return nil
    }

    /// The offset of the CR (or LF) ending a size line, whatever else is on it from `start` on, where the digits end: a blank or a `;`
    /// does that, and nothing does if it's another digit or a letter. No control characters, which another reader may take for
    /// the line's end. `nil` and the limit as for ``extensionsEnd(_:from:limit:)``.
    @usableFromInline
    static func looseLineEnd(_ bytes: RawSpan, from start: Int, limit: Int) throws(HTTP1Error) -> Int? {
        // (Unsafe: unchecked reads. Safe: whoever calls this has seen that there's a byte at `start`, and the others are before `end`.)
        let first = unsafe bytes.byte(start)
        guard first == .space || first == .tab || first == 0x3B else { throw .invalidChunkSize }
        let end = limit < bytes.byteCount &- start ? start &+ limit &+ 1 : bytes.byteCount
        for position in start..<end {
            let byte = unsafe bytes.byte(position)
            if byte == .cr || byte == .lf { return position }
            guard byte == .tab || byte >= 0x20 && byte != 0x7F else { throw .invalidChunkSize }
        }
        guard end &- start <= limit else { throw .chunkExtensionsTooLong }
        return nil
    }

    /// Whether `byte` is a token character (RFC 9110 §5.6.2).
    @inlinable @inline(__always)
    static func isTokenByte(_ byte: UInt8) -> Bool {
        isTokenCharacter(byte)
    }
}

/// Chunked transfer coding's writing side: a chunk's size line before its data, and the last chunk.
public enum HTTP1ChunkedEncoder {
    /// Writes the size line for a chunk of `byteCount` bytes (`byteCount > 0`): lowercase hexadecimal, then CR LF (at
    /// most 18 bytes).
    @inlinable
    public static func writeSizeLine(_ byteCount: Int, to writer: inout AlignedBytesWriter) throws(BytesError) {
        precondition(byteCount > 0, "a chunk's size; the last chunk is `writeLastChunk`")
        try writer.write(byteCount, asciiHexDigits: (Int.bitWidth &- byteCount.leadingZeroBitCount &+ 3) / 4)
        try writer.write("\r\n")
    }

    /// Writes the CR LF after a chunk's data.
    @inlinable
    public static func writeChunkEnd(to writer: inout AlignedBytesWriter) throws(BytesError) {
        try writer.write("\r\n")
    }

    /// Writes the last chunk and an empty trailer section: `0` CR LF CR LF.
    @inlinable
    public static func writeLastChunk(to writer: inout AlignedBytesWriter) throws(BytesError) {
        try writer.write("0\r\n\r\n")
    }
}
