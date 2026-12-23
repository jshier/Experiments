import SwurlCommand
import Testing

private func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

private let header = """
  % Total    % Received % Xferd  Average Speed  Time    Time    Time   Current
                                 Dload  Upload  Total   Spent   Left   Speed

"""

@Suite struct ProgressTests {
    // The lines are curl 8.24.0's.
    @Test func meter() {
        var meter = ProgressMeter(started: 0)
        let r1 = meter.update(downloaded: 0, uploaded: 0, expectedDownload: -1, expectedUpload: -1, now: 1000)
        #expect(r1)
        #expect(text(meter.output) == header + "\r  0      0   0      0   0      0      0      0                              0")
        let r2 = meter.update(downloaded: 100, uploaded: 0, expectedDownload: 200_000, expectedUpload: -1, now: 500_000_000)
        #expect(!r2)
        meter.finish(downloaded: 200_000, uploaded: 0, expectedDownload: 200_000, expectedUpload: -1, now: 101_700_000)
        #expect(text(meter.output) == "\r100 195.3k 100 195.3k   0      0  1.87M      0                              0\n")
    }

    @Test(arguments: [
        (99_999, " 99999"), (100_000, "97.65k"), (1_023_999, "999.9k"), (104_857_600, "100.0M"),
    ]) func sizes(count: Int, expected: String) {
        var meter = ProgressMeter(started: 0)
        _ = meter.update(downloaded: count, uploaded: 0, expectedDownload: -1, expectedUpload: -1, now: 1_000_000_000)
        #expect(text(meter.output).dropFirst(header.count + 5).prefix(6) == expected)
    }

    @Test(arguments: [(5, "  00:05"), (3_725, "1:02:05"), (36_060, "10h 01m"), (90_000, "25h 00m"), (400_000, " 4d 15h")])
    func times(seconds: Int, expected: String) {
        var meter = ProgressMeter(started: 0)
        _ = meter.update(downloaded: 0, uploaded: 0, expectedDownload: -1, expectedUpload: -1, now: UInt64(seconds) * 1_000_000_000)
        // The "spent" column.
        #expect(text(meter.output).dropLast(15).suffix(7) == expected[...])
    }

    @Test func bar() {
        var bar = ProgressBar(columns: 60)
        let r3 = bar.update(downloaded: 3000, uploaded: 0, expectedDownload: 3000, expectedUpload: -1, now: 1)
        #expect(r3)
        #expect(text(bar.output) == "\r" + String(repeating: "#", count: 53) + " 100.0%")
        let r4 = bar.update(downloaded: 3000, uploaded: 0, expectedDownload: 3000, expectedUpload: -1, now: 1_000_000_000)
        #expect(!r4)
        let r5 = bar.finish()
        #expect(r5)
        #expect(text(bar.output) == "\n")
    }

    @Test func barOfUnknownSize() {
        var bar = ProgressBar(columns: 40)
        let r6 = bar.update(downloaded: 0, uploaded: 0, expectedDownload: -1, expectedUpload: -1, now: 1)
        #expect(!r6)
        let r7 = bar.update(downloaded: 10, uploaded: 0, expectedDownload: -1, expectedUpload: -1, now: 200_000_000)
        #expect(r7)
        #expect(bar.output.count == 41)
        #expect(text(bar.output).hasPrefix("\r#"))
    }
}
