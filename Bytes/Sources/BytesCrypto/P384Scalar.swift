internal import Bytes

// P-384's scalars, integers mod the group order n: `Residue`'s arithmetic as it is (signing and verification make a few
// products of them), with inversion by divsteps in place of Fermat's 450 products (WideSafeGCD.swift).

/// An integer mod P-384's group order n in Montgomery form (aR mod n, R = 2³⁸⁴), always fully reduced.
package struct P384Scalar: ModularArithmetic {
    typealias Generic = Residue<6, P384OrderModulus>

    var generic: Generic

    @inline(__always)
    init(_ generic: Generic) {
        self.generic = generic
    }

    package static var byteCount: Int { 48 }
    package static var limbCount: Int { 6 }
    package static var zero: Self { @inline(__always) get { Self(.zero) } }
    package static var one: Self { @inline(__always) get { Self(.one) } }

    @inline(__always)
    package static func +(a: Self, b: Self) -> Self { Self(a.generic + b.generic) }
    @inline(__always)
    package static func -(a: Self, b: Self) -> Self { Self(a.generic - b.generic) }
    @inline(__always)
    package static func *(a: Self, b: Self) -> Self { Self(a.generic * b.generic) }

    package var squared: Self { @inline(__always) get { Self(generic.squared) } }
    package var doubled: Self { @inline(__always) get { Self(generic.doubled) } }
    package var negated: Self { @inline(__always) get { Self(generic.negated) } }
    package var zeroMask: UInt64 { @inline(__always) get { generic.zeroMask } }
    @inline(__always)
    package func equalMask(_ other: Self) -> UInt64 { generic.equalMask(other.generic) }
    @inline(__always)
    package static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self { Self(.select(a.generic, b.generic, mask: mask)) }

    /// self^exponent, the exponent public.
    package func power(_ exponent: InlineArray<6, UInt64>) -> Self { Self(generic.power(exponent)) }

    /// R³ mod n in Montgomery form's words: turns (aR)⁻¹ into a⁻¹R with one product.
    @inline(__always)
    static var rCubed: Self {
        Self(Generic(montgomeryWords: [0x302A_6FAF_377C_7677, 0x2A70_CB61_D268_94BC, 0x0C27_DDB8_BA8D_C4BA,
                                       0x5DBD_3F41_EDB4_8EB6, 0x16D0_8167_9522_617B, 0xD558_BFBC_B33C_33C6]))
    }

    /// The Montgomery form's words, as the inversion takes them.
    @inline(__always)
    private var words: InlineArray<9, UInt64> {
        let w = generic.words
        return [w[0], w[1], w[2], w[3], w[4], w[5], 0, 0, 0]
    }

    @inline(__always)
    private init(inverse w: InlineArray<9, UInt64>) {
        self = Self(Generic(montgomeryWords: [w[0], w[1], w[2], w[3], w[4], w[5]])) * Self.rCubed
    }

    /// self⁻¹ (0 for 0) by safegcd of the Montgomery words, then one product by R³. Constant time.
    package var inverted: Self { Self(inverse: WideSafeGCD<7, P384OrderInversion>.invert(words: words)) }

    /// self⁻¹ (0 for 0) by the variable-time safegcd: for public values only (ECDSA verification's s).
    package var invertedVariableTime: Self { Self(inverse: WideSafeGCD<7, P384OrderInversion>.invertVariableTime(words: words)) }

    package init?(bigEndian bytes: RawSpan) {
        guard let value = Generic(bigEndian: bytes) else { return nil }
        self.init(value)
    }

    package init(reducingBigEndian bytes: RawSpan) { self.init(Generic(reducingBigEndian: bytes)) }

    package func write(bigEndianTo output: inout MutableRawSpan, at offset: Int) { generic.write(bigEndianTo: &output, at: offset) }

    package init?(canonicalWords words: InlineArray<6, UInt64>) {
        guard let value = Generic(canonicalWords: words) else { return nil }
        self.init(value)
    }

    package var canonicalWords: InlineArray<6, UInt64> { generic.canonicalWords }
    package var isOdd: Bool { generic.isOdd }

    @unsafe @inline(__always)
    package init(storedLimbs limbs: UnsafePointer<UInt64>) {
        // Unsafe: the caller's six limbs at `limbs`, as the protocol requires.
        self.init(unsafe Generic(storedLimbs: limbs))
    }

    package func appendStoredLimbs(to limbs: inout [UInt64]) { generic.appendStoredLimbs(to: &limbs) }
}
