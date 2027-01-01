import Bytes

// For tests that drive a connection at random: what must be true after each step.
package extension QUICClientConnection {
    /// What's wrong with the counts that sending goes by, counted again from the streams and packets; or `nil`.
    var sendingFlaw: String? {
        guard state == .established || state == .handshaking else { return nil }
        var kept = 0
        for index in 0..<streams.count where streamIDs[index] != .max {
            kept += streams[index].send.byteCount
            if streams[index].wantsRoom, streams[index].sendState == .open, streams[index].send.byteCount == 0 {
                return "Stream \(streamIDs[index]) waits for room, and nothing it has written will make any"
            }
        }
        if kept != written &- released { return "The streams keep \(kept) bytes, not \(written &- released)" }
        var flight = 0
        for level in 0..<3 { flight &+= spaces[level].bytesInFlight }
        return flight == recovery.bytesInFlight ? nil : "\(flight) bytes are in flight, not \(recovery.bytesInFlight)"
    }

    /// Whether data could go, and nothing is under way whose acknowledgement would have it go: only a timer may.
    var isIdleWithData: Bool { isConfirmed && state == .established && isStreamDataPending && spaces[2].ackElicitingInFlight == 0 }

    /// What the connection keeps for its streams, and may.
    var sendBuffer: (kept: Int, limit: Int) { (written &- released, sendBufferLimit) }

    /// The memory that streams have for what they send, and what of it waits for the next that needs some.
    var sendingMemory: (kept: Int, spare: Int) {
        var kept = 0
        for index in 0..<streams.count { kept += streams[index].send.capacity }
        return (kept, rings.blocks.byteCount)
    }
}
