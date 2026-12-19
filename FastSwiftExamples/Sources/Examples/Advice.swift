import Foundation
import NativeISO8601

// MARK: Array.contains vs Set.contains

/// How many of `keys` are in `array`: a linear search per key.
@inline(never)
public func hitsInArray(_ array: [Int], _ keys: [Int]) -> Int {
    var hits = 0
    for key in keys where array.contains(key) { hits += 1 }
    return hits
}

/// How many of `keys` are in `set`: a hash lookup per key.
@inline(never)
public func hitsInSet(_ set: Set<Int>, _ keys: [Int]) -> Int {
    var hits = 0
    for key in keys where set.contains(key) { hits += 1 }
    return hits
}

// MARK: append, with and without reserveCapacity

@inline(never)
public func appendCounting(_ count: Int) -> [Int] {
    var values: [Int] = []
    for index in 0..<count { values.append(index) }
    return values
}

@inline(never)
public func appendReserved(_ count: Int) -> [Int] {
    var values: [Int] = []
    values.reserveCapacity(count)
    for index in 0..<count { values.append(index) }
    return values
}

// MARK: struct vs final class

public struct ParticleValue {
    public var identifier: Int
    public var weight: Int
    public var flags: Int
    public init(_ index: Int) { (identifier, weight, flags) = (index, index &* 3, index & 7) }
}

public final class ParticleObject {
    public var identifier: Int
    public var weight: Int
    public var flags: Int
    public init(_ index: Int) { (identifier, weight, flags) = (index, index &* 3, index & 7) }
}

public func makeValues(_ count: Int) -> [ParticleValue] { (0..<count).map(ParticleValue.init) }
public func makeObjects(_ count: Int) -> [ParticleObject] { (0..<count).map(ParticleObject.init) }

@inline(never)
public func totalWeight(_ values: [ParticleValue]) -> Int {
    var total = 0
    for value in values { total &+= value.weight }
    return total
}

@inline(never)
public func totalWeight(_ objects: [ParticleObject]) -> Int {
    var total = 0
    for object in objects { total &+= object.weight }
    return total
}

// MARK: non-final vs final method calls

/// A class a subclass overrides, and that is `open`, so the compiler can't know every subclass.
open class Stepper {
    public init() {}
    open func step(_ value: Int) -> Int { value ^ (value >> 3) &+ 0x9E37 }
}

public final class DoubleStepper: Stepper {
    override public func step(_ value: Int) -> Int { value ^ (value >> 5) &+ 0x79B9 }
}

public final class FinalStepper {
    public init() {}
    public func step(_ value: Int) -> Int { value ^ (value >> 3) &+ 0x9E37 }
}

@inline(never)
public func runDynamic(_ stepper: Stepper, _ count: Int) -> Int {
    var value = 1
    for _ in 0..<count { value = stepper.step(value) }
    return value
}

@inline(never)
public func runFinal(_ stepper: FinalStepper, _ count: Int) -> Int {
    var value = 1
    for _ in 0..<count { value = stepper.step(value) }
    return value
}

// MARK: ISO 8601 dates

@inline(never)
public func parseWithFormatter(_ formatter: ISO8601DateFormatter, _ strings: [String]) -> Double {
    var total = 0.0
    for string in strings { total += formatter.date(from: string)?.timeIntervalSince1970 ?? 0 }
    return total
}

@inline(never)
public func parseWithFormatStyle(_ strings: [String]) -> Double {
    var total = 0.0
    for string in strings { total += (try? Date(string, strategy: .iso8601))?.timeIntervalSince1970 ?? 0 }
    return total
}

@inline(never)
public func parseWithBytes(_ strings: [String]) -> Double {
    var total = 0.0
    for string in strings { total += (try? ISO8601.date(from: string))?.timeIntervalSince1970 ?? 0 }
    return total
}

// MARK: struct vs class, the variants that say what the difference is

/// A final class whose fields are `let`: reads need no exclusivity check.
public final class FrozenObject {
    public let identifier: Int
    public let weight: Int
    public let flags: Int
    public init(_ index: Int) { (identifier, weight, flags) = (index, index &* 3, index & 7) }
}

public func makeFrozenObjects(_ count: Int) -> [FrozenObject] { (0..<count).map(FrozenObject.init) }

/// `objects` in a fixed pseudo-random order, so the loop visits the heap out of allocation order.
public func shuffled(_ objects: [ParticleObject]) -> [ParticleObject] {
    var state: UInt64 = 99
    var result = objects
    for index in stride(from: result.count - 1, to: 0, by: -1) {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        result.swapAt(index, Int(state >> 33) % (index + 1))
    }
    return result
}

@inline(never)
public func totalWeight(_ objects: [FrozenObject]) -> Int {
    var total = 0
    for object in objects { total &+= object.weight }
    return total
}
