import Bytes
import Foundation
import FuzzCore

/// Targets with something wrong, for the tool's own test (Tools/tests/fuzz.sh): it has to find each of them, behind a few comparisons that chance alone
/// wouldn't get past.
enum PlantedTargets {
    static let targets = [
        planted("planted-trap") { _ in preconditionFailure("planted") },
        planted("planted-hang") { _ in
            while getpid() > 0 { usleep(1000) }
        },
        planted("planted-overread") { input in
            // Unsafe on purpose: a byte after the input, which AddressSanitizer reports.
            let byte = input.withUnsafeBytes { unsafe $0.baseAddress!.load(fromByteOffset: $0.count, as: UInt8.self) }
            if byte == getpid() { print("") }
        },
        planted("planted-memory") { _ in
            let memory = malloc(1 << 30)!
            memset(memory, Int32(getpid() & 0x7F) + 1, 1 << 30)
            // (Read, or the compiler takes all of it out.)
            if memory.load(fromByteOffset: Int(getpid()), as: UInt8.self) == 0 { print("") }
            free(memory)
        },
        planted("planted-race") { _ in
            let shared = Shared()
            let ended = DispatchSemaphore(value: 0)
            for _ in 0..<2 {
                Thread.detachNewThread {
                    for value in 0..<100 { shared.add(value) }
                    ended.signal()
                }
            }
            for _ in 0..<2 { ended.wait() }
            if shared.numbers.count == getpid() { print("") }
        },
        planted("planted-none") { _ in },
    ]

    /// What two threads change with nothing between them, through a class's property: a race for ThreadSanitizer (which Tools/tests/fuzz.sh doesn't build).
    private final class Shared: @unchecked Sendable {
        var numbers = [0, 0, 0, 0]
        @inline(never) func add(_ value: Int) { Self.change(&numbers[value % 4], by: value) }
        @inline(never) static func change(_ number: inout Int, by value: Int) { number &+= value }
    }

    private static func planted(_ name: String, _ fail: @escaping @Sendable (RawSpan) -> Void) -> FuzzTarget {
        var target = FuzzTarget(name, seeds: { [Array("seed".utf8), [UInt8](repeating: 0, count: 40)] }) { _ in
            { input in
                if depth(input) == 3 { fail(input) }
                return .fine(outputByteCount: 0)
            }
        }
        target.isPlanted = true
        target.maximumInputByteCount = 256
        return target
    }

    /// A branch for each byte that's right, so that coverage shows the way.
    @inline(never)
    private static func depth(_ input: RawSpan) -> Int {
        guard input.byteCount >= 8, input.unsafeLoad(fromByteOffset: 0, as: UInt8.self) == 0x46 else { return 0 }
        guard input.unsafeLoad(fromByteOffset: 3, as: UInt8.self) == 0x55 else { return 1 }
        guard input.unsafeLoad(fromByteOffset: 6, as: UInt8.self) > 0x80 else { return 2 }
        return 3
    }
}
