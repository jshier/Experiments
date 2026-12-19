import _Builtin_intrinsics.arm.acle

// The principles slides' examples, principles 6 to 10: the code on each slide is the code here (names shortened on
// the slide), and PrinciplesBTests checks that each pair gives the same answers.

// MARK: Principle 6: a ZIP central-directory header, 46 bytes and 17 fields

public struct CentralHeader: Equatable, Sendable {
    public var signature: UInt32 = 0
    public var versionMadeBy: UInt16 = 0, versionNeeded: UInt16 = 0, flags: UInt16 = 0, method: UInt16 = 0
    public var time: UInt16 = 0, date: UInt16 = 0
    public var crc: UInt32 = 0, compressedSize: UInt32 = 0, uncompressedSize: UInt32 = 0
    public var nameLength: UInt16 = 0, extraLength: UInt16 = 0, commentLength: UInt16 = 0
    public var disk: UInt16 = 0, internalAttributes: UInt16 = 0
    public var externalAttributes: UInt32 = 0, localOffset: UInt32 = 0
    public init() {}
}

/// Reads with a check in each: every field asks whether enough bytes remain.
@inline(__always)
func readUInt16(_ bytes: Span<UInt8>, _ offset: inout Int) -> UInt16? {
    guard offset + 2 <= bytes.count else { return nil }
    defer { offset += 2 }
    return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
}

@inline(__always)
func readUInt32(_ bytes: Span<UInt8>, _ offset: inout Int) -> UInt32? {
    guard offset + 4 <= bytes.count else { return nil }
    defer { offset += 4 }
    return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
        | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
}

/// Field by field: 17 checks.
@inline(__always)
public func parseHeaderFieldByField(_ bytes: Span<UInt8>) -> CentralHeader? {
    var offset = 0
    var header = CentralHeader()
    guard let signature = readUInt32(bytes, &offset), signature == 0x0201_4B50 else { return nil }
    header.signature = signature
    guard let versionMadeBy = readUInt16(bytes, &offset) else { return nil }
    header.versionMadeBy = versionMadeBy
    guard let versionNeeded = readUInt16(bytes, &offset) else { return nil }
    header.versionNeeded = versionNeeded
    guard let flags = readUInt16(bytes, &offset) else { return nil }
    header.flags = flags
    guard let method = readUInt16(bytes, &offset) else { return nil }
    header.method = method
    guard let time = readUInt16(bytes, &offset) else { return nil }
    header.time = time
    guard let date = readUInt16(bytes, &offset) else { return nil }
    header.date = date
    guard let crc = readUInt32(bytes, &offset) else { return nil }
    header.crc = crc
    guard let compressedSize = readUInt32(bytes, &offset) else { return nil }
    header.compressedSize = compressedSize
    guard let uncompressedSize = readUInt32(bytes, &offset) else { return nil }
    header.uncompressedSize = uncompressedSize
    guard let nameLength = readUInt16(bytes, &offset) else { return nil }
    header.nameLength = nameLength
    guard let extraLength = readUInt16(bytes, &offset) else { return nil }
    header.extraLength = extraLength
    guard let commentLength = readUInt16(bytes, &offset) else { return nil }
    header.commentLength = commentLength
    guard let disk = readUInt16(bytes, &offset) else { return nil }
    header.disk = disk
    guard let internalAttributes = readUInt16(bytes, &offset) else { return nil }
    header.internalAttributes = internalAttributes
    guard let externalAttributes = readUInt32(bytes, &offset) else { return nil }
    header.externalAttributes = externalAttributes
    guard let localOffset = readUInt32(bytes, &offset) else { return nil }
    header.localOffset = localOffset
    return header
}

@inline(__always)
func uint16(_ record: Span<UInt8>, _ offset: Int) -> UInt16 {
    UInt16(record[offset]) | UInt16(record[offset + 1]) << 8
}

@inline(__always)
func uint32(_ record: Span<UInt8>, _ offset: Int) -> UInt32 {
    UInt32(record[offset]) | UInt32(record[offset + 1]) << 8 | UInt32(record[offset + 2]) << 16 | UInt32(record[offset + 3]) << 24
}

/// One check for the record: with `count == 46` known, every constant offset is provably in bounds.
@inline(__always)
public func parseHeaderAsRecord(_ bytes: Span<UInt8>) -> CentralHeader? {
    guard bytes.count >= 46 else { return nil }
    let record = bytes.extracting(first: 46)
    var header = CentralHeader()
    header.signature = uint32(record, 0)
    guard header.signature == 0x0201_4B50 else { return nil }
    header.versionMadeBy = uint16(record, 4)
    header.versionNeeded = uint16(record, 6)
    header.flags = uint16(record, 8)
    header.method = uint16(record, 10)
    header.time = uint16(record, 12)
    header.date = uint16(record, 14)
    header.crc = uint32(record, 16)
    header.compressedSize = uint32(record, 20)
    header.uncompressedSize = uint32(record, 24)
    header.nameLength = uint16(record, 28)
    header.extraLength = uint16(record, 30)
    header.commentLength = uint16(record, 32)
    header.disk = uint16(record, 34)
    header.internalAttributes = uint16(record, 36)
    header.externalAttributes = uint32(record, 38)
    header.localOffset = uint32(record, 42)
    return header
}

/// A directory of `count` headers back to back, each 46 bytes (names omitted), with varied field values.
public func makeHeaderDirectory(count: Int, seed: UInt64 = 7) -> [UInt8] {
    var state = seed
    var bytes: [UInt8] = []
    bytes.reserveCapacity(count * 46)
    for _ in 0..<count {
        bytes += [0x50, 0x4B, 0x01, 0x02]
        for _ in 0..<42 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bytes.append(UInt8(truncatingIfNeeded: state >> 56))
        }
    }
    return bytes
}

/// Parses every header of `directory` with `parse` and folds fields into one number, so no field is dead code.
@inline(__always)
func foldHeaders(_ directory: Span<UInt8>, _ parse: (Span<UInt8>) -> CentralHeader?) -> Int {
    var total = 0
    var offset = 0
    while offset + 46 <= directory.count {
        guard let header = parse(directory.extracting(offset..<directory.count)) else { return -1 }
        total &+= Int(header.crc) &+ Int(header.compressedSize) &+ Int(header.uncompressedSize) &+ Int(header.localOffset)
        total &+= Int(header.method) &+ Int(header.nameLength) &+ Int(header.extraLength) &+ Int(header.commentLength)
        offset += 46
    }
    return total
}

@inline(never)
public func sumHeadersFieldByField(_ directory: Span<UInt8>) -> Int { foldHeaders(directory, parseHeaderFieldByField) }

@inline(never)
public func sumHeadersAsRecord(_ directory: Span<UInt8>) -> Int { foldHeaders(directory, parseHeaderAsRecord) }

// MARK: Principle 7: Latin-1 to UTF-8, a branch per byte or arithmetic

/// Latin-1 bytes as UTF-8, with a branch per byte: a byte below 0x80 is one byte of output, any other is two.
/// On text where either is equally likely, the branch is a coin toss.
@inline(never)
public func latin1ToUTF8Branches(_ input: Span<UInt8>) -> [UInt8] {
    // Safe: the output has room for two bytes per input byte, plus one for the arithmetic form's spare store.
    unsafe [UInt8](unsafeUninitializedCapacity: input.count * 2 + 1) { output, count in
        var length = 0
        for index in input.indices {
            let byte = input[index]
            if byte < 0x80 {
                unsafe output[length] = byte
                length &+= 1
            } else {
                unsafe output[length] = 0xC0 | byte >> 6
                unsafe output[length &+ 1] = 0x80 | byte & 0x3F
                length &+= 2
            }
        }
        count = length
    }
}

/// The same output with no branch to predict: always store two bytes, then advance by one or two. A one-byte
/// character's second store is overwritten by the next character.
@inline(never)
public func latin1ToUTF8Arithmetic(_ input: Span<UInt8>) -> [UInt8] {
    // Safe: the output has room for two bytes per input byte, plus one for the arithmetic form's spare store.
    unsafe [UInt8](unsafeUninitializedCapacity: input.count * 2 + 1) { output, count in
        var length = 0
        for index in input.indices {
            let byte = input[index]
            let wide = Int(byte >> 7) // 0 for ASCII, 1 otherwise
            unsafe output[length] = byte < 0x80 ? byte : 0xC0 | byte >> 6
            unsafe output[length &+ 1] = 0x80 | byte & 0x3F
            length &+= 1 &+ wide
        }
        count = length
    }
}

/// Latin-1 text in which each byte is ASCII or not at random: the unpredictable case.
public func makeLatin1Text(count: Int, seed: UInt64 = 11) -> [UInt8] {
    var state = seed
    return (0..<count).map { _ in
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return UInt8(truncatingIfNeeded: state >> 56)
    }
}

/// Latin-1 text that is all ASCII: the predictable case.
public func makeASCIIText(count: Int) -> [UInt8] {
    (0..<count).map { UInt8(0x20 + $0 % 95) }
}

// MARK: Principle 8: ASCII validation, an early exit or an accumulator

/// A branch per byte, and a return in the loop: the vector loop would already have run the lanes after it.
@inline(never)
public func isASCIIEarlyExit(_ bytes: Span<UInt8>) -> Bool {
    for index in bytes.indices where bytes[index] >= 0x80 { return false }
    return true
}

/// Every byte ORed into one value, tested once after the loop: every lane does the same work.
@inline(never)
public func isASCIIAccumulating(_ bytes: Span<UInt8>) -> Bool {
    var bits: UInt8 = 0
    for index in bytes.indices { bits |= bytes[index] }
    return bits < 0x80
}

// MARK: Principle 9: CRC-32 a byte at a time, or eight bytes in one instruction

/// The CRC-32 table for the polynomial 0xEDB88320, a literal so it sits in read-only data.
let crcTable: InlineArray<256, UInt32> = [
    0x00000000, 0x77073096, 0xEE0E612C, 0x990951BA, 0x076DC419, 0x706AF48F, 0xE963A535, 0x9E6495A3,
    0x0EDB8832, 0x79DCB8A4, 0xE0D5E91E, 0x97D2D988, 0x09B64C2B, 0x7EB17CBD, 0xE7B82D07, 0x90BF1D91,
    0x1DB71064, 0x6AB020F2, 0xF3B97148, 0x84BE41DE, 0x1ADAD47D, 0x6DDDE4EB, 0xF4D4B551, 0x83D385C7,
    0x136C9856, 0x646BA8C0, 0xFD62F97A, 0x8A65C9EC, 0x14015C4F, 0x63066CD9, 0xFA0F3D63, 0x8D080DF5,
    0x3B6E20C8, 0x4C69105E, 0xD56041E4, 0xA2677172, 0x3C03E4D1, 0x4B04D447, 0xD20D85FD, 0xA50AB56B,
    0x35B5A8FA, 0x42B2986C, 0xDBBBC9D6, 0xACBCF940, 0x32D86CE3, 0x45DF5C75, 0xDCD60DCF, 0xABD13D59,
    0x26D930AC, 0x51DE003A, 0xC8D75180, 0xBFD06116, 0x21B4F4B5, 0x56B3C423, 0xCFBA9599, 0xB8BDA50F,
    0x2802B89E, 0x5F058808, 0xC60CD9B2, 0xB10BE924, 0x2F6F7C87, 0x58684C11, 0xC1611DAB, 0xB6662D3D,
    0x76DC4190, 0x01DB7106, 0x98D220BC, 0xEFD5102A, 0x71B18589, 0x06B6B51F, 0x9FBFE4A5, 0xE8B8D433,
    0x7807C9A2, 0x0F00F934, 0x9609A88E, 0xE10E9818, 0x7F6A0DBB, 0x086D3D2D, 0x91646C97, 0xE6635C01,
    0x6B6B51F4, 0x1C6C6162, 0x856530D8, 0xF262004E, 0x6C0695ED, 0x1B01A57B, 0x8208F4C1, 0xF50FC457,
    0x65B0D9C6, 0x12B7E950, 0x8BBEB8EA, 0xFCB9887C, 0x62DD1DDF, 0x15DA2D49, 0x8CD37CF3, 0xFBD44C65,
    0x4DB26158, 0x3AB551CE, 0xA3BC0074, 0xD4BB30E2, 0x4ADFA541, 0x3DD895D7, 0xA4D1C46D, 0xD3D6F4FB,
    0x4369E96A, 0x346ED9FC, 0xAD678846, 0xDA60B8D0, 0x44042D73, 0x33031DE5, 0xAA0A4C5F, 0xDD0D7CC9,
    0x5005713C, 0x270241AA, 0xBE0B1010, 0xC90C2086, 0x5768B525, 0x206F85B3, 0xB966D409, 0xCE61E49F,
    0x5EDEF90E, 0x29D9C998, 0xB0D09822, 0xC7D7A8B4, 0x59B33D17, 0x2EB40D81, 0xB7BD5C3B, 0xC0BA6CAD,
    0xEDB88320, 0x9ABFB3B6, 0x03B6E20C, 0x74B1D29A, 0xEAD54739, 0x9DD277AF, 0x04DB2615, 0x73DC1683,
    0xE3630B12, 0x94643B84, 0x0D6D6A3E, 0x7A6A5AA8, 0xE40ECF0B, 0x9309FF9D, 0x0A00AE27, 0x7D079EB1,
    0xF00F9344, 0x8708A3D2, 0x1E01F268, 0x6906C2FE, 0xF762575D, 0x806567CB, 0x196C3671, 0x6E6B06E7,
    0xFED41B76, 0x89D32BE0, 0x10DA7A5A, 0x67DD4ACC, 0xF9B9DF6F, 0x8EBEEFF9, 0x17B7BE43, 0x60B08ED5,
    0xD6D6A3E8, 0xA1D1937E, 0x38D8C2C4, 0x4FDFF252, 0xD1BB67F1, 0xA6BC5767, 0x3FB506DD, 0x48B2364B,
    0xD80D2BDA, 0xAF0A1B4C, 0x36034AF6, 0x41047A60, 0xDF60EFC3, 0xA867DF55, 0x316E8EEF, 0x4669BE79,
    0xCB61B38C, 0xBC66831A, 0x256FD2A0, 0x5268E236, 0xCC0C7795, 0xBB0B4703, 0x220216B9, 0x5505262F,
    0xC5BA3BBE, 0xB2BD0B28, 0x2BB45A92, 0x5CB36A04, 0xC2D7FFA7, 0xB5D0CF31, 0x2CD99E8B, 0x5BDEAE1D,
    0x9B64C2B0, 0xEC63F226, 0x756AA39C, 0x026D930A, 0x9C0906A9, 0xEB0E363F, 0x72076785, 0x05005713,
    0x95BF4A82, 0xE2B87A14, 0x7BB12BAE, 0x0CB61B38, 0x92D28E9B, 0xE5D5BE0D, 0x7CDCEFB7, 0x0BDBDF21,
    0x86D3D2D4, 0xF1D4E242, 0x68DDB3F8, 0x1FDA836E, 0x81BE16CD, 0xF6B9265B, 0x6FB077E1, 0x18B74777,
    0x88085AE6, 0xFF0F6A70, 0x66063BCA, 0x11010B5C, 0x8F659EFF, 0xF862AE69, 0x616BFFD3, 0x166CCF45,
    0xA00AE278, 0xD70DD2EE, 0x4E048354, 0x3903B3C2, 0xA7672661, 0xD06016F7, 0x4969474D, 0x3E6E77DB,
    0xAED16A4A, 0xD9D65ADC, 0x40DF0B66, 0x37D83BF0, 0xA9BCAE53, 0xDEBB9EC5, 0x47B2CF7F, 0x30B5FFE9,
    0xBDBDF21C, 0xCABAC28A, 0x53B39330, 0x24B4A3A6, 0xBAD03605, 0xCDD70693, 0x54DE5729, 0x23D967BF,
    0xB3667A2E, 0xC4614AB8, 0x5D681B02, 0x2A6F2B94, 0xB40BBE37, 0xC30C8EA1, 0x5A05DF1B, 0x2D02EF8D,
]

/// The table's way: one lookup per byte, each waiting on the CRC the last one made.
@inline(never)
public func crc32ByTable(_ bytes: Span<UInt8>) -> UInt32 {
    let table = crcTable
    var crc: UInt32 = 0xFFFF_FFFF
    for index in bytes.indices {
        let slot = Int((crc ^ UInt32(bytes[index])) & 0xFF)
        crc = table[slot] ^ (crc >> 8)
    }
    return ~crc
}

/// The instruction's way: `crc32x` folds eight bytes into the CRC, and `crc32b` the last few.
@inline(never)
public func crc32ByInstruction(_ bytes: Span<UInt8>) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    var index = 0
    while index + 8 <= bytes.count {
        let word = load64(bytes, index)
        crc = __crc32d(crc, word)
        index += 8
    }
    while index < bytes.count {
        crc = __crc32b(crc, bytes[index])
        index += 1
    }
    return ~crc
}

// MARK: Principle 10: the same bytes, one chain or four

/// One vector accumulator: every OR waits for the last.
@inline(never)
public func orOneAccumulator(_ bytes: Span<UInt8>) -> UInt8 {
    var accumulator = SIMD16<UInt8>()
    var offset = 0
    while offset + 16 <= bytes.count {
        accumulator |= load16(bytes, offset)
        offset += 16
    }
    return finish(accumulator, bytes, offset)
}

/// Four blocks a pass, all into the same accumulator: fewer instructions, the same chain.
@inline(never)
public func orFourBlocksOneAccumulator(_ bytes: Span<UInt8>) -> UInt8 {
    var accumulator = SIMD16<UInt8>()
    var offset = 0
    while offset + 64 <= bytes.count {
        accumulator |= load16(bytes, offset)
        accumulator |= load16(bytes, offset + 16)
        accumulator |= load16(bytes, offset + 32)
        accumulator |= load16(bytes, offset + 48)
        offset += 64
    }
    while offset + 16 <= bytes.count {
        accumulator |= load16(bytes, offset)
        offset += 16
    }
    return finish(accumulator, bytes, offset)
}

/// Four accumulators, one per block of a pass: four independent chains.
@inline(never)
public func orFourAccumulators(_ bytes: Span<UInt8>) -> UInt8 {
    var a = SIMD16<UInt8>(), b = SIMD16<UInt8>(), c = SIMD16<UInt8>(), d = SIMD16<UInt8>()
    var offset = 0
    while offset + 64 <= bytes.count {
        a |= load16(bytes, offset)
        b |= load16(bytes, offset + 16)
        c |= load16(bytes, offset + 32)
        d |= load16(bytes, offset + 48)
        offset += 64
    }
    var accumulator = a | b | c | d
    while offset + 16 <= bytes.count {
        accumulator |= load16(bytes, offset)
        offset += 16
    }
    return finish(accumulator, bytes, offset)
}

@inline(__always)
func load16(_ bytes: Span<UInt8>, _ offset: Int) -> SIMD16<UInt8> {
    // Safe: every caller checks that the bytes it loads from `offset` are within `bytes.count`.
    bytes.withUnsafeBytes { unsafe $0.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self) }
}

/// The OR of the accumulator's lanes and of the bytes after the last whole block.
@inline(__always)
func finish(_ accumulator: SIMD16<UInt8>, _ bytes: Span<UInt8>, _ offset: Int) -> UInt8 {
    var bits: UInt8 = 0
    for lane in 0..<16 { bits |= accumulator[lane] }
    for index in offset..<bytes.count { bits |= bytes[index] }
    return bits
}

/// Eight bytes as one little-endian integer: one load.
@inline(__always)
func load64(_ bytes: Span<UInt8>, _ offset: Int) -> UInt64 {
    precondition(offset >= 0 && offset + 8 <= bytes.count)
    // Safe: the precondition above keeps the eight bytes inside `bytes`.
    return UInt64(littleEndian: bytes.withUnsafeBytes { unsafe $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) })
}
