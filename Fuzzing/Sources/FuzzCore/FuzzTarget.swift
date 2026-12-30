import Bytes

/// What a target makes of an input.
public enum FuzzOutcome: Sendable {
    /// Nothing is wrong: the input was decoded or refused. `outputByteCount` is what it made, which its time and memory are judged by.
    case fine(outputByteCount: Int)
    /// Two answers that should be the same aren't, or something else that must hold doesn't. Digits don't count when findings are compared.
    case wrong(String)
}

/// Something to fuzz.
public struct FuzzTarget: Sendable {
    public typealias Body = (_ input: RawSpan) -> FuzzOutcome

    public var name: String
    /// Whether it runs on several threads: these are worth a run with ThreadSanitizer too.
    public var isParallel = false
    /// Whether it's one that fails on purpose, for the tool's own test: never listed.
    public var isPlanted = false
    public var maximumInputByteCount = 64 << 10
    /// What inputs are made of, beside what mutations find by chance.
    public var dictionary: [[UInt8]] = []
    /// The memory an input may take whatever its size: windows and models.
    public var baseMemory = 256 << 20
    /// The processor time it may take whatever its size.
    public var baseSeconds = 2.0
    public var seeds: @Sendable () -> [[UInt8]]
    /// Makes the input's checksums right again.
    public var repair: (@Sendable (inout [UInt8]) -> Void)?
    /// Makes the function that runs inputs, in the worker, with a folder that's its own to write to.
    public var makeBody: @Sendable (_ folder: String) -> Body

    public init(
        _ name: String, seeds: @escaping @Sendable () -> [[UInt8]], repair: (@Sendable (inout [UInt8]) -> Void)? = nil,
        makeBody: @escaping @Sendable (_ folder: String) -> Body
    ) {
        self.name = name
        self.seeds = seeds
        self.repair = repair
        self.makeBody = makeBody
    }
}
