import SwurlCore
import Testing

/// When a connection is doubted, by an invented clock (in milliseconds).
struct SilenceWatchTests {
    private enum Verdict { case fine, inDoubt }

    private struct Run {
        var watch: SilenceWatch

        /// A request goes out at 0, on a connection whose first 1000 bytes have arrived.
        init(canPing: Bool = false) {
            watch = SilenceWatch(SilenceWatch.Limits(), canPing: canPing, at: 0)
            watch.willSend(acknowledged: 1000)
        }

        /// What it wants at a time; `nil` for nothing, before `wake`.
        mutating func step(_ time: UInt64) -> SilenceWatch.Step? {
            let step = watch.next(at: time * 1_000_000)
            guard case let .wait(until) = step else { return step }
            wake = until == .max ? .max : until / 1_000_000
            // It never asks to be woken for nothing.
            #expect(until > time * 1_000_000)
            return nil
        }

        private(set) var wake: UInt64 = 0

        /// Looks at that time, as it must have asked for.
        mutating func look(_ time: UInt64, _ path: SilenceWatch.Path, isDone: Bool = true) -> Verdict {
            #expect(step(time) == .look)
            let wasInDoubt = watch.isInDoubt
            let isChanged = watch.didLook(at: time * 1_000_000, path, isDone: isDone)
            #expect(isChanged == (watch.isInDoubt != wasInDoubt))
            _ = step(time)
            return watch.isInDoubt ? .inDoubt : .fine
        }
    }

    private static func tcp(_ acknowledged: Int, _ repeats: UInt64, roundTrip: UInt64 = 1) -> SilenceWatch.Path { .underWay(acknowledged: acknowledged, repeats: repeats, roundTrip: roundTrip * 1_000_000) }

    /// Nothing arrives, and it's sent again and again: doubted after the interval and the next time it's sent, whatever had been sent again before.
    @Test func gone() {
        var run = Run()
        #expect(run.step(0) == nil && run.wake == 500)
        #expect(run.look(500, Self.tcp(1000, 7)) == .fine && run.wake == 625)
        #expect(run.look(625, Self.tcp(1000, 7)) == .fine && run.wake == 750)
        #expect(run.look(750, Self.tcp(1000, 8)) == .inDoubt)
    }

    /// A server that thinks has the request: there's nothing to look at any more.
    @Test func slowServer() {
        var run = Run()
        #expect(run.look(500, .acknowledged) == .fine && run.wake == .max)
        #expect(run.step(3_600_000) == nil)
    }

    /// A body goes on a little at a time, over a bad line at that; and one whose reader takes nothing more has nothing under way.
    @Test func slowUpload() {
        var run = Run()
        var time: UInt64 = 500
        for count in 1...20 {
            #expect(run.look(time, Self.tcp(1000 + count, UInt64(count) * 3), isDone: false) == .fine)
            time = run.wake
        }
        #expect(run.look(time, .acknowledged, isDone: false) == .fine && run.wake == time + 500)
        // Until it dies.
        #expect(run.look(time + 500, Self.tcp(1020, 60), isDone: false) == .fine)
        #expect(run.look(time + 1000, Self.tcp(1020, 61), isDone: false) == .inDoubt)
    }

    /// Sent again once isn't enough, however long ago, if it was seen before that that it hadn't been.
    @Test func oneLostSegment() {
        var limits = SilenceWatch.Limits()
        limits.shortestInterval = 10_000_000
        var watch = SilenceWatch(limits, canPing: false, at: 0), time: UInt64 = 10
        watch.willSend(acknowledged: 1000)
        while time < 1000 {
            guard watch.next(at: time * 1_000_000) == .look else {
                time += 1
                continue
            }
            let isChanged = watch.didLook(at: time * 1_000_000, Self.tcp(1000, time < 210 ? 4 : 5), isDone: true)
            #expect(!isChanged)
        }
        #expect(watch.next(at: time * 1_000_000) == .look)
        let isChanged = watch.didLook(at: time * 1_000_000, Self.tcp(1000, 6), isDone: true)
        #expect(isChanged)
    }

    /// Far away, or by a line that varies much, everything takes longer.
    @Test func farAway() {
        var run = Run()
        #expect(run.look(500, Self.tcp(1000, 0, roundTrip: 600)) == .fine && run.wake == 1800)
        #expect(run.look(1800, Self.tcp(1000, 1, roundTrip: 600)) == .fine && run.wake == 1925)
        #expect(run.look(1925, Self.tcp(1000, 2, roundTrip: 600)) == .inDoubt)
    }

    /// An acknowledgement, or a word, and it's as good as ever.
    @Test(arguments: [false, true]) func speaksAgain(isWord: Bool) {
        var run = Run()
        #expect(run.look(500, Self.tcp(1000, 1)) == .fine && run.look(625, Self.tcp(1000, 2)) == .inDoubt && run.wake == 1125)
        if isWord { run.watch.didHear(at: 900_000_000) } else { #expect(run.look(1125, Self.tcp(1300, 3)) == .fine) }
        #expect(!run.watch.isInDoubt)
        #expect(run.step(1200) == nil && run.wake == (isWord ? 1400 : 1625))
    }

    /// Not for ever.
    @Test func givesUp() {
        var run = Run()
        #expect(run.look(500, Self.tcp(1000, 1)) == .fine && run.look(625, Self.tcp(1000, 2)) == .inDoubt)
        while run.wake < 15625 { #expect(run.look(run.wake, Self.tcp(1000, 3)) == .inDoubt) }
        #expect(run.step(15624) == nil && run.step(15625) == .giveUp)
    }

    /// QUIC counts for itself.
    @Test func quic() {
        var run = Run(canPing: true)
        #expect(run.look(500, .unanswered(count: 1, roundTrip: 1_000_000)) == .fine && run.wake == 625)
        #expect(run.look(625, .unanswered(count: 2, roundTrip: 1_000_000)) == .inDoubt)
        #expect(run.look(1125, .acknowledged) == .fine)
    }

    /// The request has arrived, and then the way is gone: asked for a sign, there's something under way again. Three times at most, each after twice as long.
    @Test func pings() {
        var run = Run(canPing: true)
        #expect(run.look(500, .acknowledged) == .fine && run.wake == 5000)
        var time: UInt64 = 5000
        for delay in [10000, 20000] as [UInt64] {
            #expect(run.step(time) == .ping)
            run.watch.didPing(at: time * 1_000_000)
            #expect(run.step(time) == nil && run.wake == time + 500)
            // (The answer is no reason to ask again sooner.)
            run.watch.didHear(at: (time + 20) * 1_000_000)
            #expect(run.look(time + 520, .acknowledged) == .fine && run.wake == time + 20 + delay)
            time = run.wake
        }
        #expect(run.step(time) == .ping)
        run.watch.didPing(at: time * 1_000_000)
        #expect(run.look(time + 500, Self.tcp(1000, 1)) == .fine)
        #expect(run.look(time + 625, Self.tcp(1000, 2)) == .inDoubt)
        // (Alive after all.)
        run.watch.didHear(at: (time + 700) * 1_000_000)
        #expect(run.look(time + 1200, .acknowledged) == .fine && run.wake == .max)
    }

    /// Requests on their way in turns: what's silent since the last one isn't silent for long.
    @Test func manyRequests() {
        var run = Run(canPing: true)
        #expect(run.look(500, .acknowledged) == .fine)
        run.watch.didSend(at: 3_000_000_000)
        #expect(run.step(3000) == nil && run.wake == 3500)
        // (Another doesn't put it off.)
        run.watch.didSend(at: 3_400_000_000)
        #expect(run.look(3500, Self.tcp(1000, 1)) == .fine)
    }
}
