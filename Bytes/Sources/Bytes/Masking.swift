// A repeating 4-byte key over any number of bytes: WebSocket's masking (RFC 6455 §5.3), and what else is hidden that way.

public extension MutableRawSpan {
    /// XORs every byte with a 4-byte key that repeats, in place: masks a WebSocket frame's payload, or unmasks it, which is the same.
    ///
    /// ```swift
    /// payload.xor(repeating: key, from: offset)     // the next piece of a payload of which `offset` bytes are done
    /// ```
    ///
    /// 64 bytes a step, and what's left without a loop over bytes.
    ///
    /// - Parameters:
    ///   - key: The key's bytes, the first one lowest: as a little-endian integer read from where they are.
    ///   - offset: How many bytes of the key's repetition come before these. Only its last two bits matter.
    @inlinable @inline(__always)
    mutating func xor(repeating key: UInt32, from offset: Int = 0) {
        let count = byteCount
        let key = RepeatingKey.rotated(key, from: offset)
        // Unsafe: raw pointers. Safe: the kernel reads and writes the span's `count` bytes, from and to the same places.
        withUnsafeMutableBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            unsafe RepeatingKey.xor(from: UnsafeRawPointer(start), to: start, count: count, key: key)
        }
    }

    /// ``Swift/MutableRawSpan/xor(repeating:from:)``, and whether every byte is ASCII after it: text unmasked and found valid UTF-8 in one pass, in the usual case.
    ///
    /// - Returns: Whether all bytes are below 0x80 now.
    @inlinable @inline(__always)
    mutating func xorFindingASCII(repeating key: UInt32, from offset: Int = 0) -> Bool {
        let count = byteCount
        let key = RepeatingKey.rotated(key, from: offset)
        // Unsafe and safe as above.
        return withUnsafeMutableBytes { bytes in
            guard let start = bytes.baseAddress else { return true }
            return unsafe RepeatingKey.xorFindingASCII(at: start, count: count, key: key)
        }
    }

    /// Copies `source` to the start of this span, XORing every byte with a 4-byte key that repeats: one pass where a copy and
    /// ``Swift/MutableRawSpan/xor(repeating:from:)`` are two.
    ///
    /// - Parameters:
    ///   - source: The bytes. No more than this span has: checked.
    ///   - key: The key's bytes, the first one lowest.
    ///   - offset: How many bytes of the key's repetition come before these.
    @inlinable @inline(__always)
    mutating func update(copying source: RawSpan, xoringRepeating key: UInt32, from offset: Int = 0) {
        let count = source.byteCount
        precondition(count <= byteCount, "more bytes than there's room for")
        let key = RepeatingKey.rotated(key, from: offset)
        // Unsafe: raw pointers. Safe: the kernel reads `source`'s `count` bytes and writes as many here, where there's room for them (checked above). A
        // mutable span is exclusive, so that they don't overlap.
        withUnsafeMutableBytes { bytes in
            source.withUnsafeBytes { source in
                guard let from = source.baseAddress, let to = bytes.baseAddress else { return }
                unsafe RepeatingKey.xor(from: from, to: to, count: count, key: key)
            }
        }
    }
}

public extension OutputRawSpan {
    /// Appends `source`, every byte XORed with a 4-byte key that repeats: a WebSocket client's payload, copied and masked in one pass.
    ///
    /// ```swift
    /// output.append(copying: payload, xoringRepeating: key)
    /// ```
    ///
    /// - Parameters:
    ///   - source: The bytes. The output must have room for them: checked, as for every append.
    ///   - key: The key's bytes, the first one lowest: as a little-endian integer read from where they are.
    ///   - offset: How many bytes of the key's repetition come before these. Only its last two bits matter.
    @inlinable @inline(__always)
    mutating func append(copying source: RawSpan, xoringRepeating key: UInt32, from offset: Int = 0) {
        let count = source.byteCount
        precondition(count <= freeCapacity, "more bytes than there's room for")
        let key = RepeatingKey.rotated(key, from: offset)
        // Unsafe: raw pointers, and the count of bytes initialized. Safe: the kernel reads `source`'s `count` bytes and writes all of as many after the
        // output's, where there's room for them (checked above) and nothing else is.
        unsafe withUnsafeMutableBytes { bytes, initialized in
            source.withUnsafeBytes { source in
                guard let from = source.baseAddress, let to = bytes.baseAddress else { return }
                unsafe RepeatingKey.xor(from: from, to: to + initialized, count: count, key: key)
            }
            initialized &+= count
        }
    }
}

public extension ByteBuffer {
    /// Appends a frame: a short header, and its payload, XORed with a 4-byte key that repeats. One check of the room for both, and room is made if there's too little,
    /// as much again as the buffer had at least: a queue of many small frames.
    ///
    /// ```swift
    /// output.append(header: bits, byteCount: 6, copying: payload, xoringRepeating: key)
    /// ```
    ///
    /// - Parameters:
    ///   - header: The header's bytes, the first one lowest.
    ///   - headerByteCount: How many they are: at most 16, checked.
    ///   - payload: What follows it.
    ///   - key: The key's bytes, the first one lowest.
    @inlinable @inline(__always)
    mutating func append(header: UInt128, byteCount headerByteCount: Int, copying payload: RawSpan, xoringRepeating key: UInt32) {
        let count = payload.byteCount
        // Unsafe and safe: see `_appendHeader`.
        guard let place = unsafe _appendHeader(header, byteCount: headerByteCount, payloadByteCount: count) else { return }
        payload.withUnsafeBytes { payload in
            unsafe RepeatingKey.xor(from: payload.baseAddress.unsafelyUnwrapped, to: place, count: count, key: key)
        }
    }

    /// The same without a key: the payload as it is.
    @inlinable @inline(__always)
    mutating func append(header: UInt128, byteCount headerByteCount: Int, copying payload: RawSpan) {
        let count = payload.byteCount
        // Unsafe and safe: see `_appendHeader`.
        guard let place = unsafe _appendHeader(header, byteCount: headerByteCount, payloadByteCount: count) else { return }
        payload.withUnsafeBytes { payload in
            let from = unsafe payload.baseAddress.unsafelyUnwrapped
            if count > 128 {
                unsafe place.copyMemory(from: from, byteCount: count)
            } else {
                unsafe RepeatingKey.xor(from: from, to: place, count: count, key: 0)
            }
        }
    }

    /// A header, and room after it that counts as filled: whoever calls this fills it.
    ///
    /// - Returns: Where the payload goes, `nil` for none.
    @unsafe @inlinable @inline(__always)
    internal mutating func _appendHeader(_ header: UInt128, byteCount headerByteCount: Int, payloadByteCount count: Int) -> UnsafeMutableRawPointer? {
        precondition(headerByteCount >= 0 && headerByteCount <= 16, "a header of more than 16 bytes")
        if freeCapacity &- 16 < count { _makeRoomForFrame(16 &+ count) }
        // Unsafe: raw pointers into the free space. Safe: it has 16 bytes and `count` more (made just now, if it didn't): the header is stored as 16, and the payload over
        // what of them isn't its own. The payload can't be of this buffer, which is held `inout`.
        let end = unsafe _storage.baseAddress.unsafelyUnwrapped + _end
        unsafe end.storeBytes(of: header.littleEndian, as: UInt128.self)
        _end &+= headerByteCount &+ count
        return count == 0 ? nil : unsafe end + headerByteCount
    }

    /// Moves the unread bytes only if at least as many were taken out since: a long queue that drains and fills a little at a time would move all of them for each frame.
    @usableFromInline @inline(never)
    internal mutating func _makeRoomForFrame(_ byteCount: Int) {
        if availableCapacity >= byteCount, _start >= unreadByteCount {
            compact()
        } else {
            reserveCapacity(Swift.max(capacity &* 2, unreadByteCount &+ byteCount))
        }
    }
}

/// The kernel of the functions above. From one place to another or in place: every part of the source is loaded before a store could reach it.
@usableFromInline
enum RepeatingKey {
    /// The key as it stands `offset` bytes into its repetition.
    @inlinable @inline(__always)
    static func rotated(_ key: UInt32, from offset: Int) -> UInt32 {
        let bits = UInt32(truncatingIfNeeded: offset &<< 3) & 31
        // (Two shifts, which are one `ror`.)
        return key.littleEndian &>> bits | key.littleEndian &<< (32 &- bits & 31)
    }

    /// - Precondition: `count` bytes at `source` and at `destination`, which are the same or don't overlap; `key` starts at the first of them.
    @unsafe @inlinable @inline(__always)
    static func xor(from source: UnsafeRawPointer, to destination: UnsafeMutableRawPointer, count: Int, key: UInt32) {
        // Unsafe, all of it: loads and stores. Safe: each ends within `count`, by the test before it. The bytes at the end are loaded before anything is
        // stored, and stored last: where they overlap those before them, both have the same result.
        if count > 128 {
            return unsafe xorLong(from: source, to: destination, count: count, key: key)
        }
        let endKey = rotated(key, from: count)
        if count >= 16 {
            // Up to 128 bytes: one, two, or four vectors from each end, which meet or overlap.
            typealias Block = SIMD4<UInt32>
            let keys = Block(repeating: key), endKeys = Block(repeating: endKey)
            let start0 = unsafe source.loadUnaligned(as: Block.self) ^ keys
            let end0 = unsafe source.loadUnaligned(fromByteOffset: count &- 16, as: Block.self) ^ endKeys
            if count > 32 {
                let start1 = unsafe source.loadUnaligned(fromByteOffset: 16, as: Block.self) ^ keys
                let end1 = unsafe source.loadUnaligned(fromByteOffset: count &- 32, as: Block.self) ^ endKeys
                if count > 64 {
                    let start2 = unsafe source.loadUnaligned(fromByteOffset: 32, as: Block.self) ^ keys
                    let start3 = unsafe source.loadUnaligned(fromByteOffset: 48, as: Block.self) ^ keys
                    let end2 = unsafe source.loadUnaligned(fromByteOffset: count &- 48, as: Block.self) ^ endKeys
                    let end3 = unsafe source.loadUnaligned(fromByteOffset: count &- 64, as: Block.self) ^ endKeys
                    unsafe destination.storeBytes(of: start2, toByteOffset: 32, as: Block.self)
                    unsafe destination.storeBytes(of: start3, toByteOffset: 48, as: Block.self)
                    unsafe destination.storeBytes(of: end3, toByteOffset: count &- 64, as: Block.self)
                    unsafe destination.storeBytes(of: end2, toByteOffset: count &- 48, as: Block.self)
                }
                unsafe destination.storeBytes(of: start1, toByteOffset: 16, as: Block.self)
                unsafe destination.storeBytes(of: end1, toByteOffset: count &- 32, as: Block.self)
            }
            unsafe destination.storeBytes(of: start0, as: Block.self)
            unsafe destination.storeBytes(of: end0, toByteOffset: count &- 16, as: Block.self)
        } else if count >= 8 {
            let start = unsafe source.loadUnaligned(as: UInt64.self) ^ (UInt64(key) << 32 | UInt64(key))
            let end = unsafe source.loadUnaligned(fromByteOffset: count &- 8, as: UInt64.self) ^ (UInt64(endKey) << 32 | UInt64(endKey))
            unsafe destination.storeBytes(of: start, as: UInt64.self)
            unsafe destination.storeBytes(of: end, toByteOffset: count &- 8, as: UInt64.self)
        } else if count >= 4 {
            let start = unsafe source.loadUnaligned(as: UInt32.self) ^ key
            let end = unsafe source.loadUnaligned(fromByteOffset: count &- 4, as: UInt32.self) ^ endKey
            unsafe destination.storeBytes(of: start, as: UInt32.self)
            unsafe destination.storeBytes(of: end, toByteOffset: count &- 4, as: UInt32.self)
        } else if count > 0 {
            // The first, the middle, and the last of one to three bytes.
            let middle = count &>> 1
            let first = unsafe source.load(as: UInt8.self) ^ UInt8(truncatingIfNeeded: key)
            let second = unsafe source.load(fromByteOffset: middle, as: UInt8.self) ^ UInt8(truncatingIfNeeded: key &>> UInt32(truncatingIfNeeded: middle &<< 3))
            let last = unsafe source.load(fromByteOffset: count &- 1, as: UInt8.self) ^ UInt8(truncatingIfNeeded: key &>> UInt32(truncatingIfNeeded: (count &- 1) &<< 3))
            unsafe destination.storeBytes(of: first, as: UInt8.self)
            unsafe destination.storeBytes(of: second, toByteOffset: middle, as: UInt8.self)
            unsafe destination.storeBytes(of: last, toByteOffset: count &- 1, as: UInt8.self)
        }
    }

    /// The same for more than 64 bytes.
    @unsafe @usableFromInline @inline(never)
    static func xorLong(from source: UnsafeRawPointer, to destination: UnsafeMutableRawPointer, count: Int, key: UInt32) {
        _ = unsafe xorBlocks(from: source, to: destination, count: count, key: key, findsASCII: false)
    }

    /// The same in place, and whether all of the result is ASCII.
    @unsafe @inlinable @inline(__always)
    static func xorFindingASCII(at start: UnsafeMutableRawPointer, count: Int, key: UInt32) -> Bool {
        // Unsafe and safe as above.
        if count > 64 { return unsafe xorLongFindingASCII(at: start, count: count, key: key) }
        unsafe xor(from: UnsafeRawPointer(start), to: start, count: count, key: key)
        return unsafe !RawSpan(_unsafeStart: UnsafeRawPointer(start), byteCount: count).containsByte(where: { $0.nonASCII })
    }

    @unsafe @usableFromInline @inline(never)
    static func xorLongFindingASCII(at start: UnsafeMutableRawPointer, count: Int, key: UInt32) -> Bool {
        unsafe xorBlocks(from: UnsafeRawPointer(start), to: start, count: count, key: key, findsASCII: true)
    }

    /// More than 64 bytes: 256 a step, then 64, then the last 64, whatever was done of them. Many are stored where vectors belong, which the first 16 bytes make up for: WebSocket's
    /// payloads begin anywhere, and a store across two lines costs two.
    @unsafe @inline(__always)
    private static func xorBlocks(from source: UnsafeRawPointer, to destination: UnsafeMutableRawPointer, count: Int, key: UInt32, findsASCII: Bool) -> Bool {
        typealias Block = SIMD4<UInt32>
        let lead = count >= 2048 ? -Int(bitPattern: destination) & 15 : 0
        let keys = Block(repeating: rotated(key, from: lead))
        // Unsafe and safe as above: the first 16 bytes too are loaded before anything is stored, and stored after what overlaps them.
        let start = unsafe source.loadUnaligned(as: Block.self) ^ Block(repeating: key)
        // Four accumulators, so that they aren't a chain.
        var seen0 = start, seen1 = Block.zero, seen2 = Block.zero, seen3 = Block.zero

        @inline(__always)
        func step(_ from: UnsafeRawPointer, _ to: UnsafeMutableRawPointer, _ offset: Int) {
            let block0 = unsafe from.loadUnaligned(fromByteOffset: offset, as: Block.self) ^ keys
            let block1 = unsafe from.loadUnaligned(fromByteOffset: offset &+ 16, as: Block.self) ^ keys
            let block2 = unsafe from.loadUnaligned(fromByteOffset: offset &+ 32, as: Block.self) ^ keys
            let block3 = unsafe from.loadUnaligned(fromByteOffset: offset &+ 48, as: Block.self) ^ keys
            unsafe to.storeBytes(of: block0, toByteOffset: offset, as: Block.self)
            unsafe to.storeBytes(of: block1, toByteOffset: offset &+ 16, as: Block.self)
            unsafe to.storeBytes(of: block2, toByteOffset: offset &+ 32, as: Block.self)
            unsafe to.storeBytes(of: block3, toByteOffset: offset &+ 48, as: Block.self)
            if findsASCII {
                seen0 |= block0
                seen1 |= block1
                seen2 |= block2
                seen3 |= block3
            }
        }

        // (Pointers that move, where an offset would be added to both for each pair.)
        var from = unsafe source + lead, to = unsafe destination + lead
        var left = count &- lead
        while left >= 256 &+ 64 {
            unsafe step(from, to, 0)
            unsafe step(from, to, 64)
            unsafe step(from, to, 128)
            unsafe step(from, to, 192)
            unsafe from += 256
            unsafe to += 256
            left &-= 256
        }
        // The last 64 bytes, which nothing has been stored over yet. (Loaded first of all, from far ahead, they cost more.)
        let endKeys = Block(repeating: rotated(key, from: count)), last = count &- 64
        let end0 = unsafe source.loadUnaligned(fromByteOffset: last, as: Block.self) ^ endKeys
        let end1 = unsafe source.loadUnaligned(fromByteOffset: last &+ 16, as: Block.self) ^ endKeys
        let end2 = unsafe source.loadUnaligned(fromByteOffset: last &+ 32, as: Block.self) ^ endKeys
        let end3 = unsafe source.loadUnaligned(fromByteOffset: last &+ 48, as: Block.self) ^ endKeys
        if findsASCII { seen0 |= (end0 | end1) | (end2 | end3) }
        while left > 64 {
            unsafe step(from, to, 0)
            unsafe from += 64
            unsafe to += 64
            left &-= 64
        }
        unsafe destination.storeBytes(of: start, as: Block.self)
        unsafe destination.storeBytes(of: end0, toByteOffset: last, as: Block.self)
        unsafe destination.storeBytes(of: end1, toByteOffset: last &+ 16, as: Block.self)
        unsafe destination.storeBytes(of: end2, toByteOffset: last &+ 32, as: Block.self)
        unsafe destination.storeBytes(of: end3, toByteOffset: last &+ 48, as: Block.self)
        return !findsASCII || !ByteLanes(bitCast((seen0 | seen1) | (seen2 | seen3), to: SIMD16<UInt8>.self)).nonASCII.any
    }
}
