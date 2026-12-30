import SwurlCore
import Testing

/// Who wins when, by an invented clock (in milliseconds).
struct ProtocolRaceTests {
    /// The race, and what it asked for so far.
    private struct Run {
        var race: ProtocolRace
        private(set) var wake: UInt64 = .max

        init(addresses: Int = 1, hasTCP: Bool = true, delay: UInt64? = 200, deadline: UInt64? = nil) {
            race = ProtocolRace(addressCount: addresses, hasTCP: hasTCP, happyEyeballsDelay: delay.map { $0 * 1_000_000 } ?? .max, at: 0, deadline: deadline.map { $0 * 1_000_000 } ?? .max)
        }

        /// All it wants done at a time, up to its waiting.
        mutating func steps(_ time: UInt64) -> [ProtocolRace.Step] {
            var steps: [ProtocolRace.Step] = []
            while steps.count < 20 {
                let step = race.next(at: time * 1_000_000)
                if case let .wait(until) = step {
                    wake = until == .max ? .max : until / 1_000_000
                    // It never asks to be woken for nothing.
                    #expect(until > time * 1_000_000)
                    return steps
                }
                steps.append(step)
                if step == .useTCP || step == .giveUp { return steps }
            }
            return steps
        }

        mutating func fail(_ time: UInt64) { race.didFailQUIC(at: time * 1_000_000) }
        mutating func hear(_ time: UInt64) { race.didHear(at: time * 1_000_000) }
    }

    @Test func tcpStartsAfterHalfTheDelay() {
        var run = Run()
        #expect(run.steps(0) == [.startQUIC] && run.wake == 100)
        #expect(run.steps(99) == [])
        #expect(run.steps(100) == [.startTCP] && run.wake == .max)
        run.race.didConnectTCP()
        #expect(run.steps(120) == [.useTCP])
    }

    /// Nobody heard from QUIC lately: TCP waits for nothing, but for a server that answers after all.
    @Test func quicWasBlocked() {
        var race = ProtocolRace(addressCount: 1, hasTCP: true, happyEyeballsDelay: 200_000_000, isQUICDoubtful: true, at: 0, deadline: .max)
        var steps = [race.next(at: 0), race.next(at: 0)]
        #expect(steps == [.startQUIC, .startTCP])
        race.didHear(at: 1_000_000)
        race.didConnectTCP()
        steps = [race.next(at: 2_000_000)]
        #expect(steps != [.useTCP])
    }

    @Test func tcpStartsAtOnceOnARefusal() {
        var run = Run()
        #expect(run.steps(0) == [.startQUIC])
        run.fail(1)
        #expect(run.steps(1) == [.startTCP])
        run.race.didFailTCP()
        #expect(run.steps(2) == [.giveUp])
    }

    @Test func noDelayIsNotForever() {
        var run = Run(delay: 0)
        #expect(run.steps(0) == [.startQUIC, .startTCP])
    }

    /// Whoever gives an address ten seconds gives a server that has answered as long.
    @Test func aLongDelay() {
        var run = Run(delay: 20_000)
        #expect(run.steps(0) == [.startQUIC])
        run.hear(5)
        #expect(run.steps(5000) == [])
        #expect(run.steps(10_005) == [.startTCP])
    }

    /// Without a delay, an address has all the time there is until it fails.
    @Test func noDelayButAFailure() {
        var run = Run(addresses: 2, delay: nil)
        #expect(run.steps(0) == [.startQUIC])
        #expect(run.steps(1_000_000) == [])
        run.fail(1_000_001)
        #expect(run.steps(1_000_001) == [.startQUIC])
        run.fail(1_000_002)
        #expect(run.steps(1_000_002) == [.startTCP])
    }

    /// Half of what's left is TCP's.
    @Test func shortDeadlines() {
        var run = Run(deadline: 80)
        #expect(run.steps(0) == [.startQUIC] && run.wake == 40)
        #expect(run.steps(40) == [.startTCP])
        var over = Run(deadline: 0)
        #expect(over.steps(0) == [.startQUIC, .startTCP])
    }

    /// IPv6 is dead: IPv4 gets its turn over QUIC, too, and no third address does.
    @Test func theOtherFamily() {
        var run = Run(addresses: 4)
        #expect(run.steps(0) == [.startQUIC] && run.steps(100) == [.startQUIC, .startTCP] && run.steps(5000) == [])
        run.fail(5001)
        #expect(run.steps(5001) == [.startQUIC])
    }

    /// A server that answers stops TCP from starting, and TCP's connection from being used.
    @Test func anAnswerHoldsTCPBack() {
        var run = Run()
        #expect(run.steps(0) == [.startQUIC])
        run.hear(90)
        #expect(run.steps(100) == [] && run.wake == 1090)
        // One packet, and silence.
        #expect(run.steps(1090) == [.startTCP])
        run.race.didConnectTCP()
        #expect(run.steps(1100) == [.useTCP])
    }

    @Test func tcpIsKeptUntilQUICFails() {
        var run = Run()
        #expect(run.steps(0) == [.startQUIC] && run.steps(100) == [.startTCP])
        // Both at once: the answer counts.
        run.hear(130)
        run.race.didConnectTCP()
        #expect(run.steps(130) == [] && run.wake == 1130)
        // Said again, it's no news: TCP isn't held back for good.
        run.hear(1000)
        var slow = run
        #expect(slow.steps(1129) == [] && slow.steps(1130) == [.useTCP])
        run.fail(1001)
        #expect(run.steps(1001) == [.useTCP])
    }

    /// An answer leaves TCP half of what's left, too.
    @Test func anAnswerBeforeADeadline() {
        var run = Run(deadline: 900)
        #expect(run.steps(0) == [.startQUIC])
        run.hear(20)
        #expect(run.steps(100) == [] && run.wake == 460)
        #expect(run.steps(460) == [.startTCP])
    }

    /// With TCP out of it every address gets its turn, and its time.
    @Test func tcpRefusedAndManyAddresses() {
        var run = Run(addresses: 3)
        #expect(run.steps(0) == [.startQUIC] && run.steps(100) == [.startQUIC, .startTCP])
        run.race.didFailTCP()
        #expect(run.steps(200) == [.startQUIC] && run.wake == 3200 && run.steps(3200) == [.giveUp])
        // Never started and given up at once.
        var late = Run(addresses: 2)
        #expect(late.steps(0) == [.startQUIC])
        late.fail(1)
        #expect(late.steps(1) == [.startQUIC] && late.wake == 100)
        #expect(late.steps(100) == [.startTCP])
        late.race.didFailTCP()
        #expect(late.steps(101) == [] && late.wake == 3001)
        // Refused everywhere, TCP starts at once.
        var refused = Run(addresses: 2)
        #expect(refused.steps(0) == [.startQUIC])
        refused.fail(1)
        #expect(refused.steps(1) == [.startQUIC])
        refused.fail(2)
        #expect(refused.steps(2) == [.startTCP])
    }

    /// TCP refused: a slow answer over QUIC still counts, silence ends.
    @Test func tcpRefused() {
        var run = Run()
        #expect(run.steps(0) == [.startQUIC] && run.steps(100) == [.startTCP])
        run.race.didFailTCP()
        #expect(run.steps(150) == [] && run.wake == 3000)
        var silent = run
        #expect(silent.steps(2999) == [] && silent.steps(3000) == [.giveUp])
        run.hear(1200)
        #expect(run.steps(3000) == [] && run.steps(9000) == [] && run.wake == .max)
        run.fail(9001)
        #expect(run.steps(9001) == [.giveUp])
    }

    /// `--http3-only`: address after address, and as long as it takes.
    @Test func withoutTCP() {
        var run = Run(addresses: 3, hasTCP: false)
        #expect(run.steps(0) == [.startQUIC] && run.wake == 200)
        run.fail(10)
        #expect(run.steps(10) == [.startQUIC] && run.wake == 210)
        run.hear(200)
        #expect(run.steps(210) == [] && run.steps(1200) == [.startQUIC] && run.wake == .max)
        #expect(run.steps(100_000) == [])
        run.fail(100_001)
        #expect(run.steps(100_001) == [])
        run.fail(100_002)
        #expect(run.steps(100_002) == [.giveUp])
    }

    // MARK: - Kept sockets

    private static func keptRun(addresses: Int = 1, hasTCP: Bool = true, deadline: UInt64? = nil) -> Run {
        var run = Run(addresses: addresses, hasTCP: hasTCP, deadline: deadline)
        #expect(run.steps(0) == [.startQUIC])
        run.race.didTakeKeptSocket(at: 0)
        return run
    }

    /// A server far away has the time it needs; one that's near no less than any.
    @Test(arguments: [(20, 150), (75, 150), (300, 600)] as [(UInt64, UInt64)]) func keptSocketLeadsFarAway(roundTrip: UInt64, wake: UInt64) {
        var run = Run(addresses: 1, hasTCP: true, deadline: nil)
        #expect(run.steps(0) == [.startQUIC])
        run.race.didTakeKeptSocket(at: 0, roundTrip: roundTrip * 1_000_000)
        #expect(run.steps(wake - 1) == [] && run.steps(wake) == [.startQUICAnew])
    }

    /// No answer on it: the same address on a new one, beside it, which TCP gives as much time as any.
    @Test func keptSocketIsSilent() {
        var run = Self.keptRun()
        #expect(run.steps(1) == [] && run.wake == 150)
        #expect(run.steps(149) == [] && run.steps(150) == [.startQUICAnew] && run.wake == 250)
        // (Its error is no news any more, and the other goes on.)
        run.race.didFailKeptSocket(at: 160 * 1_000_000)
        #expect(run.steps(160) == [] && run.wake == 250)
        #expect(run.steps(250) == [.startTCP])
        run.race.didFailTCP()
        #expect(run.steps(251) == [] && run.wake == 3150 && run.steps(3150) == [.giveUp])
    }

    /// An error says that at once.
    @Test func keptSocketFails() {
        var run = Self.keptRun()
        run.race.didFailKeptSocket(at: 5 * 1_000_000)
        #expect(run.steps(5) == [.startQUICAnew] && run.wake == 105)
        run.fail(6)
        #expect(run.steps(6) == [.startTCP])
        run.race.didFailTCP()
        #expect(run.steps(7) == [.giveUp])
        // Without TCP.
        run = Self.keptRun(hasTCP: false)
        run.race.didFailKeptSocket(at: 5 * 1_000_000)
        #expect(run.steps(5) == [.startQUICAnew] && run.wake == .max)
        run.fail(6)
        #expect(run.steps(6) == [.giveUp])
    }

    /// An answer, and it's as any other.
    @Test func keptSocketAnswers() {
        var run = Self.keptRun()
        run.hear(140)
        run.race.didHearKeptSocket()
        #expect(run.steps(150) == [] && run.wake == 1140)
        run.fail(200)
        #expect(run.steps(200) == [.startTCP])
    }

    /// Another address has its turn meanwhile; while that one's server answers, nothing is started.
    @Test func keptSocketOfOneAddress() {
        var run = Self.keptRun(addresses: 2)
        #expect(run.steps(100) == [.startQUIC] && run.wake == 150)
        var other = run
        #expect(other.steps(150) == [.startQUICAnew] && other.wake == 250)
        run.hear(149)
        #expect(run.steps(150) == [] && run.wake == 1149)
        run.fail(300)
        #expect(run.steps(300) == [.startQUICAnew])
    }

    /// Half of what's left, if that's less.
    @Test func keptSocketAndDeadline() {
        var run = Self.keptRun(deadline: 80)
        #expect(run.steps(1) == [] && run.wake == 40 && run.steps(40) == [.startQUICAnew])
        #expect(run.wake == 80)
    }
}
