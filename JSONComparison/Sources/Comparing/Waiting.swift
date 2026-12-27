import Foundation
import Synchronization

/// What an async function returns, for a contestant.
public func wait(_ body: @escaping @Sendable () async -> UInt64) -> UInt64 {
    let isDone = DispatchSemaphore(value: 0), result = Mutex<UInt64>(0)
    Task.detached {
        let value = await body()
        result.withLock { $0 = value }
        isDone.signal()
    }
    isDone.wait()
    return result.withLock { $0 }
}

private nonisolated(unsafe) var last: (name: String, bytes: [UInt8]) = ("", [])

/// A text as an array, which tasks can share: copied once, and not in each round.
public func kept(_ text: borrowing Text) -> [UInt8] {
    if last.name != text.name { last = (text.name, [UInt8](text.data)) }
    return last.bytes
}
