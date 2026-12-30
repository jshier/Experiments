internal import BytesSockets

/// `--limit-rate`, `-Y`, and `-y`: how fast a transfer may go, and how slowly.
public struct PacingOptions: Sendable, Equatable {
    /// Bytes a second, or 0 for no limit.
    public var maximumDownloadRate = 0, maximumUploadRate = 0
    /// A transfer that stays below this many bytes a second for ``slowSeconds`` ends; 0 for no such limit.
    public var minimumRate = 0
    public var slowSeconds = 0

    public init() {}

    /// Whether there's anything to watch.
    var isActive: Bool { holdsBack || endsSlowOnes }
    /// Whether it's made to wait once it's been too fast.
    var holdsBack: Bool { maximumDownloadRate > 0 || maximumUploadRate > 0 }
    /// Whether it ends once it's been too slow.
    var endsSlowOnes: Bool { minimumRate > 0 && slowSeconds > 0 }
}

/// How much of what a request sent has arrived, looked at now and then, from the first look on.
package struct Arrival: Sendable {
    private var base: Int?, position = 0, uploaded = 0, count = 0, wasAllGone = false

    package init() {}

    /// Over TCP: what a connection sends arrives in order, so what's before a request's bytes is on their way, and counts too; what others send after them doesn't.
    ///
    /// - Parameters:
    ///   - acknowledged: How many bytes of the connection's have arrived.
    ///   - sent: How many it has sent.
    ///   - uploaded: How many of the body's were handed on.
    ///   - isAllGone: Whether none of those wait to be sent.
    /// - Returns: How many have since the first look, as far as this request's last.
    package mutating func didArrive(_ acknowledged: Int, of sent: Int, uploaded: Int, isAllGone: Bool) -> Int {
        // (The last of them went since the look before, at the latest.)
        if base == nil || uploaded != self.uploaded || !isAllGone || !wasAllGone { (position, self.uploaded) = (sent, uploaded) }
        wasAllGone = isAllGone
        base = base ?? acknowledged
        count = Swift.max(count, Swift.min(acknowledged, position) &- base!)
        return count
    }

    /// Over QUIC, which knows it of each stream; `nil` from one that's over.
    package mutating func didArrive(_ byteCount: Int?) -> Int {
        count = Swift.max(count, byteCount ?? 0)
        return count
    }
}

/// Holds one request's transfer to its ``PacingOptions``. It's told the time, and never waits itself.
package struct Pacing: Sendable {
    let options: PacingOptions
    private let started: UInt64
    /// The last seconds' totals, by which curl judges the speed: over five of them at most.
    private var samples = InlineArray<6, (byteCount: Int, time: UInt64)>(repeating: (0, 0))
    private var sampleCount = 1
    /// What has arrived of its request, for a client that goes by that.
    package var arrival = Arrival()
    /// Since when it's been too slow, or 0.
    private var slowSince: UInt64 = 0

    package init(_ options: PacingOptions, started: UInt64) {
        self.options = options
        self.started = started
        samples[0] = (0, started)
    }

    /// How many nanoseconds to do nothing for, so that what's been transferred is no more than the limit allows.
    package func delay(downloaded: Int, uploaded: Int, now: UInt64) -> UInt64 {
        let due = Swift.max(Self.time(downloaded, options.maximumDownloadRate), Self.time(uploaded, options.maximumUploadRate))
        let elapsed = now > started ? now &- started : 0
        return due > elapsed ? due &- elapsed : 0
    }

    /// How long `byteCount` bytes take at `rate`: centuries at most.
    private static func time(_ byteCount: Int, _ rate: Int) -> UInt64 {
        guard rate > 0, byteCount > 0 else { return 0 }
        let (high, low) = UInt64(byteCount).multipliedFullWidth(by: 1_000_000_000), divisor = UInt64(rate)
        guard high < divisor else { return .max / 2 }
        return Swift.min(divisor.dividingFullWidth((high, low)).quotient, .max / 2)
    }

    /// Notes how far the transfer is, once a second.
    ///
    /// - Returns: Whether it's been too slow for too long.
    package mutating func isTooSlow(byteCount: Int, now: UInt64) -> Bool {
        guard options.minimumRate > 0, options.slowSeconds > 0 else { return false }
        var latest = (sampleCount &- 1) % 6
        guard now >= samples[latest].time &+ 1_000_000_000 else { return false }
        latest = sampleCount % 6
        samples[latest] = (byteCount, now)
        sampleCount &+= 1
        let oldest = sampleCount <= 6 ? 0 : sampleCount % 6
        let milliseconds = Swift.max((now &- samples[oldest].time) / 1_000_000, 1)
        // (In thousandths: a byte a second is a speed too.)
        let speed = Double(byteCount &- samples[oldest].byteCount) * 1000 / Double(milliseconds)
        guard speed < Double(options.minimumRate) else {
            slowSince = 0
            return false
        }
        if slowSince == 0 { slowSince = now }
        return now &- slowSince >= UInt64(options.slowSeconds) &* 1_000_000_000
    }

    /// Has so many nanoseconds, which have just passed, count for no speed: nothing was wanted.
    package mutating func leaveOut(_ duration: UInt64) {
        for index in 0..<Swift.min(sampleCount, 6) { samples[index].time &+= duration }
        if slowSince > 0 { slowSince &+= duration }
    }

    var slownessError: TransferError {
        TransferError(.timedOut, "Operation too slow. Less than \(options.minimumRate) bytes/sec transferred the last \(options.slowSeconds) seconds")
    }
}

extension Client {
    /// Tells whoever watches how far the transfer is, and keeps it to its speed.
    ///
    /// - Parameter session: HTTP/3's: it has datagrams to acknowledge and timers to keep while the rest waits.
    func watch(
        _ info: TransferInfo, _ deadline: Deadline, session: QUICSession? = nil, handler: inout some TransferObserver & ~Copyable
    ) throws(ExchangeFailure) {
        do { try handler.progress(info) } catch { throw .transfer(error) }
        guard pacing != nil else { return }
        while true {
            let time = now()
            if pacing!.isTooSlow(byteCount: info.downloaded &+ info.uploaded, now: time) { throw .transfer(pacing!.slownessError) }
            let delay = pacing!.delay(downloaded: info.downloaded, uploaded: info.uploaded, now: time)
            // (The caller looks at the deadline.)
            guard delay > 0, deadline.isNone || time < deadline.time else { return }
            // A second at most, for the meter.
            let wake = deadline.earlier(Deadline(time: time &+ Swift.min(delay, 1_000_000_000)))
            if let session {
                do { _ = try session.step(until: wake) } catch { throw .socket(error) }
            } else {
                // (No descriptor: only the time.)
                _ = waitUntilReady(-1, for: 0, wake)
            }
            if now() >= time &+ 1_000_000_000 { do { try handler.progress(info) } catch { throw .transfer(error) } }
        }
    }
}
