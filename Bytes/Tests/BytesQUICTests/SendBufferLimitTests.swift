import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import Testing

/// What a connection keeps to send, whatever the number of its streams.
@Suite struct SendBufferLimitTests {
    private static func link(_ limit: Int, maximum: Int? = nil) -> QUICTestLink {
        var options = QUICTestServer.Options(), configuration = QUICConfiguration()
        options.editParameters = { $0.initialMaximumStreamsBidirectional = 200 }
        options.streamWindow = 10 << 20
        options.connectionWindow = 100 << 20
        configuration.connectionSendBuffer = limit
        configuration.maximumConnectionSendBuffer = maximum ?? limit
        return QUICTestLink(options, configuration)
    }

    /// Many streams with much to send, each going on when it's told it may: all arrives, and never more is kept than allowed.
    @Test(arguments: [0, 100_000, 1_000_000]) func sharesTheRoom(limit: Int) {
        let link = Self.link(limit), count = 40, size = 50_000
        #expect(link.connect())
        var written = [Int](repeating: 0, count: count), ids: [QUICStreamID] = []
        for _ in 0..<count { ids.append(link.client.openStream()!) }
        let data = SampleBytes.random(size, seed: 1)
        func fill(_ index: Int) {
            guard written[index] < size else { return }
            written[index] += link.client.write(data.span.bytes.extracting(written[index]..<size), to: ids[index])
            if written[index] == size { link.client.finish(ids[index]) }
        }
        for index in ids.indices { fill(index) }
        #expect(written.reduce(0, +) <= max(limit, 0) + count * QUICConfiguration.leastStreamSendBuffer)
        #expect(written.allSatisfy { $0 >= min(size, QUICConfiguration.leastStreamSendBuffer) }, "a stream without its least")
        #expect(link.run { link in
            while link.events.count > 0, case let event = link.events.removeFirst() {
                if case let .streamWritable(id) = event { fill(ids.firstIndex(of: id)!) }
            }
            return ids.allSatisfy { link.server.streams[$0.rawValue]?.isComplete == true }
        })
        #expect(ids.allSatisfy { link.server.streams[$0.rawValue]?.received == data })
    }

    /// Streams given up on let go of their room, and those that wait hear of it though none of theirs is on its way.
    @Test func resetsMakeRoom() {
        let link = Self.link(200_000)
        #expect(link.connect())
        let large = link.client.openStream()!, small = link.client.openStream()!, data = SampleBytes.random(400_000, seed: 2)
        // As much as is still free: half of it, then half of what's left.
        #expect(link.client.write(data.span.bytes, to: large) == 100_000)
        #expect(link.client.write(data.span.bytes, to: small) == 50_000 && link.client.write(data.span.bytes, to: small) == 0)
        link.client.reset(large, code: 1)
        var isTold = false
        while let event = link.client.nextEvent() { if event == .streamWritable(small) { isTold = true } }
        #expect(isTold)
        #expect(link.client.write(data.span.bytes, to: small) == 50_000)
    }
}
