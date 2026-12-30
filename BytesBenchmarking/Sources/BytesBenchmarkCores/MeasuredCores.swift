//
//  MeasuredCores.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import BytesAsync

/// The machine that a counted row describes to what it measures: `resources` for the options, `suffix` for its name.
///
/// Allocations of an expansion follow its tasks (a buffer or two and a frame for each), and its tasks follow the cores. So one limit can't hold for one task and for
/// several, nor for several on every Mac. Each row is there up to three times:
///
/// | Row | Describes | Its limit |
/// |---|---|---|
/// | `NAME-serial` | one core: one task decodes, one writes | The code's own cost. The same on every Mac: any growth is a regression |
/// | `NAME-8P2E` | 8 performance and 2 efficiency cores, on every Mac | Several tasks' cost, comparable between Macs: as many tasks everywhere, though how many of them run at once, and so a few allocations, is still up to the Mac: the limit is an M3 Ultra's where an M1 Max's count is within 8 of it, else the latter's |
/// | `NAME` | the Mac it runs on | **Relative to its width**: the limit is one of a Mac with ``limitCores`` cores, and each core more allows ``tolerance(_:perCore:)``'s `perCore` more |
///
/// So a row without a suffix that needs more on a wider Mac isn't a failure, and passes there; on a narrower one it has room to spare. Look at the `-serial` row first: if that
/// one is over its limit, the code allocates more; if only the others are, the tasks do. Record limits (`thresholds update`) of rows without a suffix only on a Mac with ``limitCores`` cores, or
/// change that number with all of them.
public enum MeasuredCores: CaseIterable, Sendable {
    case one, eightAndTwo, current

    /// The cores of the Mac that the limits of ``current``'s rows were recorded on (an M1 Max, 2026-12-29).
    public static let limitCores = 10

    public var suffix: String {
        switch self {
        case .one: "-serial"
        case .eightAndTwo: "-8P2E"
        case .current: ""
        }
    }

    /// Only the workers follow it: the hardware, the system, and so the times are this Mac's.
    public var resources: SystemResources {
        switch self {
        case .one: SystemResources(coreLevels: [.init(.performance, count: 1, clusterCores: 1)], memory: 64 << 30)
        case .eightAndTwo: SystemResources(coreLevels: [.init(.performance, count: 8, clusterCores: 4), .init(.efficiency, count: 2)], memory: 64 << 30)
        case .current: .current
        }
    }

    /// The described rows are for their counts, not their times.
    public func iterations(_ current: Int) -> Int { self == .current ? current : min(3, current) }

    /// How far from its limit a row's count may be: `base` for one core. Several cores' counts also vary by how many of the tasks get to run before the work is gone, more so on a busy Mac: one allocation for each of
    /// ``limitCores`` more. And ``current`` on a Mac with more cores than that may have `perCore` for each of those.
    public func tolerance(_ base: Int, perCore: Int) -> Int {
        switch self {
        case .one: base
        case .eightAndTwo: base + Self.limitCores
        case .current: base + Self.limitCores + perCore * max(0, SystemResources.current.cores - Self.limitCores)
        }
    }
}
