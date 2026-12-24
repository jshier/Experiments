/// A value many copies of a structure share until one of them changes it: copying the structure retains one object, not every array in the value.
///
/// A transfer's options are copied for each transfer, and by each part of it, and hardly ever changed: there are some 40 arrays and references in them, in over
/// 1 KB. Reading borrows the value where it is.
@propertyWrapper
public struct Shared<Value: Sendable>: Sendable {
    @usableFromInline
    final class Storage: @unchecked Sendable {
        /// (Without the run-time's checks: two accesses only, both in `wrappedValue`, whose structure the compiler checks.)
        @usableFromInline
        @exclusivity(unchecked)
        var value: Value

        // Safe: nobody else has it yet.
        @inlinable init(_ value: Value) { unsafe self.value = value }
    }

    @usableFromInline var storage: Storage

    @inlinable public init(wrappedValue: Value) { storage = Storage(wrappedValue) }

    /// The same value, not a copy of it.
    @inlinable public init(projectedValue: Self) { self = projectedValue }

    @inlinable public var projectedValue: Self { self }

    public var wrappedValue: Value {
        // Safe: reading borrows this structure, whose storage is changed only while nobody else has it.
        @inlinable _read { yield unsafe storage.value }
        // Safe: the storage is this structure's alone here, and the structure is held for as long as the value is changed.
        @inlinable _modify {
            if !isKnownUniquelyReferenced(&storage) { storage = unsafe Storage(storage.value) }
            yield unsafe &storage.value
        }
    }
}

extension Shared: Equatable where Value: Equatable {
    /// (One object is equal to itself: nearly always all there is to compare.)
    @inlinable
    public static func ==(a: Self, b: Self) -> Bool { a.storage === b.storage || a.wrappedValue == b.wrappedValue }
}
