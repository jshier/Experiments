/// The frames that carry nothing which a peer has sent and wasn't forgiven yet, on HTTP/2, HTTP/3, or WebSocket. Each connection says what bytes forgive, and what comes of
/// too many; time forgives the same on all.
@frozen @usableFromInline
package struct IdleFrames: Sendable {
    /// How many. (Connections lower it, never below 0.)
    @usableFromInline package var count = 0
    /// When time was last counted, since the clock's epoch. (A `Duration`, which is frozen; an `Instant` isn't, and one here would leave the whole connection's layout to
    /// be asked for at run time, by every function: `codegen-gates.tsv` has this.)
    @usableFromInline var lastTime: Duration?

    @inlinable package init() {}

    /// Counts one more: whether that's still no more than `maximum`.
    @inlinable @inline(__always)
    package mutating func count(upTo maximum: Int) -> Bool {
        count &+= 1
        return count <= maximum
    }

    /// Forgives one for each tenth of a second since the last call. The first only sets the clock; a time before the last one's changes nothing.
    package mutating func passTime(to now: ContinuousClock.Instant) {
        let now = ContinuousClock().systemEpoch.duration(to: now)
        guard let last = lastTime else { return lastTime = now }
        let tenth = Duration.milliseconds(100), elapsed = now - last
        guard elapsed >= tenth else { return }
        guard count > 0, elapsed < tenth * count else {
            // Everything's forgiven, and nothing is saved up.
            count = 0
            return lastTime = now
        }
        // (Fewer than `count`: no overflow. What's left of a tenth counts the next time.)
        let forgiven = Int(elapsed / tenth)
        count &-= forgiven
        lastTime = last + tenth * forgiven
    }
}
