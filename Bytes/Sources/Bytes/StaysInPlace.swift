/// A stored property of this type keeps the noncopyable structure that has it where it is: no copy is made of its memory to call a method on it.
///
/// Swift 6.4 calls a nonmutating method of a structure it could load whole (every stored property of a kind it knows) with a copy of all its bytes, on the
/// stack, where the structure is a class's property, a `borrowing` parameter, or `self` in a mutating method: a connection of 7 KB is copied to answer
/// `isEmpty`. One with an existential in it, which this has, can't be loaded, so its address is passed. It takes 40 bytes, and for a small structure
/// it's a loss: it's for those of a few hundred bytes and up that are asked much.
///
/// ```swift
/// public struct Connection: ~Copyable {
///     private let staysInPlace = StaysInPlace()
/// ```
public struct StaysInPlace: Sendable {
    /// Never anything: its kind is what matters.
    // swiftformat:disable:next redundantParens
    @usableFromInline let nothing: (any Sendable)?

    @inlinable public init() { nothing = nil }
}
