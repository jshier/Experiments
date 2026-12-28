internal import Bytes
internal import BytesCompression

/// Coders nobody uses at the moment, for whichever connection has a message next: thousands of compressed connections then need a few, some 100 KB for all of them, not
/// up to that much each.
///
/// Only a direction that doesn't keep its history (``PerMessageDeflate/clientKeepsHistory``, ``PerMessageDeflate/serverKeepsHistory``) can be lent one, since only there
/// is nothing to remember from one message to the next; the other keeps its own, whatever is passed. The agreement decides, for each direction by itself.
///
/// It belongs to one owner, which lends the coders: a loop, or a thread. There's no lock, and nothing that belongs to the process. The rules:
///
/// - Pass it to every ``WebSocketDeflate/send(_:as:on:scratch:lending:)`` and ``WebSocketDeflate/open(_:into:_:lending:)``: they take a coder when a message starts, and
///   give it back when it ends. A message that comes in several frames keeps its decoder until the last.
/// - When a connection is over, ``give(_:)``: it may have been in the middle of a message.
/// - Nothing is cleared: a coder's memory still has the last message in it, which no other connection can be shown.
///
/// ```swift
/// try peer.deflate.send(payload, as: .text, on: &peer.socket, scratch: &scratch, lending: &coders)
/// …
/// coders.give(&peer.deflate)      // The connection is over.
/// ```
public struct WebSocketDeflateCoders: ~Copyable, Sendable {
    /// Those nobody has, the last given last.
    private var encoders = UniqueArray<UniqueBox<DeflateMessageEncoder>>()
    private var decoders = UniqueArray<UniqueBox<DeflateMessageDecoder>>()
    /// The most encoders, and the most decoders, that are kept.
    public let maximumCount: Int

    /// - Parameter maximumCount: How many encoders are kept, and how many decoders, 1 or more. One encoder does for connections that agreed on the same window and level, and a
    ///   decoder for those of the same window, but for messages that are half here. What's given beyond it replaces what wasn't used for longest.
    public init(maximumCount: Int = 8) {
        precondition(maximumCount > 0, "Room for a coder")
        self.maximumCount = maximumCount
    }

    package var encoderCount: Int { encoders.count }
    package var decoderCount: Int { decoders.count }

    /// Takes the coders back that a connection has though they could serve another: for one that's over, in the middle of a message or not.
    public mutating func give(_ deflate: inout WebSocketDeflate) { deflate.giveCoders(to: &self) }

    /// Frees them all, for an owner without much to do.
    public mutating func releaseMemory() {
        encoders = UniqueArray()
        decoders = UniqueArray()
    }

    mutating func takeEncoder(level: Int, windowBits: Int) -> UniqueBox<DeflateMessageEncoder> {
        // (The last fits, most often.)
        var index = encoders.count &- 1
        while index >= 0 {
            if encoders[index].value.windowBits == windowBits, encoders[index].value.level == level { return encoders.remove(at: index) }
            index &-= 1
        }
        return UniqueBox(DeflateMessageEncoder(level: level, windowBits: windowBits, keepsHistory: false))
    }

    /// (Its limit is this message's, so that decoders needn't differ by it.)
    mutating func takeDecoder(windowBits: Int, maximumMessageByteCount: Int) -> UniqueBox<DeflateMessageDecoder> {
        var index = decoders.count &- 1
        while index >= 0 {
            if decoders[index].value.windowBits == windowBits {
                var decoder = decoders.remove(at: index)
                // The last connection may have ended within a message, or for one.
                decoder.value.reset()
                decoder.value.maximumMessageByteCount = maximumMessageByteCount
                return decoder
            }
            index &-= 1
        }
        return UniqueBox(DeflateMessageDecoder(windowBits: windowBits, keepsHistory: false, maximumMessageByteCount: maximumMessageByteCount))
    }

    mutating func give(_ encoder: consuming UniqueBox<DeflateMessageEncoder>) {
        if encoders.count == maximumCount { _ = encoders.remove(at: 0) }
        encoders.append(encoder)
    }

    mutating func give(_ decoder: consuming UniqueBox<DeflateMessageDecoder>) {
        if decoders.count == maximumCount { _ = decoders.remove(at: 0) }
        decoders.append(decoder)
    }
}
