import Bytes
import BytesTestSupport
import Testing

/// Windows on paths that are only numbers: where they end up, and what the sender and those behind it in the queue wait for.
struct ReceiveWindowTests {
    private static let least = ReceiveWindow.leastTarget, limit = 16 << 20

    /// A path from a sender with much to send, to a reader who's told of what came as HTTP/2 and QUIC do: once a part of the window is used.
    private struct Path {
        /// Bytes a second, and the way there and back in nanoseconds, without a queue.
        var rate: Double, roundTrip: UInt64
        /// How fast the reader is.
        var readingRate = Double.infinity
        /// Of how many packets one is lost: those after it wait until it was sent again, a round trip later, and come with it.
        var lossInterval = 0
        /// Packets come so many at a time, as from a radio that sleeps in between.
        var burst: UInt64 = 0
        /// What's known of the round trip, if it's not that.
        var knownRoundTrip: UInt64?
        /// The most bytes on their way that the sender's own congestion control allows, from the first round trip's on; doubled in each.
        var firstFlight = 14_000.0

        var holds: Double { rate * Double(roundTrip) / 1e9 }
    }

    /// What becomes of a transfer.
    private struct Transfer: ~Copyable {
        var receiveWindow = ReceiveWindow(), limit: Int, stream: UInt64 = 1
        var time: UInt64 = 0
        /// What it has as its target.
        var window: Int { receiveWindow.target(of: limit) }
        /// The longest that a packet waited at the narrowest place, in nanoseconds.
        var longestWait: UInt64 = 0
        private var random = SplitMix64(seed: 1)
        private var allowed: Int, updates: [(time: UInt64, limit: Int)] = [], sent = 0, consumed = 0, told = 0
        private var sendTime: UInt64 = 0, freeAt: UInt64 = 0, readUntil: UInt64 = 0, heldUntil: UInt64 = 0, begin: UInt64 = 0

        init(limit: Int = ReceiveWindowTests.limit) { (self.limit, allowed) = (limit, limit) }

        /// Has so many more bytes come over `path`, which may be another than before.
        mutating func receive(_ byteCount: Int, over path: Path) {
            let packet = 1400, end = sent + byteCount
            begin = sendTime
            while sent < end {
                while allowed < sent + packet {
                    let update = updates.removeFirst()
                    (allowed, sendTime) = (max(allowed, update.limit), max(sendTime, update.time))
                }
                // (Slow start: a packet of the nth round trip leaves in it.)
                var flight = path.firstFlight, sentBefore = 0.0, round = begin
                while sentBefore + flight < Double(sent + packet - (end - byteCount)), flight < 1e9 { (sentBefore, flight, round) = (sentBefore + flight, 2 * flight, round + path.roundTrip) }
                let leaves = max(sendTime, round, freeAt)
                longestWait = max(longestWait, leaves - max(sendTime, round))
                freeAt = leaves + UInt64(Double(packet) / path.rate * 1e9)
                var arrival = freeAt + path.roundTrip / 2
                if path.lossInterval > 0, random.next() % UInt64(path.lossInterval) == 0 { heldUntil = max(heldUntil, arrival + path.roundTrip) }
                arrival = max(arrival, heldUntil)
                if path.burst > 0 { arrival = (arrival / path.burst + 1) * path.burst }
                sent += packet
                readUntil = max(arrival, readUntil + UInt64(Double(packet) / path.readingRate * 1e9))
                time = readUntil
                consumed += packet
                receiveWindow.didConsume(packet, withheld: consumed - told, of: limit, on: stream, now: time, roundTrip: path.knownRoundTrip ?? path.roundTrip)
                let credit = receiveWindow.credit(withheld: consumed - told, of: limit)
                guard credit > 0 else { continue }
                told += credit
                updates.append((time + path.roundTrip / 2, told + limit))
            }
        }

        /// The next body on the connection, with all of its window.
        mutating func begin(_ next: UInt64) {
            receiveWindow.didEnd(stream)
            (stream, allowed, told, longestWait) = (next, sent + limit, consumed, 0)
            updates = []
        }

        /// Nothing comes for a while.
        mutating func pause(_ duration: UInt64) { sendTime = max(sendTime, time) + duration }
    }

    private static let milliseconds: UInt64 = 1_000_000

    /// (Megabits a second, milliseconds.)
    @Test(arguments: [(50.0, 70), (100, 70), (200, 100), (1000, 20), (300, 40)] as [(Double, UInt64)])
    func itSettlesAtHalfAsMuchAgainAsThePathHolds(megabits: Double, roundTrip: UInt64) {
        let path = Path(rate: megabits * 125_000, roundTrip: roundTrip * Self.milliseconds)
        var transfer = Transfer()
        transfer.receive(200_000_000, over: path)
        let holds = path.holds
        #expect(Double(transfer.window) >= 1.4 * holds && Double(transfer.window) <= 1.55 * holds, "\(transfer.window) for \(holds)")
        // (Not that from before anything was known.)
        transfer.longestWait = 0
        // And the path is used: what follows takes as long as its bytes. The queue has no more than another round trip's.
        let start = transfer.time
        transfer.receive(100_000_000, over: Path(rate: path.rate, roundTrip: path.roundTrip, firstFlight: 1e9))
        #expect(Double(transfer.time - start) <= 1.03 * 1e17 / path.rate)
        #expect(transfer.longestWait <= path.roundTrip * 11 / 10)
    }

    /// The least is enough: 20 Mbit/s and 40 ms hold 100 KB.
    @Test func aSmallPathGetsTheLeast() {
        var transfer = Transfer()
        transfer.receive(50_000_000, over: Path(rate: 2_500_000, roundTrip: 40 * Self.milliseconds))
        #expect(transfer.window == Self.least)
    }

    /// The rule others have, "used up within two round trips, measured with the queue in them", would go to the limit here.
    @Test func aQueueInThePathIsNotTakenForThePath() {
        // (The sender keeps the queue full, whatever the window.)
        let path = Path(rate: 5_000_000, roundTrip: 70 * Self.milliseconds, firstFlight: 1e9)
        var transfer = Transfer()
        transfer.receive(100_000_000, over: path)
        #expect(Double(transfer.window) <= 1.55 * path.holds)
    }

    /// Behind a lost packet much waits, and comes at once.
    @Test(arguments: [30, 100, 300, 1000]) func lossesDontMakeItGrowPastThat(interval: Int) {
        for megabits in [20.0, 50, 100] {
            let path = Path(rate: megabits * 125_000, roundTrip: 70 * Self.milliseconds, lossInterval: interval)
            var transfer = Transfer()
            transfer.receive(50_000_000, over: path)
            #expect(transfer.window == Self.least || Double(transfer.window) <= 1.9 * path.holds, "\(transfer.window) for \(path.holds)")
        }
    }

    /// Packets that come together, every 5 to 60 ms.
    @Test(arguments: [5, 15, 30, 60] as [UInt64]) func burstsDontMakeItGrowMuchPastThat(milliseconds: UInt64) {
        let path = Path(rate: 6_250_000, roundTrip: 70 * Self.milliseconds, burst: milliseconds * Self.milliseconds)
        var transfer = Transfer()
        transfer.receive(100_000_000, over: path)
        let withBursts = path.rate * Double(path.roundTrip + path.burst) / 1e9
        #expect(Double(transfer.window) <= 1.6 * withBursts, "\(transfer.window) for \(withBursts)")
    }

    @Test func aSlowReaderGetsNoMore() {
        var transfer = Transfer()
        transfer.receive(20_000_000, over: Path(rate: 125_000_000, roundTrip: 50 * Self.milliseconds, readingRate: 2_000_000))
        #expect(transfer.window == Self.least)
    }

    @Test func shortPausesChangeNothing() {
        let path = Path(rate: 12_500_000, roundTrip: 70 * Self.milliseconds)
        var transfer = Transfer()
        for _ in 0..<50 {
            transfer.receive(1_000_000, over: path)
            transfer.pause(300 * Self.milliseconds)
        }
        #expect(Double(transfer.window) <= 1.55 * path.holds)
        transfer.receive(50_000_000, over: path)
        #expect(Double(transfer.window) >= 1.4 * path.holds)
    }

    @Test func aPathThatGetsFasterGetsMore() {
        var path = Path(rate: 6_250_000, roundTrip: 70 * Self.milliseconds), transfer = Transfer()
        transfer.receive(50_000_000, over: path)
        #expect(Double(transfer.window) <= 1.55 * path.holds)
        path.rate *= 4
        transfer.receive(200_000_000, over: path)
        #expect(Double(transfer.window) >= 1.4 * path.holds)
    }

    @Test func itNeverPassesItsLimit() {
        var transfer = Transfer()
        transfer.receive(2_000_000_000, over: Path(rate: 1_250_000_000, roundTrip: 200 * Self.milliseconds))
        #expect(transfer.window == Self.limit, "\(transfer.window)")
    }

    /// Without a round trip nothing is known of the path.
    @Test func withoutARoundTripItStays() {
        var transfer = Transfer()
        transfer.receive(100_000_000, over: Path(rate: 12_500_000, roundTrip: 70 * Self.milliseconds, knownRoundTrip: 0))
        #expect(transfer.window == Self.limit)
    }

    /// Times that are the same, go back, or are far apart, and numbers of any size.
    @Test func anyTimesAndCounts() {
        var random = SplitMix64(seed: 7), window = ReceiveWindow()
        for _ in 0..<10_000 {
            let count = Int(random.next() >> 34), withheld = Int(random.next() >> 34), now = random.next() >> (random.next() % 64), roundTrip = random.next() >> (random.next() % 64)
            window.didConsume(count, withheld: withheld, of: 1 << 30, on: random.next() % 4, now: now, roundTrip: roundTrip)
            if random.next() % 8 == 0 { window.didEnd(random.next() % 4) }
            let credit = window.credit(withheld: withheld, of: 1 << 30)
            #expect((Self.least...1 << 30).contains(window.target(of: 1 << 30)) && credit >= 0 && credit <= withheld)
        }
    }

    /// Bodies of a megabyte after one another, over a path that holds more, as an app has them: none waits for credit, though the sender slows down in between and the rates say little.
    @Test(arguments: [50.0, 200, 1000]) func bodiesInTurnNeverWait(megabits: Double) {
        let path = Path(rate: megabits * 125_000, roundTrip: 70 * Self.milliseconds)
        var transfer = Transfer(limit: 1 << 20)
        for body in 1...20 as ClosedRange<UInt64> {
            transfer.begin(body)
            let start = transfer.time
            transfer.receive(1_000_000, over: path)
            // (Seven round trips' slow start, with the one the request takes, and its bytes.)
            #expect(transfer.time - start <= 8 * path.roundTrip + UInt64(8e15 / megabits / 1e6), "\(body): \(transfer.time - start)")
            transfer.pause(path.roundTrip)
        }
    }

    /// The sender's slow start isn't the path: until the rate stands still the target is all there is.
    @Test func slowStartHoldsNothingBack() {
        let path = Path(rate: 25_000_000, roundTrip: 70 * Self.milliseconds)
        var transfer = Transfer(limit: 4 << 20), unheld = Transfer(limit: 4 << 20), unknown = path
        unknown.knownRoundTrip = 0
        transfer.receive(10_000_000, over: path)
        unheld.receive(10_000_000, over: unknown)
        #expect(Double(transfer.time) <= 1.03 * Double(unheld.time), "\(transfer.time) against \(unheld.time)")
    }

    /// A path that gets slower gets less, and what was allowed stays so.
    @Test func aPathThatGetsSlowerGetsLess() {
        var path = Path(rate: 12_500_000, roundTrip: 70 * Self.milliseconds)
        var transfer = Transfer()
        transfer.receive(50_000_000, over: path)
        path.rate /= 2
        transfer.receive(50_000_000, over: path)
        #expect(Double(transfer.window) >= 1.4 * path.holds && Double(transfer.window) <= 1.55 * path.holds)
    }

    /// Whatever the target does, one who took all there was has a sender that may send.
    @Test func whatTheSenderIsToldOf() {
        var window = ReceiveWindow()
        func credit(_ withheld: Int) -> Int { window.credit(withheld: withheld, of: 1 << 20) }
        func target() -> Int { window.target(of: 1 << 20) }
        // Nothing is known: at half of it, all of it.
        #expect([524_287, 1 << 19].map(credit) == [0, 1 << 19])
        // 10 KB a millisecond for 10 ms: the third sample that's no larger than the first sets the target.
        var now: UInt64 = 1_000_000
        func consume(_ stream: UInt64) -> Bool {
            now += 1_000_000
            return window.didConsume(20_000, withheld: 200_000, of: 1 << 20, on: stream, now: now, roundTrip: 10_000_000)
        }
        #expect(consume(5) && target() == 1 << 20)
        for _ in 0..<39 { #expect(!consume(7)) }
        #expect(target() == 1 << 20)
        #expect(!consume(7) && target() == 300_000)
        // Told at a quarter of it; and up to it, not more.
        let withheld = (1 << 20) - 300_000
        #expect([74_999, 75_000].map { credit(withheld + $0) } == [0, 75_000])
        // Its stream's end passes that on to one that's under way; after a while without any it begins anew.
        window.didEnd(6)
        #expect(!consume(7))
        window.didEnd(5)
        #expect(!consume(7) && target() == 300_000)
        window.didEnd(7)
        now += 10_000_000
        #expect(consume(9) && target() == 1 << 20)
        // One that stays open and is quiet for two seconds has no say any more.
        for _ in 0..<40 { _ = consume(9) }
        #expect(target() == 300_000)
        now += 1_998_000_000
        #expect(!consume(11) && target() == 300_000)
        now += 1_999_000_000
        #expect(consume(11) && target() == 1 << 20)
        // A window that's no larger than the least target is told of in halves always.
        let begins = window.didConsume(1, withheld: 1 << 18, of: 1 << 18, on: 1, now: now, roundTrip: 1)
        #expect(!begins)
    }
}
