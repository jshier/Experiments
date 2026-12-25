internal import Bytes
internal import BytesSockets
internal import Darwin

/// curl 8.24's default progress meter, as text to write to standard error.
public struct ProgressMeter: Sendable {
    /// What the last `true` from ``update(downloaded:uploaded:expectedDownload:expectedUpload:now:isDone:)`` or ``finish(downloaded:uploaded:expectedDownload:expectedUpload:now:)`` made.
    public private(set) var output: [UInt8] = []
    private let started: UInt64
    private let resumeOffset: Int
    private var wroteHeader = false
    private var records = InlineArray<6, (amount: Int, time: Int)>(repeating: (0, 0))
    private var recordCount = 0
    private var currentSpeed = 0
    private var lastShown = -1

    public init(started: UInt64, resumeOffset: Int = 0) {
        self.started = started
        self.resumeOffset = resumeOffset
        output.reserveCapacity(256)
    }

    /// Makes the meter's next text when one is due: the first call, once a second after that, and every call once done.
    ///
    /// - Parameters:
    ///   - expectedDownload: the size announced, or -1.
    ///   - now: a `now()` value.
    public mutating func update(downloaded: Int, uploaded: Int, expectedDownload: Int, expectedUpload: Int, now: UInt64, isDone: Bool = false) -> Bool {
        output.removeAll(keepingCapacity: true)
        let elapsed = now > started ? Int((now - started) / 1000) : 0
        guard isDue(total: downloaded &+ uploaded, elapsed: elapsed, isDone: isDone) else { return false }
        format(downloaded, uploaded, expectedDownload, expectedUpload, elapsed)
        return true
    }

    /// The last text, with its newline.
    public mutating func finish(downloaded: Int, uploaded: Int, expectedDownload: Int, expectedUpload: Int, now: UInt64) {
        lastShown = -1
        _ = update(downloaded: downloaded, uploaded: uploaded, expectedDownload: expectedDownload, expectedUpload: expectedUpload, now: now, isDone: true)
        output.append(0x0A)
    }

    private static func speed(_ size: Int, _ microseconds: Int) -> Int {
        if microseconds < 1 { return size &* 1_000_000 }
        let (scaled, overflow) = size.multipliedReportingOverflow(by: 1_000_000)
        return overflow ? size / max(microseconds / 1_000_000, 1) : scaled / microseconds
    }

    private mutating func isDue(total: Int, elapsed: Int, isDone: Bool) -> Bool {
        if recordCount == 0 {
            records[0] = (total, elapsed)
            recordCount = 1
            currentSpeed = Self.speed(total, elapsed)
            lastShown = elapsed
            return true
        }
        var latest = (recordCount - 1) % 6
        if elapsed - records[latest].time >= 1_000_000 {
            latest = recordCount % 6
            recordCount += 1
            records[latest] = (total, elapsed)
        } else if isDone {
            if currentSpeed == 0 { records[latest] = (total, elapsed) }
        } else {
            return false
        }
        let oldest = recordCount < 6 ? 0 : (latest + 1) % 6
        let amount = records[latest].amount - records[oldest].amount
        currentSpeed = Self.speed(amount, max(records[latest].time - records[oldest].time, 1))
        if lastShown >= 0, !isDone, elapsed - lastShown < 1_000_000 { return false }
        lastShown = elapsed
        return true
    }

    private static func percent(_ total: Int, _ current: Int) -> Int {
        if total > 10000 { return current / (total / 100) }
        return total > 0 ? current &* 100 / total : 0
    }

    private mutating func format(_ downloaded: Int, _ uploaded: Int, _ expectedDownload: Int, _ expectedUpload: Int, _ elapsed: Int) {
        if !wroteHeader {
            wroteHeader = true
            if resumeOffset != 0 {
                output.append(ascii: "** Resuming transfer from byte position ")
                output.append(asciiDecimal: resumeOffset)
                output.append(0x0A)
            }
            output.append(ascii: "  % Total    % Received % Xferd  Average Speed  Time    Time    Time   Current\n")
            output.append(ascii: "                                 Dload  Upload  Total   Spent   Left   Speed\n")
        }
        let downloadSpeed = Self.speed(downloaded, elapsed)
        let uploadSpeed = Self.speed(uploaded, elapsed)
        var downloadPercent = 0
        var uploadPercent = 0
        var totalSeconds = 0
        if expectedDownload >= 0, downloadSpeed > 0 {
            totalSeconds = expectedDownload / downloadSpeed
            downloadPercent = Self.percent(expectedDownload, downloaded)
        }
        if expectedUpload >= 0, uploadSpeed > 0 {
            totalSeconds = max(totalSeconds, expectedUpload / uploadSpeed)
            uploadPercent = Self.percent(expectedUpload, uploaded)
        }
        let spent = elapsed / 1_000_000
        let (sum, overflow) = (expectedUpload >= 0 ? expectedUpload : uploaded)
            .addingReportingOverflow(expectedDownload >= 0 ? expectedDownload : downloaded)
        let expected = overflow ? .max : sum

        output.append(0x0D)
        column(Self.percent(expected, downloaded &+ uploaded))
        size(expected)
        output.append(0x20)
        column(downloadPercent)
        size(downloaded)
        output.append(0x20)
        column(uploadPercent)
        size(uploaded)
        output.append(0x20)
        size(downloadSpeed)
        output.append(0x20)
        size(uploadSpeed)
        output.append(0x20)
        time(totalSeconds)
        output.append(0x20)
        time(spent)
        output.append(0x20)
        time(totalSeconds > 0 ? totalSeconds - spent : 0)
        output.append(0x20)
        size(currentSpeed)
    }

    /// `%3d `.
    private mutating func column(_ percent: Int) {
        output.append(asciiDecimal: percent, minimumWidth: 3, fill: 0x20)
        output.append(0x20)
    }

    /// Six columns: the count, or `xx.yyk` and `xxx.yM` in units of 1024.
    private mutating func size(_ count: Int) {
        if count < 100_000 {
            output.append(asciiDecimal: count, minimumWidth: 6, fill: 0x20)
            return
        }
        var bytes = count
        var unit = 0
        var whole = bytes / 1024
        while whole >= 1000 {
            bytes = whole
            unit += 1
            whole = bytes / 1024
        }
        let rest = bytes % 1024
        if whole <= 99 {
            output.append(asciiDecimal: whole, minimumWidth: 2, fill: 0x20)
            output.append(0x2E)
            output.append(asciiDecimal: rest * 100 / 1024, minimumWidth: 2)
        } else {
            output.append(asciiDecimal: whole, minimumWidth: 3, fill: 0x20)
            output.append(0x2E)
            output.append(asciiDecimal: rest * 10 / 1024)
        }
        let units: InlineArray<6, UInt8> = [0x6B, 0x4D, 0x47, 0x54, 0x50, 0x45]
        output.append(units[unit])
    }

    /// Seven columns, blank for nothing.
    private mutating func time(_ seconds: Int) {
        guard seconds > 0 else {
            output.append(ascii: "       ")
            return
        }
        var hours = seconds / 3600
        if hours <= 99 {
            let minutes = (seconds - hours * 3600) / 60
            if hours > 9 {
                output.append(asciiDecimal: hours)
                output.append(ascii: "h ")
                output.append(asciiDecimal: minutes, minimumWidth: 2)
                output.append(ascii: "m")
                return
            }
            if hours != 0 {
                output.append(asciiDecimal: hours)
                output.append(ascii: ":")
            } else {
                output.append(ascii: "  ")
            }
            output.append(asciiDecimal: minutes, minimumWidth: 2)
            output.append(ascii: ":")
            output.append(asciiDecimal: seconds % 60, minimumWidth: 2)
            return
        }
        let days = seconds / 86400
        hours = (seconds - days * 86400) / 3600
        if days <= 99 {
            output.append(asciiDecimal: days, minimumWidth: 2, fill: 0x20)
            output.append(ascii: "d ")
            output.append(asciiDecimal: hours, minimumWidth: 2)
            output.append(ascii: "h")
        } else if days <= 999 {
            output.append(asciiDecimal: days, minimumWidth: 6, fill: 0x20)
            output.append(ascii: "d")
        } else if days / 30 <= 999 {
            output.append(asciiDecimal: days / 30, minimumWidth: 6, fill: 0x20)
            output.append(ascii: "m")
        } else if days / 365 <= 99999 {
            output.append(asciiDecimal: days / 365, minimumWidth: 6, fill: 0x20)
            output.append(ascii: "y")
        } else {
            output.append(ascii: ">99999y")
        }
    }
}

/// `-#`'s bar.
public struct ProgressBar: Sendable {
    /// What the last `true` from ``update(downloaded:uploaded:expectedDownload:expectedUpload:now:)`` made; ``finish()`` sets it too.
    public private(set) var output: [UInt8] = []
    private let width: Int
    private let resumeOffset: Int
    private var calls = 0
    private var previous = 0
    private var previousTime: UInt64 = 0
    private var tick = 150
    private var position = 0
    private var move = 1

    /// - Parameter columns: the terminal's, 79 without one.
    public init(columns: Int = 79, resumeOffset: Int = 0) {
        width = min(max(columns, 20), 400)
        self.resumeOffset = resumeOffset
    }

    public mutating func update(downloaded: Int, uploaded: Int, expectedDownload: Int, expectedUpload: Int, now: UInt64) -> Bool {
        output.removeAll(keepingCapacity: true)
        func sum(_ a: Int, _ b: Int) -> Int {
            let (result, overflow) = a.addingReportingOverflow(b)
            return overflow ? .max : result
        }
        var total = sum(sum(max(expectedDownload, 0), max(expectedUpload, 0)), resumeOffset)
        let point = sum(sum(downloaded, uploaded), resumeOffset)
        let isSoon = now &- previousTime < 100_000_000
        if calls != 0 {
            if total != 0 {
                if previous == point || (isSoon && point < total) { return false }
            } else {
                if isSoon { return false }
                fly(moved: point != previous)
            }
        }
        calls += 1
        if total > 0, point != previous {
            total = max(total, point)
            let fraction = Double(point) / Double(total)
            let barWidth = width - 7
            let filled = min(Int(Double(barWidth) * fraction), barWidth)
            output.append(0x0D)
            for column in 0..<barWidth { output.append(column < filled ? 0x23 : 0x20) }
            output.append(0x20)
            // `%5.1f`: the double's own value rounded half to even, which a fused product decides exactly.
            let percent = fraction * 100
            var tenths = Int((percent * 10).rounded(.down))
            let excess = (-(Double(tenths) + 0.5)).addingProduct(percent, 10)
            if excess > 0 || (excess == 0 && tenths & 1 == 1) { tenths += 1 }
            output.append(asciiDecimal: tenths / 10, minimumWidth: 3, fill: 0x20)
            output.append(0x2E)
            output.append(asciiDecimal: tenths % 10)
            output.append(0x25)
        }
        previous = point
        previousTime = now
        return !output.isEmpty
    }

    /// The newline after a bar that was shown.
    public mutating func finish() -> Bool {
        output.removeAll(keepingCapacity: true)
        if calls != 0 { output.append(0x0A) }
        return calls != 0
    }

    /// The size unknown: `-=O=-` going back and forth under four `#`.
    private mutating func fly(moved: Bool) {
        let check = width - 2
        output.append(0x0D)
        for _ in 0..<width { output.append(0x20) }
        for (offset, byte) in "-=O=-".utf8.enumerated() { output[position + 1 + offset] = byte }
        for phase in 0..<4 {
            let angle = Double((tick + 5 * phase) % 200) / 200 * 2 * 3.1415
            output[Int(sin(angle) * 500_000 + 500_000) / (1_000_000 / check) + 1] = 0x23
        }
        tick = (tick + 2) % 200
        if moved { position += move }
        if position >= width - 6 {
            move = -1
            position = width - 6
        } else if position < 0 {
            move = 1
            position = 0
        }
    }
}
