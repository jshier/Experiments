import BytesTestSupport
import NativeArchives
import Testing

/// Link resolution against the algorithm it replaced (sources copied into arrays, the path resolved in a growing
/// array), kept here as the reference: random link graphs with `..`, `.`, empty components, trailing `/` targets,
/// absolute targets, loops, chains near the hop limit, and paths near 1,023 bytes; every outcome and trace compared.
@Suite struct LinkResolutionDifferentialTests {
    /// The replaced algorithm, over the resolver's claims (`claim(of:)`) and its catalog's links.
    struct Reference {
        let resolver: LinkResolver

        func resolve(_ sources: [[UInt8]], hops startingHops: Int, followingLast: Bool) -> String {
            var firstLink: [UInt8]?
            var stack: [(bytes: [UInt8], offset: Int)] = sources.reversed().map { ($0, 0) }
            var resolved: [UInt8] = []
            var starts: [Int] = []
            var hops = startingHops
            var found: (entry: Int, isFolder: Bool)?
            func describe(_ outcome: String) -> String {
                "\(outcome) link=\(firstLink.map { String(decoding: $0, as: UTF8.self) } ?? "-")"
            }
            while let component = Self.nextComponent(&stack) {
                if component.count == 1, component.first == 0x2E { continue }
                if component.count == 2, component.first == 0x2E, component.last == 0x2E {
                    guard let start = starts.popLast() else { return describe("failed") }
                    resolved.removeSubrange(start...)
                    found = resolved.isEmpty ? nil : resolver.claim(of: resolved)
                    continue
                }
                let start = resolved.count
                if !resolved.isEmpty { resolved.append(0x2F) }
                resolved.append(contentsOf: component)
                guard resolved.count <= 1023 else { return describe("failed") }
                guard let claim = resolver.claim(of: resolved) else { return describe("unclaimed \(Self.text(resolved))") }
                found = claim
                if claim.isFolder {
                    starts.append(start)
                    continue
                }
                let last = stack.allSatisfy { source in source.bytes[source.offset...].allSatisfy { $0 == 0x2F } }
                if resolver.catalog.kinds[claim.entry] == .symbolicLink, followingLast || !last {
                    hops += 1
                    if firstLink == nil { firstLink = resolved }
                    guard hops <= 32, let target = resolver.catalog[claim.entry].linkTarget, target.count > 0, target.count <= 1023 else {
                        return describe("failed")
                    }
                    var bytes = target.bytes.withUnsafeBytes { Array($0) }
                    if bytes.last == 0x2F { bytes.append(0x2E) }
                    guard bytes.first != 0x2F else { return describe("failed") }
                    resolved.removeSubrange(start...)
                    found = resolved.isEmpty ? nil : resolver.claim(of: resolved)
                    stack.append((bytes, 0))
                    continue
                }
                guard last else { return describe("failed") }
            }
            guard !resolved.isEmpty, let found else { return describe("failed") }
            let path = Self.text(resolved)
            if found.entry < 0 { return describe("implied \(path) folder") }
            return describe("entry \(found.entry) followed=\(hops > startingHops) \(path)\(found.isFolder ? " folder" : "")")
        }

        static func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

        static func nextComponent(_ stack: inout [(bytes: [UInt8], offset: Int)]) -> ArraySlice<UInt8>? {
            while let top = stack.last {
                var start = top.offset
                while start < top.bytes.count, top.bytes[start] == 0x2F {
                    start += 1
                }
                guard start < top.bytes.count else {
                    stack.removeLast()
                    continue
                }
                let end = top.bytes[start...].firstIndex(of: 0x2F) ?? top.bytes.count
                stack[stack.count - 1].offset = end
                return top.bytes[start..<end]
            }
            return nil
        }

        /// What the resolver's `resolutionDescription(ofLink:)` resolves: the link's target from its folder.
        func resolve(link position: Int) -> String? {
            guard let target = resolver.catalog[position].linkTarget, target.count > 0, target.count <= 1023 else { return nil }
            var bytes = target.bytes.withUnsafeBytes { Array($0) }
            guard bytes.first != 0x2F else { return nil }
            if bytes.last == 0x2F { bytes.append(0x2E) }
            let name = resolver.catalog.path(at: position).bytes.withUnsafeBytes { Array($0) }
            let folder = name.lastIndex(of: 0x2F).map { Array(name[..<$0]) } ?? []
            return resolve([folder, bytes], hops: 1, followingLast: true)
        }
    }

    /// A random archive's names and links: few component names (so paths collide and links land), some long ones
    /// (paths near 1,023 bytes), a non-ASCII one in both normalization forms.
    struct Generator {
        var random: SplitMix64
        static let names = ["a", "b", "c", "d", "caf\u{E9}", "cafe\u{301}", String(repeating: "L", count: 250), String(repeating: "M", count: 120)]

        mutating func pick(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &random) }

        mutating func name(depth: ClosedRange<Int>) -> String {
            (0..<pick(depth)).map { _ in Self.names[pick(0...(Self.names.count - 1))] }.joined(separator: "/")
        }

        /// A path or target: names, `..`, `.`, empty components, and a trailing or leading `/` now and then.
        mutating func path(maximum: Int) -> String {
            var parts: [String] = []
            for _ in 0..<pick(1...maximum) {
                switch pick(0...9) {
                case 0, 1: parts.append("..")
                case 2: parts.append(".")
                case 3: parts.append("")
                default: parts.append(Self.names[pick(0...(Self.names.count - 1))])
                }
            }
            var text = parts.joined(separator: "/")
            if pick(0...5) == 0 { text += "/" }
            if pick(0...30) == 0 { text = "/" + text }
            return text
        }
    }

    static func catalog(seed: UInt64) -> ArchiveCatalog {
        var generator = Generator(random: SplitMix64(seed: seed))
        var catalog = ArchiveCatalog()
        func add(_ name: String, _ kind: ArchiveItem.Kind, _ target: String? = nil) {
            catalog.append(
                name: Array(name.utf8), kind: kind, size: 1, storedSize: nil, modificationTime: nil, mode: nil,
                linkTarget: target.map { Array($0.utf8) }, isEncrypted: false, location: ArchiveItem.Location(primary: catalog.count)
            )
        }
        for _ in 0..<generator.pick(5...40) {
            let name = generator.name(depth: 1...4)
            switch generator.pick(0...9) {
            case 0, 1, 2: add(name, .directory)
            case 3, 4, 5, 6: add(name, .symbolicLink, generator.path(maximum: 6))
            case 7: add(name, .hardLink, generator.name(depth: 1...3))
            default: add(name, .file)
            }
        }
        // A chain around the hop limit, and a target up to 1,023 bytes or just past.
        let chain = generator.pick(28...36)
        for n in 0..<chain {
            add("chain\(n)", .symbolicLink, n == chain - 1 ? "a" : "chain\(n + 1)")
        }
        let long = String(repeating: "\(Generator.names[6])/", count: 4) + Generator.names[7]
        add("long", .symbolicLink, String(long.prefix(1023 + generator.pick(-2...1))))
        add("deep", .symbolicLink, long + "/..")
        return catalog
    }

    /// Every query: random paths (each following its last link and not), the long ones, and every link's target.
    static func check(seed: UInt64) {
        let catalog = catalog(seed: seed)
        let resolver = LinkResolver(catalog)
        let reference = Reference(resolver: resolver)
        var generator = Generator(random: SplitMix64(seed: seed ^ 0x5DEE_CE66))
        var queries = (0..<60).map { _ in generator.path(maximum: 8) }
        queries += ["chain0", "chain1", "chain4", "chain0/", "long", "long/x", "deep", "deep/..", "a/../../a"]
        queries += catalog.indices.map { catalog.path(at: $0).description + (generator.pick(0...2) == 0 ? "/" : "") }
        for query in queries {
            let path = ArchivePath(query)
            guard path.count > 0, path.count <= 1023 else { continue }
            let bytes = path.bytes.withUnsafeBytes { Array($0) }
            for followingLast in [true, false] {
                let expected = reference.resolve([bytes], hops: 0, followingLast: followingLast)
                let found = resolver.resolutionDescription(of: path, followingLast: followingLast)
                #expect(found == expected, "seed \(seed): \(query.debugDescription) followingLast \(followingLast)")
            }
        }
        for position in catalog.indices where catalog.kinds[position] == .symbolicLink {
            #expect(resolver.resolutionDescription(ofLink: position) == reference.resolve(link: position), "seed \(seed): link \(catalog.path(at: position))")
        }
    }

    @Test func randomGraphs() {
        for seed in UInt64(0)..<100 {
            Self.check(seed: seed)
        }
    }
}
