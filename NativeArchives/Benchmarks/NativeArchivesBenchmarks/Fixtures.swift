import Benchmark
import BytesTestSupport
import NativeArchives

// What keeps a run short (as BytesCompression's `Fixtures.swift`): every benchmark process runs the whole registration
// closure, so registering makes only names and `Lazy` values, and a benchmark's `setup` makes its fixture and runs its
// operation once, checking the result, before it's measured.

/// A value made on first use (by the one benchmark a process runs, on one thread).
final class Lazy<Value>: @unchecked Sendable {
    private var make: (() -> Value)?
    private var made: Value?

    init(_ make: @escaping () -> Value) { self.make = make }

    var value: Value {
        if let made { return made }
        let value = make!()
        made = value
        make = nil
        return value
    }
}

/// Registers `name`: `run` once per iteration on the fixture. Setup makes the fixture, runs `run` once, and checks its
/// result with `check`.
func register<F, R>(
    _ name: String, configuration: Benchmark.Configuration, _ fixture: Lazy<F>, check: @escaping @Sendable (F, R) -> Bool = { _, _ in true },
    _ run: @escaping @Sendable (F) -> R
) {
    Benchmark(name, configuration: configuration) { benchmark in
        let fixture = fixture.value
        for _ in benchmark.scaledIterations {
            blackHole(run(fixture))
        }
    } setup: {
        let fixture = fixture.value
        precondition(check(fixture, run(fixture)), "\(name): wrong result")
    }
}

/// Names packed in one arena: each name's end.
struct Names {
    let arena: [UInt8]
    let ends: [Int]

    var count: Int { ends.count }

    func name(_ index: Int) -> ArraySlice<UInt8> {
        arena[(index == 0 ? 0 : ends[index - 1])..<ends[index]]
    }
}

/// 170 K names shaped like Xcode.app's tree, from a fixed seed (the generator `~/Scratch/inspect-glob.noindex`'s glob
/// benchmarks use): SDK headers, frameworks, toolchain modules, shared frameworks' resources.
enum XcodeNames {
    static let platforms = ["MacOSX", "iPhoneOS", "iPhoneSimulator", "AppleTVOS", "AppleTVSimulator", "WatchOS",
                            "WatchSimulator", "XROS", "XRSimulator", "DriverKit"]
    static let frameworks = ["Foundation", "CoreData", "AppKit", "UIKit", "Metal", "AVFoundation", "CoreImage",
                             "SwiftUI", "Network", "Security", "CoreML", "Vision", "WebKit", "GameKit", "MapKit"]
    static let includeDirectories = ["sys", "net", "netinet", "mach", "machine", "dispatch", "os", "libkern", "xpc",
                                     "objc", "simd", "arm", "c++/v1", "c++/v1/experimental", "c++/v1/__algorithm"]
    static let headerWords = ["types", "socket", "param", "time", "queue", "base", "object", "message", "vector",
                              "math", "atomic", "lock", "port", "task", "event", "io"]
    static let resourceExtensions = ["png", "plist", "strings", "nib", "car", "icns", "json", "xml"]

    static let sharedFrameworks = "Xcode.app/Contents/SharedFrameworks/"

    static func make(count: Int) -> Names {
        var generator = SplitMix64(seed: 0x5843_4F44_45)
        func pick<T>(_ items: [T]) -> T { items[Int(generator.next() % UInt64(items.count))] }
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        func word() -> String {
            String((0..<(3 + Int(generator.next() % 7))).map { _ in pick(letters) })
        }
        var arena: [UInt8] = []
        var ends: [Int] = []
        arena.reserveCapacity(count * 128)
        func add(_ name: String) {
            arena.append(contentsOf: name.utf8)
            ends.append(arena.count)
        }
        while ends.count < count {
            let roll = generator.next() % 100
            let platform = pick(platforms)
            let sdk = "Xcode.app/Contents/Developer/Platforms/\(platform).platform/Developer/SDKs/\(platform).sdk"
            switch roll {
            case 0..<35:
                add("\(sdk)/usr/include/\(pick(includeDirectories))/\(pick(headerWords))_\(word()).h")
            case 35..<55:
                let framework = "\(sdk)/System/Library/Frameworks/\(pick(frameworks)).framework"
                switch generator.next() % 4 {
                case 0: add("\(framework)/Headers/\(word()).h")
                case 1: add("\(framework)/Modules/\(word()).swiftmodule/arm64e-apple-macos.swiftinterface")
                case 2: add("\(framework)/\(word()).tbd")
                default: add("\(framework)/Modules/module.modulemap")
                }
            case 55..<57:
                add("\(sdk)/SDKSettings.\(generator.next() % 2 == 0 ? "json" : "plist")")
            case 57..<75:
                add("Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/\(word())/\(word()).swiftmodule")
            case 75..<90:
                add("\(sharedFrameworks)\(word()).framework/Versions/A/Resources/\(word()).\(pick(resourceExtensions))")
            default:
                add("Xcode.app/Contents/Resources/\(word()).\(pick(resourceExtensions))")
            }
        }
        return Names(arena: arena, ends: ends)
    }
}

extension ArchiveCatalog {
    /// A catalog of `names`, every entry a file (as a walk records them).
    static func make(_ names: Names) -> ArchiveCatalog {
        var catalog = ArchiveCatalog()
        catalog.append(names)
        return catalog
    }

    /// Appends every one of `names`, each a file.
    mutating func append(_ names: Names) {
        for index in 0..<names.count {
            append(
                name: names.name(index), kind: .file, size: 0, storedSize: nil, modificationTime: nil, mode: nil,
                linkTarget: [UInt8]?.none, isEncrypted: false, location: ArchiveItem.Location(primary: index)
            )
        }
    }
}
