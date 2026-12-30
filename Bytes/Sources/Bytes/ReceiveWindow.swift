/// How much a sender may send ahead of its reader, following what the path between them holds: for protocols whose receiver says it, as HTTP/2 and QUIC do.
///
/// A window that's large fills the queue before the narrowest place, and whatever small thing comes after waits there: a megabyte at 20 Mbit/s is 0.4 s. A small one has the sender wait
/// for a round trip, and with a body of a megabyte that's all the time there is. So each stream begins with all of its window, and most end within it. Once a long one's rate no longer
/// grows, it's told of less than its reader has taken, until what's outstanding is down to a target: one and a half times what the path holds, which is the rate at which bytes come, times
/// the least round trip there was. What it was allowed before is never taken back.
///
/// - The *least* round trip, since those measured during a transfer have the queue in them, which the window itself makes: by them any window seems too small.
/// - Until the rate has stood still for three samples, by less than a quarter more, there's no target: the sender is still finding out what the path takes (slow start), and what comes
///   in a round trip says nothing about it.
/// - While the target is what limits the sender, half as much again as comes in a round trip is more than the target, and it grows. Once the path is, it stays. When the path gets
///   slower, or the reader does, it becomes less.
/// - The rate is that of the bytes *consumed*, from the end of one sample to that of the next, pauses and all, and the lower median of the last four counts. What waited behind a lost
///   packet comes all at once when that's there, faster than the path is: by the largest sample, a path that loses one packet of a thousand has the target go to the limit.
///
/// One for a connection: it measures from when one stream turns out to be long until that's over or falls silent, all streams' bytes together, and each has the same target. It has no clock: whoever has
/// it says what time it is, in nanoseconds.
public struct ReceiveWindow: ~Copyable, Sendable {
    /// (Usable from inline: whatever module has a connection destroys this itself, and a release build doesn't link when the type is private.)
    @usableFromInline struct Path: Sendable {
        /// The stream it's measured by, whether that's over, and when bytes were last consumed.
        var stream: UInt64, isOver = false, last: UInt64
        /// What came since the last sample ended, and when that was.
        var consumed = 0, start: UInt64
        /// What the path held by the last samples: the next one goes to `next`.
        var held = InlineArray<4, Int>(repeating: 0), next = 0
        /// The largest while it still grew, and how many since then were no larger to speak of.
        var largest = 0, stillCount = 0
        /// What may be outstanding: all of a stream's window at first.
        var target = Int.max
    }

    /// (On the heap, and only once a body is long: most connections never have one.)
    private var path = HeapBlock<Path>()

    public init() {}

    /// The shortest round trip there is for it: over a shorter one bytes wait for the programs at both ends rather than on their way.
    public static var shortestRoundTrip: UInt64 { 1_000_000 }
    /// The least target: what 20 Mbit/s hold in 100 ms.
    public static var leastTarget: Int { 256 << 10 }

    /// How long nothing is consumed until a stream that's still open counts as over; eight round trips where those are more. Lost packets take less: beginning anew for them had
    /// answers beside a download on a path that loses packets wait 10% longer.
    static var quietTime: UInt64 { 2_000_000_000 }

    /// What a stream may have outstanding, of its `window`.
    public func target(of window: Int) -> Int { path.isEmpty ? window : min(window, path.value.target) }

    /// How much more a stream's sender is to be told of now, 0 for nothing yet: once that's a quarter of the target, or half of the window while there's none.
    ///
    /// (Not half of a target: whoever counts whole packets tells of a little more than that, and what's left of it then is less than the other half. So the sender has used it up before
    /// the next time, and only half a target comes in a round trip, by which none is too small.)
    ///
    /// It says so in time for the sender never to stand still for good: as long as less than that is withheld, three quarters of the target are outstanding, and what comes of them asks again.
    ///
    /// - Parameters:
    ///   - withheld: What the reader has taken and the sender wasn't told of.
    ///   - window: The most it may have outstanding.
    @inline(__always) public func credit(withheld: Int, of window: Int) -> Int {
        let target = target(of: window), credit = withheld &- (window &- target), isKnown = !path.isEmpty && path.value.target < .max
        return credit >= (isKnown ? target &- target &>> 1 &- target &>> 2 : window &- window &>> 1) ? credit : 0
    }

    /// Counts bytes that a stream's reader is done with, before ``credit(withheld:of:)`` is asked for.
    ///
    /// - Parameters:
    ///   - count: How many.
    ///   - withheld: What the stream's sender wasn't told of, with these.
    ///   - window: The most it may have outstanding.
    ///   - stream: Which it is.
    ///   - now: The time.
    ///   - roundTrip: The least round trip there was, to the sender itself and not to somebody between; 0 if it isn't known: then nothing is measured.
    /// - Returns: Whether it's this stream that it's measured by from now on.
    @discardableResult
    @inline(__always) public mutating func didConsume(_ count: Int, withheld: Int, of window: Int, on stream: UInt64, now: UInt64, roundTrip: UInt64) -> Bool {
        guard roundTrip > 0, window > Self.leastTarget else { return false }
        // (One that has been quiet for so long is as good as over: it may stay open for hours, with a target from before.)
        if path.isEmpty || path.value.isOver || now &- path.value.last >= max(Self.quietTime, roundTrip &<< 3) { return withheld >= window &>> 3 && begin(stream, now, roundTrip) }
        path.value.consumed &+= count
        path.value.last = now
        if now > path.value.start, now &- path.value.start >= max(roundTrip, Self.shortestRoundTrip) { endSample(now, roundTrip) }
        return false
    }

    /// Says that a stream is over: what's measured next is another's. If that one has been under way with it, all goes on; if not, nothing came for a while, and it begins anew.
    @inline(__always) public mutating func didEnd(_ stream: UInt64) { if !path.isEmpty, path.value.stream == stream { path.value.isOver = true } }

    @inline(never) private mutating func begin(_ stream: UInt64, _ now: UInt64, _ roundTrip: UInt64) -> Bool {
        if path.isEmpty {
            path = HeapBlock(Path(stream: stream, last: now, start: now))
        } else if now &- path.value.last < roundTrip {
            (path.value.stream, path.value.isOver) = (stream, false)
            return false
        } else {
            path.value = Path(stream: stream, last: now, start: now)
        }
        return true
    }

    @inline(never) private mutating func endSample(_ now: UInt64, _ roundTrip: UInt64) {
        let roundTrip = max(roundTrip, Self.shortestRoundTrip), elapsed = now &- path.value.start
        // (No more than was consumed: it fits.)
        let sample = Int(Double(path.value.consumed) * (Double(roundTrip) / Double(elapsed)))
        path.value.held[path.value.next] = sample
        path.value.next = (path.value.next &+ 1) & 3
        (path.value.consumed, path.value.start) = (0, now)
        if path.value.stillCount < 3 {
            if sample &- sample &>> 2 > path.value.largest { (path.value.largest, path.value.stillCount) = (sample, 0) } else { path.value.stillCount &+= 1 }
            guard path.value.stillCount == 3 else { return }
        }
        // The third largest: three have to be as high.
        let held = path.value.held, (low, high) = (min(held[0], held[1]), max(held[0], held[1])), (otherLow, otherHigh) = (min(held[2], held[3]), max(held[2], held[3]))
        path.value.target = max(3 &* min(max(low, otherLow), min(high, otherHigh)) / 2, Self.leastTarget)
    }
}
