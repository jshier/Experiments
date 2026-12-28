internal import BytesQUIC
internal import HTTP3

// What everything that reads and writes HTTP/3 on QUIC's streams has to do alike: requests, transfers side by side, tunnels, and WebTransport.

extension HTTP3OutputSegment {
    /// Gives QUIC this segment, as far as the stream's buffer takes it.
    ///
    /// - Parameters:
    ///   - body: The caller's bytes that follow the segment's own, from the first that hasn't been given on.
    ///   - rest: What follows those, if they're in two pieces.
    /// - Returns: How much of the segment that was, for `didSend(_:on:)`, and whether the stream ends with it.
    func give(_ body: RawSpan, _ rest: RawSpan = RawSpan(), to quic: inout QUICClientConnection) -> (stream: HTTP3StreamID, written: Int, isEnd: Bool) {
        let id = QUICStreamID(rawValue: stream.rawValue)
        var written = bytes.byteCount > 0 ? quic.write(bytes, to: id) : 0
        if written == bytes.byteCount, bodyByteCount > 0 {
            let first = body.extracting(first: bodyByteCount), second = rest.extracting(first: bodyByteCount &- first.byteCount)
            if first.byteCount > 0 { written &+= quic.write(first, to: id) }
            if second.byteCount > 0, written == bytes.byteCount &+ first.byteCount { written &+= quic.write(second, to: id) }
        }
        return (stream, written, endsStream && written == byteCount)
    }
}

extension HTTP3ClientConnection {
    /// Gives QUIC the next segment, if there is one, with the caller's bytes in it: see ``HTTP3OutputSegment/give(_:_:to:)``.
    borrowing func giveSegment(
        _ body: RawSpan, _ rest: RawSpan = RawSpan(), to quic: inout QUICClientConnection
    ) -> (stream: HTTP3StreamID, written: Int, isEnd: Bool)? {
        guard let segment = nextSegment else { return nil }
        return segment.give(body, rest, to: &quic)
    }
}

extension QUICClientConnection {
    /// Whether a stream ends with the bytes `readableBytes(of:)` gives. (They're in a ring: it ends after the last of its two pieces.)
    func isLastPiece(of id: QUICStreamID, isFinished: Bool) -> Bool { isFinished && readableBytes(of: id).byteCount == readableByteCount(of: id) }

    /// Whether to go on reading a stream when HTTP/3 needs more: only the ring's second piece is there without another packet.
    ///
    /// - Parameters:
    ///   - byteCount: What was consumed of the piece before, which QUIC knows of.
    ///   - isEnd: Whether that was the last one.
    func hasMore(of id: QUICStreamID, afterConsuming byteCount: Int, isEnd: Bool) -> Bool { !isEnd && byteCount > 0 && readableByteCount(of: id) > 0 }
}
