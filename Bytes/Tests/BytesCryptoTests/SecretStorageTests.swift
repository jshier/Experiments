import Bytes
import BytesCrypto
import Testing

/// Words no memory has by accident.
private typealias Pattern = InlineArray<8, UInt64>
private let word: UInt64 = 0xA5C3_1E87_5A3C_E178

private func patternCount(at address: UnsafeRawPointer) -> Int {
    (0..<8).count { address.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) == word }
}

@Suite struct SecretStorageTests {
    /// Something that keeps a secret, as a reader does.
    private struct Holder: ~Copyable {
        var before = 1
        var cell: SecretCell<Pattern>
        var optional: SecretCell<Pattern?>
        var after = 2
    }

    @Test func theCellIsReadAndChangedInPlace() {
        var holder = Holder(cell: SecretCell(Pattern(repeating: 3)), optional: SecretCell(nil))
        holder.cell.value[2] = 7
        #expect(holder.cell.value[2] == 7 && holder.cell.value[1] == 3)
        #expect(holder.optional.value == nil)
        holder.optional.value = Pattern(repeating: 4)
        #expect(holder.optional.value?[7] == 4)
        holder.optional.value![7] = 5
        #expect(holder.optional.value?[7] == 5)
        #expect(holder.before == 1 && holder.after == 2)
        holder.cell.clear()
        #expect((0..<8).allSatisfy { holder.cell.value[$0] == 0 })
        holder.optional.clear()
        #expect(holder.optional.value == nil)
    }

    /// The memory stays the test's: a holder made in it and destroyed leaves nothing there.
    @Test func theCellIsClearedWithItsOwner() {
        let memory = UnsafeMutablePointer<Holder>.allocate(capacity: 1)
        defer { memory.deallocate() }
        for isCleared in [false, true] {
            memory.initialize(to: Holder(cell: SecretCell(Pattern(repeating: word)), optional: SecretCell(Pattern(repeating: word))))
            let cell = withUnsafePointer(to: &memory.pointee.cell.value) { UnsafeRawPointer($0) }
            let optional = withUnsafePointer(to: &memory.pointee.optional.value) { UnsafeRawPointer($0) }
            #expect(patternCount(at: cell) == 8 && patternCount(at: optional) == 8)
            if isCleared {
                memory.pointee.optional.clear()
                #expect(patternCount(at: optional) == 0 && patternCount(at: cell) == 8)
                #expect(memory.pointee.optional.value == nil)
            }
            memory.deinitialize(count: 1)
            #expect(patternCount(at: cell) == 0 && patternCount(at: optional) == 0)
        }
    }

    @Test func theCellIsClearedWhenItsOwnerIsReplaced() {
        final class Owner {
            var holder: Holder?
        }
        let owner = Owner()
        owner.holder = Holder(cell: SecretCell(Pattern(repeating: word)), optional: SecretCell(nil))
        let address = withUnsafePointer(to: &owner.holder!.cell.value) { UnsafeRawPointer($0) }
        #expect(patternCount(at: address) == 8)
        owner.holder = nil
        #expect(patternCount(at: address) == 0)
    }

    @Test func theBoxKeepsItsValue() {
        let box = SecretBox(Pattern(repeating: 9)), other = box
        #expect(other.value[3] == 9 && box === other)
    }

    @Test func secretBytesCompare() {
        let a = SecretBytes(copying: [1, 2, 3].span.bytes), b = SecretBytes(copying: [1, 2, 3].span.bytes)
        #expect(a == b && a == a)
        #expect(a != SecretBytes(copying: [1, 2, 4].span.bytes))
        #expect(a != SecretBytes(copying: [1, 2].span.bytes))
        #expect(SecretBytes(copying: RawSpan()) == SecretBytes(copying: RawSpan()))
    }

    private struct Failure: Error, Equatable {}

    @inline(never) private static func leavesPattern() -> UInt {
        var pattern = InlineArray<64, UInt64>(repeating: word)
        return withUnsafeMutableBytes(of: &pattern) { UInt(bitPattern: $0.baseAddress!) }
    }

    /// What a function that returned kept on the stack, gone: also after an error.
    @Test func theDeadStackIsErased() {
        var address: UInt = 0
        let result = erasingDeadStack { () -> Int in
            address = Self.leavesPattern()
            return 5
        }
        #expect(result == 5)
        #expect(patternCount(at: UnsafeRawPointer(bitPattern: address)!) == 0)
        #expect(throws: Failure()) {
            try erasingDeadStack { () throws(Failure) -> Int in
                address = Self.leavesPattern()
                throw Failure()
            }
        }
    }
}
