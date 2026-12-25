internal import Bytes
internal import BytesCompression

/// The BCJ2 coder: x86 code whose call (E8) and jump (E9, 0F 8x) targets were moved to streams of their own, absolute
/// and big-endian, with a range-coded bit per candidate saying whether it was moved (7-Zip's `Bcj2Dec_Decode`).
///
/// Four inputs: the main stream (the code with targets taken out), the calls' targets, the jumps' targets, and the
/// range coder's bits. The output interleaves them back, each moved target made relative to the byte after it again.
package final class BCJ2Stream: ByteStream {
    package let main = StreamInput()
    package let calls = StreamInput()
    package let jumps = StreamInput()
    package let rangeCoder = StreamInput()

    /// The bit models: index 0 for 0F 8x, 1 for E9, 2 + the previous byte for E8. In memory of their own, written
    /// through a pointer (an array here checked its uniqueness at every bit).
    private let storage = RawStorage(byteCount: (2 + 256) * 2, alignment: RawStorage.small)

    /// Bit model `index` (0–257).
    @inline(__always)
    private func probability(_ index: Int) -> UInt16 {
        assert(index >= 0 && index < 2 + 256, "BCJ2 model index out of range")
        // Unsafe: a load from `storage`. Safe: `index` is 0, 1, or 2 + a byte, within its 258 `UInt16`s (aligned for
        // them), which live as long as the stream.
        return unsafe storage.base.load(fromByteOffset: index &* 2, as: UInt16.self)
    }

    @inline(__always)
    private func setProbability(_ index: Int, _ value: UInt16) {
        assert(index >= 0 && index < 2 + 256, "BCJ2 model index out of range")
        // Unsafe and safe as `probability(_:)`'s load.
        unsafe storage.base.storeBytes(of: value, toByteOffset: index &* 2, as: UInt16.self)
    }

    private var range: UInt32 = 0
    private var code: UInt32 = 0
    private var started = false
    /// The byte before the next one (a marker's context).
    private var previous: UInt8 = 0
    /// The output's position, for making targets relative.
    private var position: UInt32 = 0
    /// A target's bytes not yet handed on (it was converted into a full output).
    private var pending: UInt32 = 0
    private var pendingCount = 0
    /// A marker was copied out and its bit isn't decoded yet.
    private var markerPending: UInt8?
    private var remaining = 0

    package init() {}

    package func reset(size: Int) {
        for index in 0..<(2 + 256) {
            setProbability(index, 1 << 10)
        }
        range = 0
        code = 0
        started = false
        previous = 0
        position = 0
        pendingCount = 0
        markerPending = nil
        remaining = size
    }

    /// The range coder's next byte.
    private func rangeByte() throws(SevenZipError) -> UInt8 {
        if rangeCoder.availableCount == 0 {
            _ = try rangeCoder.fill()
            guard rangeCoder.availableCount > 0 else { throw .decoding(.insufficientData, "") }
        }
        return try rangeCoder.consume { span throws(SevenZipError) -> (consumed: Int, result: UInt8) in
            (1, span.byte(at: 0))
        }
    }

    /// A 32-bit big-endian target from the calls' or jumps' stream.
    private func target(_ input: StreamInput) throws(SevenZipError) -> UInt32 {
        while input.availableCount < 4 {
            guard try input.fill() else { throw .decoding(.insufficientData, "") }
        }
        return try input.consume { span throws(SevenZipError) -> (consumed: Int, result: UInt32) in
            (4, UInt32(bigEndian: span.load(fromByteOffset: 0, as: UInt32.self)))
        }
    }

    /// Decodes the bit for a marker with model `index`.
    private func decodeBit(_ index: Int) throws(SevenZipError) -> Bool {
        if range < 1 << 24 {
            range <<= 8
            code = try code << 8 | UInt32(rangeByte())
        }
        let probability = UInt32(probability(index))
        let bound = (range >> 11) &* probability
        if code < bound {
            range = bound
            setProbability(index, UInt16(probability + ((2048 - probability) >> 5)))
            return false
        }
        range &-= bound
        code &-= bound
        setProbability(index, UInt16(probability - (probability >> 5)))
        return true
    }

    package func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0 else { return false }
        guard output.freeCapacity > 0 else { return true }
        if !started {
            // Five bytes: a zero, then the code.
            guard try rangeByte() == 0 else { throw .decoding(.invalidValue, "") }
            for _ in 0..<4 {
                code = try code << 8 | UInt32(rangeByte())
            }
            guard code != 0xFFFF_FFFF else { throw .decoding(.invalidValue, "") }
            range = 0xFFFF_FFFF
            started = true
        }
        let start = output.byteCount
        while output.freeCapacity > 0, remaining > 0 {
            if pendingCount > 0 {
                output.append(UInt8(truncatingIfNeeded: pending))
                pending >>= 8
                pendingCount -= 1
                remaining -= 1
                continue
            }
            if let marker = markerPending {
                markerPending = nil
                let index = marker == 0xE8 ? 2 + Int(previous) : (marker == 0xE9 ? 1 : 0)
                if try decodeBit(index) {
                    let source = try target(marker == 0xE8 ? calls : jumps)
                    let destination = source &- (position &+ 4)
                    position &+= 4
                    pending = destination
                    pendingCount = 4
                    previous = UInt8(truncatingIfNeeded: destination >> 24)
                } else {
                    previous = marker
                }
                continue
            }
            // Copy from the main stream up to the next marker (included).
            if main.availableCount == 0 {
                guard try main.fill() else { throw .decoding(.insufficientData, "") }
            }
            let limit = min(output.freeCapacity, remaining)
            let before = previous
            let (copied, last, marker) = try main.consume { span throws(SevenZipError) -> (consumed: Int, result: (Int, UInt8, UInt8?)) in
                let code = span.extracting(0..<min(span.byteCount, limit))
                let run = X86Calls.nextBranch(in: code, after: before)
                // The byte before the marker, or the last one without a marker.
                let last = run > 0 ? code.byte(at: run - 1) : before
                let marker = run < code.byteCount ? code.byte(at: run) : nil
                let count = marker == nil ? run : run + 1
                output.append(copying: code.extracting(0..<count))
                return (count, (count, last, marker))
            }
            position &+= UInt32(truncatingIfNeeded: copied)
            remaining -= copied
            previous = last
            if let marker, remaining > 0 {
                // The marker's context is the byte before it (`previous`); its bit decides what follows.
                markerPending = marker
            } else if marker != nil {
                previous = marker!
            }
        }
        return output.byteCount > start
    }
}
