import Disk
import Testing

/// `ExtractionProgress.Rate`: bytes per second over a window of polled byte counts (moved from the Nunarchiver app's
/// throughput tests with the arithmetic, 2026-11-27).
@Suite struct RateTests {
    private typealias Rate = ExtractionProgress.Rate

    @Test func rateOverTheWindowOfTicks() {
        let tick = Duration.milliseconds(250)
        #expect(Rate.bytesPerSecond(samples: [], interval: tick) == nil)
        #expect(Rate.bytesPerSecond(samples: [5], interval: tick) == nil)
        // 250 MB in one tick is 1 GB/s; the same over four ticks, a quarter of it.
        #expect(Rate.bytesPerSecond(samples: [0, 250_000_000], interval: tick) == 1_000_000_000)
        #expect(Rate.bytesPerSecond(samples: [0, 0, 0, 0, 250_000_000], interval: tick) == 250_000_000)
        // Only the ends matter: bursts inside the window are averaged.
        #expect(Rate.bytesPerSecond(samples: [100, 100, 900, 900, 1_100], interval: .seconds(1)) == 250)
        // Stalled: nothing written across the window.
        #expect(Rate.bytesPerSecond(samples: [7, 7, 7], interval: tick) == 0)
        // A counter that went back (an extraction started over) is no rate.
        #expect(Rate.bytesPerSecond(samples: [900, 100], interval: tick) == nil)
    }

    @Test func edges() {
        // No time between samples is no rate (not a division by zero), nor is time running backwards.
        #expect(Rate.bytesPerSecond(samples: [0, 100], interval: .zero) == nil)
        #expect(Rate.bytesPerSecond(samples: [0, 100], interval: .milliseconds(-250)) == nil)
        // A back step inside the window doesn't matter if the ends are in order.
        #expect(Rate.bytesPerSecond(samples: [10, 5, 30], interval: .seconds(1)) == 10)
        #expect(Rate.bytesPerSecond(samples: [0, 1], interval: .seconds(1)) == 1)
        // Counts near `Int.max` don't overflow (the difference is taken first, and it fits).
        #expect(Rate.bytesPerSecond(samples: [Int.max - 1_000, Int.max], interval: .seconds(1)) == 1_000)
        #expect(Rate.bytesPerSecond(samples: [0, Int.max], interval: .seconds(1)) == Double(Int.max))
    }

    @Test func theWindowKeepsTheLastEightTicks() {
        var samples: [Int] = []
        for tick in 0..<20 {
            samples = Rate.recording(tick * 1_000, in: samples)
            // Never more than a sample per tick of the window, plus the one it starts from.
            #expect(samples.count == min(tick + 1, Rate.windowTicks + 1))
            #expect(samples.last == tick * 1_000)
        }
        #expect(samples == Array(stride(from: 11_000, through: 19_000, by: 1_000)))
        // 8,000 bytes over 8 ticks of 250 ms.
        #expect(Rate.bytesPerSecond(samples: samples, interval: .milliseconds(250)) == 4_000)
        // Exactly full: the next sample pushes the oldest out.
        let full = Array(0...Rate.windowTicks)
        #expect(Rate.recording(99, in: full) == Array(1...Rate.windowTicks) + [99])
        // An over-long history (none is ever made) is trimmed in one step.
        #expect(Rate.recording(1, in: Array(repeating: 0, count: 30)).count == Rate.windowTicks + 1)
    }
}
