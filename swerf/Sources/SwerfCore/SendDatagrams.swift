internal import BytesSockets
internal import Darwin

extension TransferWorker {
    /// How long a full interface is given.
    private static var retryNanoseconds: UInt64 { 50000 }

    func sendDatagrams() {
        let block = plan.blockByteCount, isPaced = plan.rate > 0, uses64Bits = plan.uses64BitCounters
        let capacity = max(min(plan.maximumBatch, (isPaced ? Pacing.batchByteCount : plan.unpacedBatchByteCount) / block), 1)
        let pacing = isPaced ? Pacing(bitsPerSecond: plan.rate, start: plan.start, blockByteCount: block, burst: plan.burst, maximumBatch: capacity) : nil
        // Every slot has the payload from the start; only the headers are written for each datagram.
        var batch = DatagramBatch(capacity: capacity, maximumCapacity: capacity, slotByteCount: block)
        batch.fillSlots { Payload.fill(&$0, repeats: plan.repeatsPayload) }
        var states = streams.map { _ in SendingState() }
        var unfinishedCount = streams.count

        while !control.isStopping, unfinishedCount > 0 {
            let time = now()
            var next = UInt64.max
            for index in streams.indices where !states[index].isBlocked && !states[index].isFinished {
                guard states[index].due <= time else {
                    next = min(next, states[index].due)
                    continue
                }
                var state = states[index]
                let stream = streams[index]
                // (Here in blocks: what's left of a batch that's larger than a call.)
                if state.pending == 0 {
                    state.pending = control.claim(pacing.map { $0.batch(at: time, after: state.byteCount) } ?? capacity)
                    if state.pending == 0 { state.isFinished = true }
                }
                while state.pending > 0 {
                    let first = state.byteCount / block, wanted = min(state.pending, capacity), stamp = now()
                    for offset in 1...wanted {
                        _ = batch.append { room in
                            DatagramHeader.write(first &+ offset, sent: stamp, uses64Bits: uses64Bits, to: &room)
                            return block
                        }
                    }
                    let error = batch.send(to: stream.descriptor), sent = wanted &- batch.count
                    // What didn't go is written again, with its new time and the same number.
                    batch.removeAll()
                    if sent > 0 {
                        state.byteCount &+= sent &* block
                        state.pending &-= sent
                        stream.counters.setPacketCount(state.byteCount / block)
                        stream.counters.setByteCount(state.byteCount)
                    }
                    if error == 0 { continue }
                    if error == EAGAIN {
                        state.isBlocked = true
                        queue.watchWritingOnce(stream.descriptor)
                    } else if error == ENOBUFS {
                        // (The socket has room even so: `kevent` would say so at once.)
                        state.due = now() &+ Self.retryNanoseconds
                        next = min(next, state.due)
                    } else {
                        // (`ECONNREFUSED` too: whoever greeted this stream had a socket, and has none any more.)
                        stream.counters.setFailure(error)
                        control.tellFailure()
                        control.giveBack(state.pending)
                        state.isFinished = true
                    }
                    break
                }
                if state.isFinished { unfinishedCount -= 1 } else if state.pending == 0 {
                    state.due = pacing?.due(after: state.byteCount) ?? 0
                    next = min(next, state.due)
                }
                states[index] = state
            }
            guard unfinishedCount > 0 else { continue }
            // (Those that can go on don't keep the ones waiting that can again: the queue is asked every time.)
            if next <= time, !states.contains(where: \.isBlocked) { continue }
            for index in 0..<queue.wait(until: next == .max ? .none : Deadline(time: next)) {
                if case let .writable(descriptor)? = queue.event(at: index), let index = self.index(of: descriptor) { states[index].isBlocked = false }
            }
        }
        if unfinishedCount == 0 { control.finishWorker() }
    }
}
