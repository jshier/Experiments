internal import BytesSockets

extension TransferWorker {
    /// What a call's datagrams may take: more would only push each other out of the cache.
    private static var batchByteCount: Int { 512 << 10 }

    /// Counts datagrams. (Waiting until many have come loses nothing: when each came is the kernel's to say.)
    func receiveDatagrams() {
        let block = plan.blockByteCount, uses64Bits = plan.uses64BitCounters, ticks = MachTicks()
        let capacity = max(min(Self.batchByteCount / block, 256), 4)
        // (All of its room from the start: a stream that comes fast enough fills any less, and whether one does is up to the scheduler.)
        var batch = DatagramBatch(capacity: capacity, maximumCapacity: capacity, slotByteCount: block, receivesTimes: true)
        var statistics = streams.map { _ in DatagramStatistics() }
        var byteCounts = [Int](repeating: 0, count: streams.count)
        var restartCount: UInt32 = 0
        for stream in streams { DatagramBatch.enableArrivalTimes(stream.descriptor) }

        receive {
            guard control.restartCount != restartCount else { return }
            restartCount = control.restartCount
            for index in streams.indices {
                statistics[index].restartJitter()
                streams[index].counters.set(statistics[index], restartCount: restartCount)
            }
        } take: { index in
            let descriptor = streams[index].descriptor
            var own = statistics[index], byteCount = 0
            // (A stream that never stops coming isn't the only one.)
            let limit = control.isStopping ? 32 << 20 : Payload.largestCall
            while byteCount < limit {
                guard batch.receive(from: descriptor) > 0 else { break }
                let time = now()
                batch.takeAll { datagram, arrival in
                    byteCount &+= datagram.byteCount
                    guard let header = DatagramHeader.read(datagram, uses64Bits: uses64Bits) else { return }
                    own.count(header.number, sent: header.sent, arrived: arrival == 0 ? time : ticks.nanoseconds(arrival))
                }
                if batch.isDrained { break }
            }
            guard byteCount > 0 else { return 0 }
            statistics[index] = own
            byteCounts[index] &+= byteCount
            let counters = streams[index].counters
            counters.set(own, restartCount: restartCount)
            counters.setLastTime(now())
            counters.setByteCount(byteCounts[index])
            control.didReceive(byteCount)
            return byteCount
        }
    }
}
