internal import Bytes
public import SwurlCore

/// curl's progress meter for `-Z`: one line for all transfers.
public struct ParallelMeter {
    /// What the last ``update(_:now:isFinal:)`` made.
    public private(set) var output: [UInt8] = []
    private let started: UInt64
    private var hasHeader = false
    /// The transfers that are over.
    private var downloaded = 0, uploaded = 0, expectedDownload = 0, expectedUpload = 0
    /// The last amounts and when they were taken, for the speed.
    private var samples: [(time: UInt64, downloaded: Int, uploaded: Int)] = []
    private var sampleIndex = 0
    private static let sampleCount = 10

    public init(started: UInt64) { self.started = started }

    /// Counts a transfer that's over.
    public mutating func add(_ info: TransferInfo) {
        downloaded = Self.sum(downloaded, info.downloaded)
        uploaded = Self.sum(uploaded, info.uploaded)
        expectedDownload = Self.sum(expectedDownload, max(info.expectedDownload, 0))
        expectedUpload = Self.sum(expectedUpload, max(info.expectedUpload, 0))
    }

    /// Forgets the speed so far: a transfer that's made again takes back what it had.
    public mutating func startOver() {
        samples = []
        sampleIndex = 0
    }

    private static func sum(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }

    public mutating func update(_ progress: ParallelProgress, now: UInt64, isFinal: Bool = false) {
        output.removeAll(keepingCapacity: true)
        if !hasHeader {
            hasHeader = true
            output.append(ascii: "DL% UL%  Dled  Uled  Xfers  Live Total     Current  Left    Speed\n")
        }
        var (downloaded, uploaded, expectedDownload, expectedUpload) = (downloaded, uploaded, expectedDownload, expectedUpload)
        var knowsDownload = true, knowsUpload = true
        for transfer in progress.transfers {
            let info = transfer.info
            downloaded = Self.sum(downloaded, info.downloaded)
            uploaded = Self.sum(uploaded, info.uploaded)
            if info.expectedDownload > 0 { expectedDownload = Self.sum(expectedDownload, info.expectedDownload) } else { knowsDownload = false }
            if info.expectedUpload > 0 { expectedUpload = Self.sum(expectedUpload, info.expectedUpload) } else { knowsUpload = false }
        }
        let speed = speed(downloaded, uploaded, now)
        var total = 0, left = 0
        if knowsDownload, speed > 0 {
            total = expectedDownload / speed
            left = (expectedDownload - downloaded) / speed
        }
        output.append(0x0D)
        percent(knowsDownload ? expectedDownload : 0, downloaded)
        percent(knowsUpload ? expectedUpload : 0, uploaded)
        size(downloaded)
        output.append(0x20)
        size(uploaded)
        output.append(0x20)
        output.append(asciiDecimal: progress.startedCount, minimumWidth: 5, fill: 0x20)
        output.append(0x20)
        output.append(asciiDecimal: progress.runningCount, minimumWidth: 5, fill: 0x20)
        output.append(ascii: "  ")
        time(total)
        output.append(0x20)
        time(now > started ? Int((now - started) / 1_000_000_000) : 0)
        output.append(0x20)
        time(left)
        output.append(0x20)
        size(speed)
        output.append(ascii: isFinal ? "     \n" : "      ")
    }

    /// Bytes a second, the higher of the two ways: over the last samples once there are enough, else since the start.
    private mutating func speed(_ downloaded: Int, _ uploaded: Int, _ now: UInt64) -> Int {
        let sample = (now, downloaded, uploaded)
        if samples.count < Self.sampleCount { samples.append(sample) } else { samples[sampleIndex] = sample }
        sampleIndex = (sampleIndex + 1) % Self.sampleCount
        let oldest = samples.count == Self.sampleCount ? samples[sampleIndex] : (started, 0, 0)
        let milliseconds = max(now > oldest.0 ? (now - oldest.0) / 1_000_000 : 0, 1)
        let amount = max(downloaded - oldest.1, uploaded - oldest.2)
        return max(Int(clamping: Int64(min(Double(amount) / (Double(milliseconds) / 1000), 9e18))), 0)
    }

    /// `%-3s `: three columns, or `--` for unknown.
    private mutating func percent(_ total: Int, _ current: Int) {
        guard total > 0 else { return output.append(ascii: "--  ") }
        output.append(asciiDecimal: current < .max / 100 ? current * 100 / total : current / max(total / 100, 1), minimumWidth: 3, fill: 0x20)
        output.append(0x20)
    }

    /// Five columns: the count, or `xx.yk` and `xxxxM` in units of 1024.
    private mutating func size(_ count: Int) {
        if count < 100_000 { return output.append(asciiDecimal: count, minimumWidth: 5, fill: 0x20) }
        var bytes = count, unit = 0
        while true {
            let whole = bytes / 1024
            if whole < 100 {
                output.append(asciiDecimal: whole, minimumWidth: 2, fill: 0x20)
                output.append(0x2E)
                output.append(asciiDecimal: bytes % 1024 * 10 / 1024)
                break
            }
            if whole < 10000 {
                output.append(asciiDecimal: whole, minimumWidth: 4, fill: 0x20)
                break
            }
            bytes = whole
            unit += 1
        }
        let units: InlineArray<6, UInt8> = [0x6B, 0x4D, 0x47, 0x54, 0x50, 0x45]
        output.append(units[min(unit, 5)])
    }

    /// Eight columns, blank for nothing.
    private mutating func time(_ seconds: Int) {
        guard seconds > 0 else { return output.append(ascii: "        ") }
        let hours = seconds / 3600
        if hours <= 99 {
            output.append(asciiDecimal: hours, minimumWidth: 2)
            output.append(ascii: ":")
            output.append(asciiDecimal: seconds % 3600 / 60, minimumWidth: 2)
            output.append(ascii: ":")
            output.append(asciiDecimal: seconds % 60, minimumWidth: 2)
            return
        }
        let days = seconds / 86400
        if days <= 999 {
            output.append(asciiDecimal: days, minimumWidth: 3, fill: 0x20)
            output.append(ascii: "d ")
            output.append(asciiDecimal: seconds % 86400 / 3600, minimumWidth: 2)
            output.append(ascii: "h")
        } else if days / 30 <= 999 {
            output.append(asciiDecimal: days / 30, minimumWidth: 3, fill: 0x20)
            output.append(ascii: "m ")
            output.append(asciiDecimal: days % 30, minimumWidth: 2)
            output.append(ascii: "d")
        } else if days / 365 <= 99999 {
            output.append(asciiDecimal: days / 365, minimumWidth: 7, fill: 0x20)
            output.append(ascii: "y")
        } else {
            output.append(ascii: " >99999y")
        }
    }
}
