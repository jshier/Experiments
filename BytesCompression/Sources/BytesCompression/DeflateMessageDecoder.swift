public import Bytes

/// A DEFLATE decoder for messages: what WebSocket's permessage-deflate (RFC 7692) receives. Each message is raw DEFLATE
/// blocks, decoded as if `00 00 FF FF` followed them (RFC 7692, 7.2.2).
///
/// ```swift
/// var decoder = DeflateMessageDecoder(windowBits: 15, keepsHistory: true, maximumMessageByteCount: 16 << 20)
/// // A message's bytes in any pieces, `.finish` with the last:
/// let progress = try decoder.decompress(bytes, into: &output, flush: isLast ? .finish : .none)
/// // `.needsOutput`: call again with the bytes from `progress.consumed` on, and more room.
/// // `.needsInput`: all bytes used; the message goes on. `.finished`: the message is whole.
/// ```
///
/// Output goes straight into the caller's room. All input is used unless the room is full: bytes that end within a code or
/// a block's header are kept here, so a message can be cut anywhere, and no byte need be shown twice.
///
/// Blocks marked final may appear anywhere in a message (7.2.3.4): the next one starts at the next byte, and the history
/// goes on, past the message's end too. A message that lacks the empty block's `00` at its end (some senders leave it out
/// after a final block, or send nothing at all for an empty message) is accepted.
///
/// ## Memory
///
/// The history, 2^`windowBits` bytes, is allocated when it's first needed: with ``keepsHistory``, or for a message that
/// takes more than one call. A block with codes of its own needs tables: 9 KB, allocated with the first such
/// block, or 20 KB from the first large one on. In all that's 52 KB at most. ``releaseMemory()`` gives back what a quiet
/// connection doesn't need.
///
/// After an error the decoder refuses everything until ``reset()``: RFC 7692 has the connection fail then.
@safe
public struct DeflateMessageDecoder: ~Copyable, @unchecked Sendable {
    // Unchecked: the buffers are owned, and only written with exclusive access.

    /// Whether messages' matches may reach into the messages before them.
    public let keepsHistory: Bool
    /// The most bytes a message may decompress to. One that has more throws ``BytesError/limitExceeded`` once it has filled
    /// this many, instead of asking for more room.
    public var maximumMessageByteCount: Int

    private var inflater: MessageInflater

    /// Input that ended within a code or a header, and at a message's end the four bytes that weren't sent; then zeros, for
    /// loads.
    private var carry = StagingBuffer(count: Self.carryLimit &+ 4 &+ MessageInflater.padding)
    private var carryCount = 0
    /// Bits already used of the carry's first byte, or if it's empty, of the next input's.
    private var bitOffset = 0
    /// The carry ends with the message's end.
    private var isEndCarried = false
    /// The bytes of the current message so far.
    private var messageByteCount = 0
    /// How often in a row the carry's header wasn't whole, and after many times, how much the carry is to have before it's read again.
    private var headerTryCount = 0
    private var headerByteCount = 0
    private var isInMessage = false
    private var hasFailed = false

    /// The most input the carry takes: more than a dynamic block's header (289 bytes at most).
    static var carryLimit: Int { 380 }
    /// Headers that come in more pieces than this are read again for every so many bytes, not for each: a peer could have them cost a hundred times what
    /// their bytes do.
    static var headerTryLimit: Int { 8 }
    static var headerStep: Int { 16 }
    /// Input up to this long goes through the carry whole.
    static var directByteCount: Int { 64 }

    /// Creates a decoder.
    ///
    /// - Parameters:
    ///   - windowBits: The sender's window as a power of two, 8 through 15: `server_max_window_bits` or
    ///     `client_max_window_bits`, whichever limits the other end. A match reaching further back is invalid.
    ///   - keepsHistory: Whether matches may reach into earlier messages: `false` with `server_no_context_takeover` or
    ///     `client_no_context_takeover`, whichever is about the other end.
    ///   - maximumMessageByteCount: The most bytes a message may decompress to.
    /// - Precondition: `windowBits` is in range, and the maximum isn't negative.
    public init(windowBits: Int = 15, keepsHistory: Bool = true, maximumMessageByteCount: Int = 16 << 20) {
        precondition(windowBits >= 8 && windowBits <= 15, "A DEFLATE window has 8 through 15 bits")
        precondition(maximumMessageByteCount >= 0, "A negative message size")
        self.keepsHistory = keepsHistory
        self.maximumMessageByteCount = maximumMessageByteCount
        inflater = MessageInflater(windowBits: windowBits)
    }

    /// The largest window the sender uses, as a power of two.
    public var windowBits: Int { inflater.windowBits }

    /// The memory it holds now, in bytes, besides its own few words and the fixed codes' tables, which decoders share (but
    /// for one with a smaller window).
    public var allocatedByteCount: Int { inflater.allocatedByteCount &+ carry.count }

    /// Prepares for a new connection's first message: forgets the history, any unfinished message, and an error. Keeps the
    /// memory.
    public mutating func reset() {
        endMessage()
        inflater.forgetHistory()
        hasFailed = false
    }

    /// Gives back the memory a quiet connection doesn't need: the tables, and the history if nothing is in it. (What
    /// earlier messages left stays, since the next message may refer to it.)
    ///
    /// - Precondition: No message is unfinished, unless there was an error.
    public mutating func releaseMemory() {
        precondition(!isInMessage || hasFailed, "Releasing a decoder's memory within a message")
        inflater.releaseMemory()
    }

    private mutating func endMessage() {
        carryCount = 0
        bitOffset = 0
        isEndCarried = false
        messageByteCount = 0
        (headerTryCount, headerByteCount) = (0, 0)
        isInMessage = false
        inflater.endMessage()
        if !keepsHistory { inflater.forgetHistory() }
    }

    // MARK: - Decompressing

    /// Decompresses a message, or the next bytes of one, appending to `output`.
    ///
    /// - Parameters:
    ///   - input: The message's next bytes, from the first that the last call didn't use.
    ///   - output: Where to append what they decompress to. Any room will do; it's fastest with 300 bytes more than needed.
    ///   - flush: `.finish` if the message ends with `input`; anything else if more follows.
    /// - Returns: How much was used and appended, and: `.finished` at the message's end; `.needsInput` when all of `input`
    ///   is used and the message goes on; `.needsOutput` when the room is full and there's more: call again with the rest of
    ///   `input` (even if it's empty) and the same `flush`.
    /// - Throws: ``BytesError/insufficientData`` for a message that ends within a block; ``BytesError/invalidValue`` for
    ///   corrupt data; ``BytesError/limitExceeded`` for a message larger than ``maximumMessageByteCount``. After any of
    ///   them, and until ``reset()``, ``BytesError/invalidValue``.
    public mutating func decompress(
        _ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush = .finish
    ) throws(BytesError) -> TransformProgress {
        guard !hasFailed else { throw .invalidValue }
        precondition(!isEndCarried || input.byteCount == 0, "Input after a message's end")
        isInMessage = true
        let allowed = max(maximumMessageByteCount &- messageByteCount, 0)
        let progress: TransformProgress
        do throws(BytesError) {
            progress = try output.withFreeCapacity(byteCount: min(output.freeCapacity, allowed)) { room, written throws(BytesError) in
                let progress = try decompress(input, into: &room, isEnd: flush == .finish)
                guard progress.status != .needsOutput || progress.produced < allowed else { throw .limitExceeded }
                if progress.status != .finished || keepsHistory {
                    inflater.remember(room.bytes.extracting(0..<progress.produced))
                }
                written = progress.produced
                return progress
            }
        } catch {
            hasFailed = true
            throw error
        }
        messageByteCount &+= progress.produced
        if progress.status == .finished { endMessage() }
        return progress
    }

    private mutating func decompress(
        _ input: RawSpan, into room: inout MutableRawSpan, isEnd: Bool
    ) throws(BytesError) -> TransformProgress {
        var used = 0
        var produced = 0
        // A long input is decoded where it lies, up to the last code or header that's whole.
        var isDirect = true
        while true {
            let left = input.byteCount &- used
            if carryCount == 0 && isDirect && left > Self.directByteCount {
                let rest = input.extracting(used...)
                var position = bitOffset
                let stop = try inflater.run(rest, from: &position, to: left &<< 3, isEnd: false, into: &room, at: &produced)
                used &+= position &>> 3
                bitOffset = position & 7
                if stop == .outputFull {
                    return TransformProgress(consumed: used, produced: produced, status: .needsOutput)
                }
                isDirect = false
                continue
            }
            // The rest, or as much as the carry takes, after what's in it.
            let before = carryCount
            // (The end's bytes may have gone past the limit; nothing comes after them.)
            let count = min(left, max(Self.carryLimit &- before, 0))
            let isWhole = count == left
            fillCarry(input.extracting(used..<(used &+ count)), isEnd: isEnd && isWhole)
            used &+= count
            if carryCount < headerByteCount && isWhole && !isEndCarried {
                return TransformProgress(consumed: used, produced: produced, status: .needsInput)
            }
            var position = bitOffset
            let stop = try inflater.run(
                carry.span.bytes, from: &position, to: carryCount &<< 3, isEnd: isEndCarried, into: &room, at: &produced
            )
            if stop == .finished {
                return TransformProgress(consumed: used, produced: produced, status: .finished)
            }
            let done = position &>> 3
            bitOffset = position & 7
            if isWhole && stop == .needsInput || done < before || isEndCarried {
                dropCarried(done)
            } else {
                // Past what was carried before: the rest is the input's again.
                used &-= carryCount &- done
                carryCount = 0
                isDirect = true
            }
            if stop == .outputFull {
                return TransformProgress(consumed: used, produced: produced, status: .needsOutput)
            }
            if isWhole {
                headerTryCount = inflater.awaitsHeader ? headerTryCount &+ 1 : 0
                headerByteCount = headerTryCount > Self.headerTryLimit ? carryCount &+ Self.headerStep : 0
                return TransformProgress(consumed: used, produced: produced, status: .needsInput)
            }
            // (A full carry always has a whole header or code, so this makes progress.)
            guard count > 0 || done > 0 else { throw .invalidValue }
        }
    }

    /// Adds `bytes` to the carry, the end's four bytes if this is the message's end, and zeros.
    @inline(__always)
    private mutating func fillCarry(_ bytes: RawSpan, isEnd: Bool) {
        var span = carry.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        raw.copyBytes(from: bytes, toByteOffset: carryCount)
        carryCount &+= bytes.byteCount
        if isEnd && !isEndCarried {
            raw.storeBytes(of: UInt32(0xFFFF_0000).littleEndian, toByteOffset: carryCount, as: UInt32.self)
            carryCount &+= 4
            isEndCarried = true
        }
        raw.storeBytes(of: SIMD32<UInt8>(repeating: 0), toByteOffset: carryCount, as: SIMD32<UInt8>.self)
    }

    /// Drops the carry's first `count` bytes.
    private mutating func dropCarried(_ count: Int) {
        guard count > 0 else { return }
        var span = carry.mutableSpan
        span.copyBytes(within: count..<carryCount, toByteOffset: 0)
        carryCount &-= count
    }
}
