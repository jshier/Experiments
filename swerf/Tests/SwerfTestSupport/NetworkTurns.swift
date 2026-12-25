import Synchronization
package import Testing

/// Has only a few of the tests that move much over the loopback interface run at a time.
///
/// Dozens of them side by side use up the kernel's network memory (`netstat -m`: "requests for memory denied"). Then it drops what it's given, handshakes of
/// connections among it, and a test waits for an answer that was lost. (Tests on threads of their own aren't held back by the cooperative pool.)
/// It goes before `.ownThreads`, so that the wait isn't part of a test's time.
package struct NetworkTurns: SuiteTrait, TestTrait, TestScoping {
    private final class Turns: Sendable {
        let state: Mutex<(free: Int, waiting: [CheckedContinuation<Void, Never>])>
        init(_ count: Int) { state = Mutex((count, [])) }
    }

    private static let few = Turns(4), many = Turns(16)

    /// Whether the tests move little.
    let isLight: Bool
    private var turns: Turns { isLight ? Self.many : Self.few }

    package var isRecursive: Bool { true }

    @concurrent
    package func provideScope(for _: Test, testCase: Test.Case?, performing function: @concurrent @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { return try await function() }
        await withCheckedContinuation { continuation in
            let isFree = turns.state.withLock { turns in
                if turns.free > 0 { turns.free -= 1 } else {
                    turns.waiting.append(continuation)
                    return false
                }
                return true
            }
            if isFree { continuation.resume() }
        }
        defer {
            // (A turn goes from hand to hand.)
            let next = turns.state.withLock { turns -> CheckedContinuation<Void, Never>? in
                if turns.waiting.isEmpty { turns.free += 1 } else { return turns.waiting.removeFirst() }
                return nil
            }
            next?.resume()
        }
        try await function()
    }
}

package extension Trait where Self == NetworkTurns {
    /// A few at a time.
    static var networkTurns: Self { Self(isLight: false) }

    /// The same for those that move little, and mostly wait: more at a time.
    static var lightNetworkTurns: Self { Self(isLight: true) }
}
