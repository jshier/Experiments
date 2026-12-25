internal import Bytes
internal import BytesCompression

/// 7z's filters, decoding: branch converters for executable code (x86's BCJ, ARM, ARM Thumb, ARM64, PowerPC, SPARC,
/// IA-64, RISC-V), Delta, and byte swaps.
///
/// Each converts in place and returns how many bytes it finished: the rest (part of an instruction at the buffer's
/// end) waits for more data, and passes unconverted at the stream's end, as 7-Zip's filter coder does. The branch
/// converters are 7-Zip's (`Bra.c`, `Bra86.c`, `BraIA64.c`), the instruction position (`pc`) counting from the
/// coder's start offset property.
package struct Filter {
    package enum Kind: Hashable {
        case x86, arm, armThumb, arm64, ppc, sparc, ia64, riscv
        case delta(distance: Int)
        case swap2, swap4
    }

    package let kind: Kind
    /// The position of the next byte, as the converters count it (wrapping, as 7-Zip's 32-bit `pc`).
    private var pc: UInt32
    /// x86's state across calls: which of the previous three bytes were E8/E9 (7-Zip's `prevMask`).
    package private(set) var x86State: UInt32 = 0
    /// Delta's last `distance` bytes, newest last (empty for the other filters).
    private var history: [UInt8]

    package init(kind: Kind, startOffset: UInt32) {
        self.kind = kind
        pc = startOffset
        if case let .delta(distance) = kind { history = [UInt8](repeating: 0, count: distance) } else { history = [] }
    }

    /// Converts what it can of `bytes` in place: the count finished.
    package mutating func process(_ bytes: inout MutableRawSpan) -> Int {
        let processed = switch kind {
        case .x86: Self.x86(&bytes, pc: pc, state: &x86State)
        case .arm: Self.arm(&bytes, pc: pc)
        case .armThumb: Self.armThumb(&bytes, pc: pc)
        case .arm64: Self.arm64(&bytes, pc: pc)
        case .ppc: Self.ppc(&bytes, pc: pc)
        case .sparc: Self.sparc(&bytes, pc: pc)
        case .ia64: Self.ia64(&bytes, pc: pc)
        case .riscv: Self.riscv(&bytes, pc: pc)
        case let .delta(distance): Self.delta(&bytes, distance: distance, history: &history)
        case .swap2: Self.swap(&bytes, width: 2)
        case .swap4: Self.swap(&bytes, width: 4)
        }
        pc &+= UInt32(truncatingIfNeeded: processed)
        return processed
    }

    // MARK: Loads and stores

    @inline(__always)
    private static func byte(_ bytes: borrowing MutableRawSpan, _ offset: Int) -> UInt32 {
        UInt32(bytes.load(fromByteOffset: offset, as: UInt8.self))
    }

    @inline(__always)
    private static func le32(_ bytes: borrowing MutableRawSpan, _ offset: Int) -> UInt32 {
        UInt32(littleEndian: bytes.load(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    private static func le16(_ bytes: borrowing MutableRawSpan, _ offset: Int) -> UInt32 {
        UInt32(UInt16(littleEndian: bytes.load(fromByteOffset: offset, as: UInt16.self)))
    }

    @inline(__always)
    private static func storeLE32(_ bytes: inout MutableRawSpan, _ offset: Int, _ value: UInt32) {
        bytes.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt32.self)
    }

    @inline(__always)
    private static func storeBE32(_ bytes: inout MutableRawSpan, _ offset: Int, _ value: UInt32) {
        bytes.storeBytes(of: value.bigEndian, toByteOffset: offset, as: UInt32.self)
    }

    @inline(__always)
    private static func storeByte(_ bytes: inout MutableRawSpan, _ offset: Int, _ value: UInt32) {
        bytes.storeBytes(of: UInt8(truncatingIfNeeded: value), toByteOffset: offset, as: UInt8.self)
    }

    // MARK: x86 (BCJ)

    /// 7-Zip's x86 converter: the operand of each E8 (call) and E9 (jump) whose top byte is 00 or FF, made relative
    /// again; `state` remembers which of the last three bytes were E8/E9 (a following one isn't an opcode). The next E8 or E9 is
    /// found 16 bytes at a time (BytesCompression's `X86Calls`).
    static func x86(_ bytes: inout MutableRawSpan, pc: UInt32, state: inout UInt32) -> Int {
        let size = bytes.byteCount
        guard size >= 5 else { return 0 }
        /// Whether an opcode may follow the ones in `mask` (not after two of the last three bytes, or three: 7-Zip's
        /// `kMaskToAllowedStatus`, a bit each).
        @inline(__always) func isAllowed(_ mask: UInt32) -> Bool { 0b0001_0111 &>> mask & 1 != 0 }
        /// How many bytes back the earliest of them is (7-Zip's `kMaskToBitNumber`): the bits `mask` takes.
        @inline(__always) func bitNumber(_ mask: UInt32) -> Int { UInt32.bitWidth &- mask.leadingZeroBitCount }
        @inline(__always) func isMSByte(_ byte: UInt32) -> Bool { byte == 0 || byte == 0xFF }
        let ip = pc &+ 5
        var position = 0
        var previous = -1
        var mask = state & 7
        let limit = size - 4
        while true {
            position = X86Calls.next(in: bytes.bytes, from: position, limit: limit)
            if position >= limit { break }
            let distance = position - previous
            if distance > 3 {
                mask = 0
            } else {
                mask = (mask << UInt32(distance - 1)) & 7
                if mask != 0 {
                    let check = byte(bytes, position + 4 - bitNumber(mask))
                    if !isAllowed(mask) || isMSByte(check) {
                        previous = position
                        mask = ((mask << 1) & 7) | 1
                        position += 1
                        continue
                    }
                }
            }
            previous = position
            if isMSByte(byte(bytes, position + 4)) {
                var source = le32(bytes, position + 1)
                var destination: UInt32
                while true {
                    destination = source &- (ip &+ UInt32(truncatingIfNeeded: position))
                    if mask == 0 { break }
                    let index = UInt32(bitNumber(mask) * 8)
                    let check = (destination >> (24 - index)) & 0xFF
                    if !isMSByte(check) { break }
                    source = destination ^ ((1 << (32 - index)) &- 1)
                }
                let top: UInt32 = (destination >> 24) & 1 == 0 ? 0 : 0xFF
                storeLE32(&bytes, position + 1, (destination & 0x00FF_FFFF) | top << 24)
                position += 5
            } else {
                mask = ((mask << 1) & 7) | 1
                position += 1
            }
        }
        let distance = position - previous
        state = distance > 3 ? 0 : (mask << UInt32(distance - 1)) & 7
        return position
    }

    // MARK: ARM, ARM Thumb, ARM64

    /// BL instructions (`EB` in the top byte, 24-bit word offsets relative to pc + 8).
    static func arm(_ bytes: inout MutableRawSpan, pc: UInt32) -> Int {
        let size = bytes.byteCount & ~3
        var position = 0
        while position < size {
            if byte(bytes, position + 3) == 0xEB {
                let value = le32(bytes, position)
                let converted = (value &- ((pc &+ UInt32(truncatingIfNeeded: position) &+ 8) >> 2)) & 0x00FF_FFFF
                storeLE32(&bytes, position, converted | 0xEB00_0000)
            }
            position += 4
        }
        return size
    }

    /// Thumb's BL pairs (`F000 F800` halves, 22-bit halfword offsets relative to pc + 4).
    static func armThumb(_ bytes: inout MutableRawSpan, pc: UInt32) -> Int {
        let size = bytes.byteCount & ~1
        guard size >= 4 else { return 0 }
        var position = 0
        while position <= size - 4 {
            if byte(bytes, position + 1) & 0xF8 == 0xF0, byte(bytes, position + 3) & 0xF8 == 0xF8 {
                var source = (byte(bytes, position + 1) & 7) << 19 | byte(bytes, position) << 11
                source |= (byte(bytes, position + 3) & 7) << 8 | byte(bytes, position + 2)
                source <<= 1
                let destination = (source &- (pc &+ UInt32(truncatingIfNeeded: position) &+ 4)) >> 1
                storeByte(&bytes, position + 1, 0xF0 | ((destination >> 19) & 7))
                storeByte(&bytes, position, destination >> 11)
                storeByte(&bytes, position + 3, 0xF8 | ((destination >> 8) & 7))
                storeByte(&bytes, position + 2, destination)
                position += 2
            }
            position += 2
        }
        return position
    }

    /// ARM64's BL (26-bit word offsets) and ADRP (21-bit page offsets, converted only within ±1 GiB as 7-Zip does).
    static func arm64(_ bytes: inout MutableRawSpan, pc: UInt32) -> Int {
        let size = bytes.byteCount & ~3
        let flag: UInt32 = 1 << 20
        let mask: UInt32 = (1 << 24) &- (flag << 1)
        var position = 0
        while position < size {
            var value = le32(bytes, position)
            let address = pc &+ UInt32(truncatingIfNeeded: position)
            if (value &- 0x9400_0000) & 0xFC00_0000 == 0 {
                value = ((value &- (address >> 2)) & 0x03FF_FFFF) | 0x9400_0000
                storeLE32(&bytes, position, value)
            } else {
                value &-= 0x9000_0000
                if value & 0x9F00_0000 == 0 {
                    value &+= flag
                    if value & mask == 0 {
                        var z = (value & 0xFFFF_FFE0) | (value >> 26)
                        z &-= (address >> (12 - 3)) & ~UInt32(7)
                        var converted = (value & 0x1F) | 0x9000_0000
                        converted |= z << 26
                        converted |= 0x00FF_FFE0 & ((z & ((flag << 1) &- 1)) &- flag)
                        storeLE32(&bytes, position, converted)
                    }
                }
            }
            position += 4
        }
        return size
    }

    // MARK: PowerPC, SPARC, IA-64

    /// PowerPC's `bl` (big-endian, opcode 18 with AA = 0 and LK = 1).
    static func ppc(_ bytes: inout MutableRawSpan, pc: UInt32) -> Int {
        let size = bytes.byteCount & ~3
        var position = 0
        while position < size {
            if byte(bytes, position) >> 2 == 0x12, byte(bytes, position + 3) & 3 == 1 {
                let source = (byte(bytes, position) & 3) << 24 | byte(bytes, position + 1) << 16 | byte(bytes, position + 2) << 8
                    | (byte(bytes, position + 3) & ~UInt32(3))
                let destination = source &- (pc &+ UInt32(truncatingIfNeeded: position))
                storeByte(&bytes, position, 0x48 | ((destination >> 24) & 3))
                storeByte(&bytes, position + 1, destination >> 16)
                storeByte(&bytes, position + 2, destination >> 8)
                storeByte(&bytes, position + 3, (byte(bytes, position + 3) & 3) | (destination & 0xFF))
            }
            position += 4
        }
        return size
    }

    /// SPARC's `call` (big-endian, 30-bit word displacements, converted when they fit 22 bits).
    static func sparc(_ bytes: inout MutableRawSpan, pc: UInt32) -> Int {
        let size = bytes.byteCount
        guard size >= 4 else { return 0 }
        var position = 0
        while position <= size - 4 {
            let first = byte(bytes, position), second = byte(bytes, position + 1)
            if (first == 0x40 && second & 0xC0 == 0) || (first == 0x7F && second & 0xC0 == 0xC0) {
                var source = first << 24 | second << 16 | byte(bytes, position + 2) << 8 | byte(bytes, position + 3)
                source <<= 2
                var destination = (source &- (pc &+ UInt32(truncatingIfNeeded: position))) >> 2
                destination = (((0 &- ((destination >> 22) & 1)) << 22) & 0x3FFF_FFFF) | (destination & 0x3F_FFFF) | 0x4000_0000
                storeBE32(&bytes, position, destination)
            }
            position += 4
        }
        return position
    }

    /// IA-64's branch slots in each 16-byte bundle (by the bundle's template).
    static func ia64(_ bytes: inout MutableRawSpan, pc: UInt32) -> Int {
        let size = bytes.byteCount
        guard size >= 16 else { return 0 }
        let branchTable: [UInt32] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 6, 6, 0, 0, 7, 7, 4, 4, 0, 0, 4, 4, 0, 0]
        var position = 0
        while position <= size - 16 {
            let mask = branchTable[Int(byte(bytes, position) & 0x1F)]
            var bitPosition = 5
            for slot in 0..<3 {
                defer { bitPosition += 41 }
                guard (mask >> UInt32(slot)) & 1 != 0 else { continue }
                let bytePosition = bitPosition >> 3
                let bitRest = UInt64(bitPosition & 7)
                var instruction: UInt64 = 0
                for index in 0..<6 {
                    instruction |= UInt64(byte(bytes, position + index + bytePosition)) << UInt64(8 * index)
                }
                var normalized = instruction >> bitRest
                guard (normalized >> 37) & 0xF == 0x5, (normalized >> 9) & 0x7 == 0 else { continue }
                var source = UInt32((normalized >> 13) & 0xF_FFFF)
                source |= (UInt32(truncatingIfNeeded: normalized >> 36) & 1) << 20
                source <<= 4
                let destination = (source &- (pc &+ UInt32(truncatingIfNeeded: position))) >> 4
                normalized &= ~(UInt64(0x8F_FFFF) << 13)
                normalized |= UInt64(destination & 0xF_FFFF) << 13
                normalized |= UInt64(destination & 0x10_0000) << (36 - 20)
                instruction &= (1 << bitRest) &- 1
                instruction |= normalized << bitRest
                for index in 0..<6 {
                    storeByte(&bytes, position + index + bytePosition, UInt32(truncatingIfNeeded: instruction >> UInt64(8 * index)))
                }
            }
            position += 16
        }
        return position
    }

    // MARK: RISC-V

    /// RISC-V's JAL and AUIPC pairs, 7-Zip's `z7_BranchConv_RISCV_Dec`.
    static func riscv(_ bytes: inout MutableRawSpan, pc: UInt32) -> Int {
        var size = bytes.byteCount & ~1
        guard size > 6 else { return 0 }
        size -= 6
        let limit = size
        var position = 0
        @inline(__always) func address(_ position: Int) -> UInt32 { pc &+ UInt32(truncatingIfNeeded: position) }
        while true {
            var a: UInt32
            // The scan: the next halfword that can start a JAL or an AUIPC.
            while true {
                if position >= limit { return position }
                a = (le16(bytes, position) ^ 0x10) &+ 1
                if a & 0x77 == 0 { break }
                a = (le16(bytes, position + 2) ^ 0x10) &+ 1
                position += 4
                if a & 0x77 == 0 {
                    position -= 2
                    if position >= limit { return position }
                    break
                }
            }
            if a & 8 == 0 {
                // JAL.
                a &-= 0x100 - 0x7F
                if a & 0xD80 != 0 {
                    position += 2
                    continue
                }
                let old = (a &+ (0xEF - 0x7F)) & 0xFFF
                var v = byte(bytes, position + 3) << 1 | byte(bytes, position + 2) << 9 | ((a & 0xF000) << 5)
                v &-= address(position)
                a = old | (v << 11 & (1 << 31)) | (v << 20 & (0x3FF << 21)) | (v << 9 & (1 << 20)) | (v & (0xFF << 12))
                storeLE32(&bytes, position, a)
                position += 4
                continue
            }
            // AUIPC.
            var v = a
            a = le32(bytes, position)
            if v & 0xE80 == 0 {
                // x0 or x2: the pair was stored swapped by the encoder.
                let r = a >> 27
                if ((v &- ((3 << 12) | (2 << 7) | 8)) << 18) < (r & 0x1D) {
                    var b = UInt32(bigEndian: bytes.load(fromByteOffset: position + 4, as: UInt32.self))
                    v = a >> 12
                    b &-= address(position)
                    a = (r << 7) &+ 0x17
                    a &+= (b &+ 0x800) & 0xFFFF_F000
                    v |= b << 20
                    storeLE32(&bytes, position, a)
                    storeLE32(&bytes, position + 4, v)
                    position += 8
                } else {
                    position += 4
                }
            } else {
                let b = le32(bytes, position + 4)
                if (((b &- 3) ^ (v << 8)) & (0xF8000 + 3)) != 0 {
                    position += 6
                } else {
                    v = (a & 0xFFFF_F000) | (b >> 20)
                    a = (b << 12) | (0x17 + (2 << 7))
                    storeLE32(&bytes, position, a)
                    storeLE32(&bytes, position + 4, v)
                    position += 8
                }
            }
        }
    }

    // MARK: Delta and swaps

    /// Each byte plus the one `distance` before it (the stream's earlier bytes from `history`).
    static func delta(_ bytes: inout MutableRawSpan, distance: Int, history: inout [UInt8]) -> Int {
        let size = bytes.byteCount
        guard size > 0 else { return 0 }
        // `history` holds the last `distance` decoded bytes, oldest first, at 0..<distance.
        for index in 0..<min(distance, size) {
            let value = bytes.load(fromByteOffset: index, as: UInt8.self) &+ history[index]
            bytes.storeBytes(of: value, toByteOffset: index, as: UInt8.self)
        }
        if size > distance {
            for index in distance..<size {
                let value = bytes.load(fromByteOffset: index, as: UInt8.self) &+ bytes.load(fromByteOffset: index - distance, as: UInt8.self)
                bytes.storeBytes(of: value, toByteOffset: index, as: UInt8.self)
            }
        }
        // The new history: the last `distance` bytes of the stream so far.
        if size >= distance {
            for index in 0..<distance {
                history[index] = bytes.load(fromByteOffset: size - distance + index, as: UInt8.self)
            }
        } else {
            for index in 0..<(distance - size) {
                history[index] = history[index + size]
            }
            for index in 0..<size {
                history[distance - size + index] = bytes.load(fromByteOffset: index, as: UInt8.self)
            }
        }
        return size
    }

    /// Each 2- or 4-byte group reversed.
    static func swap(_ bytes: inout MutableRawSpan, width: Int) -> Int {
        let size = bytes.byteCount & ~(width - 1)
        var position = 0
        while position < size {
            if width == 2 {
                let value = bytes.load(fromByteOffset: position, as: UInt16.self)
                bytes.storeBytes(of: value.byteSwapped, toByteOffset: position, as: UInt16.self)
            } else {
                let value = bytes.load(fromByteOffset: position, as: UInt32.self)
                bytes.storeBytes(of: value.byteSwapped, toByteOffset: position, as: UInt32.self)
            }
            position += width
        }
        return size
    }
}
