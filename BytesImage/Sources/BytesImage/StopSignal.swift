//
//  StopSignal.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

internal import Synchronization

/// Says to a decoder at work on another thread that nobody wants the image any more.
package final class StopSignal: Sendable {
    /// How many times it may be looked at before it says to stop; the highest number for ever.
    private let remaining: Atomic<Int>

    /// - Parameter count: For tests: it says to stop when it has been looked at so often.
    package init(afterChecks count: Int = .max) { remaining = Atomic(count) }

    package var isStopped: Bool {
        let count = remaining.load(ordering: .relaxed)
        if count == .max { return false }
        if count > 0 { remaining.subtract(1, ordering: .relaxed) }
        return count <= 0
    }

    package func stop() { remaining.store(0, ordering: .relaxed) }
}
