public import FuzzCore

/// Everything that can be fuzzed.
public enum Targets {
    public static let all: [FuzzTarget] = Codecs.targets + ArchiveTargets.targets + JSONTargets.targets + PNGTargets.targets + PNGColorTargets.targets + ProtocolTargets.targets + PlantedTargets.targets

    /// The target of a name, or all whose names begin as `NAME*` does (planted ones aren't among them).
    public static func named(_ name: String) -> [FuzzTarget] {
        guard name.hasSuffix("*") else { return all.filter { $0.name == name } }
        return all.filter { !$0.isPlanted && $0.name.hasPrefix(name.dropLast()) }
    }
}
