import Bytes
import Testing

struct HeapBlockTests {
    /// Says when it ends.
    private struct Value: ~Copyable {
        final class Ends {
            var count = 0
        }

        var number: Int
        let ends: Ends

        deinit { ends.count += 1 }
    }

    /// The value is changed where it is, and ends once: when it's released, or with the block, or when another takes its place.
    @Test func ends() {
        let ends = Value.Ends()
        do {
            var block = HeapBlock(Value(number: 1, ends: ends))
            let isEmpty = block.isEmpty
            #expect(!isEmpty)
            block.value.number += 1
            let number = block.value.number
            #expect(number == 2)
            block.release()
            let isEmptyThen = block.isEmpty
            #expect(isEmptyThen)
            #expect(ends.count == 1)
            block.release()
            #expect(ends.count == 1)
            block = HeapBlock(Value(number: 3, ends: ends))
            block = HeapBlock(Value(number: 4, ends: ends))
            #expect(ends.count == 2)
            let last = block.value.number
            #expect(last == 4)
        }
        #expect(ends.count == 3)
        _ = HeapBlock<Value>()
        #expect(ends.count == 3)
    }

    @Test func size() { #expect(MemoryLayout<HeapBlock<Value>>.size == 8) }
}
