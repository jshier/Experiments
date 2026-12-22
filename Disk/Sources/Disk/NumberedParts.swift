#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The files a split file's parts are in, in order, and their sizes when they were found.
public struct SplitParts: Sendable, Hashable {
    /// The parts, first to last.
    public let paths: [FilePath]
    /// Each part's size in bytes.
    public let sizes: [Int]
    /// What the parts make, as a name beside them: `NAME.7z` for `NAME.7z.001`. No file need be there.
    public let wholePath: FilePath

    /// The whole's size in bytes.
    public var count: Int { sizes.reduce(0, +) }

    /// The first part before the last that's smaller than another: tools cut every part but the last to one size, so it was
    /// cut short (a download that stopped), or isn't this set's. Not proof by itself: `7zz -v10m -v20m` cuts such sets, so a
    /// format whose own sizes add up is right about them.
    public var shortPart: FilePath? {
        guard let largest = sizes.max() else { return nil }
        for index in sizes.indices.dropLast() where sizes[index] < largest {
            return paths[index]
        }
        return nil
    }

    /// When what the parts hold goes on past their end, the part that seems cut short: ``shortPart``, or the last when it's
    /// smaller than another, as only a set's last is (so none is missing after it). `nil`: the next one's missing, as
    /// ``NumberedParts/path(after:)`` names it.
    public var cutPart: FilePath? {
        if let shortPart { return shortPart }
        guard let largest = sizes.max(), let last = sizes.last, last < largest else { return nil }
        return paths.last
    }

    /// What's said of ``cutPart``, whatever the format.
    public static func cutPartMessage(_ path: String) -> String {
        "The set's volumes end before what's in them does: '\(path)', shorter than others, was cut short, or another was."
    }

    /// `what` (the structure an error is about), with ``cutPart`` as where the damage may be: a part cut short moves
    /// everything after it.
    public func explaining(_ what: String) -> String {
        cutPart.map { "\(what) (volume '\($0.string)' is shorter than others)" } ?? what
    }

    /// The first `count` parts.
    public func prefix(_ count: Int) -> SplitParts {
        SplitParts(paths: Array(paths[..<count]), sizes: Array(sizes[..<count]), wholePath: wholePath)
    }

    public init(paths: [FilePath], sizes: [Int], wholePath: FilePath) {
        self.paths = paths
        self.sizes = sizes
        self.wholePath = wholePath
    }
}

/// A name of a split file's part, `NAME.001`: a file cut into parts numbered from 1 with three digits or more, as 7-Zip
/// (`-v`), HJSplit, and `split` name them.
///
/// The number grows past its width (`NAME.999`, `NAME.1000`), as 7-Zip writes it. So a number without a leading zero
/// doesn't say how wide the first part's is: ``parts(beside:)`` looks for the narrowest.
public struct NumberedParts: Sendable, Hashable {
    /// The name without its number: `NAME.7z` of `NAME.7z.001`.
    public let wholeName: String
    /// The part's number.
    public let number: Int
    /// The digits the number is written with.
    let digits: Int
    /// Whether it starts with a zero: the set's numbers are then ``digits`` wide.
    private let isPadded: Bool

    /// The fewest digits a part's number has.
    static let minimumDigits = 3
    /// The most parts a set may have (as many as a million files of a byte each).
    static let maximumParts = 1_000_000

    /// The part `fileName` names: `nil` unless it ends in a dot and three to nine digits, with something before them.
    public init?(fileName: String) {
        let bytes = fileName.utf8
        guard let dot = bytes.lastIndex(of: UInt8(ascii: ".")), dot != bytes.startIndex else { return nil }
        let extent = bytes[bytes.index(after: dot)...]
        guard (Self.minimumDigits...9).contains(extent.count), extent.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else { return nil }
        wholeName = String(fileName[..<dot])
        number = extent.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
        digits = extent.count
        isPadded = extent.first == UInt8(ascii: "0")
    }

    /// Part `number`'s name with numbers at least `width` digits wide.
    func name(_ number: Int, width: Int) -> String {
        let digits = String(number)
        return wholeName + "." + String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    /// Every part of the set beside `path` (this name's file): from 001 to the last before the first that isn't there.
    ///
    /// One `stat` a part, and one for each end: the part after the last, and 000, which no tool that reads these sets
    /// starts from (a set that has it would lose its first part).
    ///
    /// - Throws: ``DiskError/system(_:path:_:)`` naming the first part (`ENOENT`) when it isn't there, or a part that
    ///   can't be asked about (anything but `ENOENT`, which ends the set); ``DiskError/refused(_:)`` for a set numbered
    ///   from 000.
    public func parts(beside path: FilePath) throws(DiskError) -> SplitParts {
        let folder = path.removingLastComponent()
        // The width: the opened number's own when it's padded, or as narrow as a first part is found with.
        var width = isPadded ? digits : Self.minimumDigits
        var size = try Self.size(of: folder.appending(name(1, width: width)))
        while size == nil, width < digits {
            width += 1
            size = try Self.size(of: folder.appending(name(1, width: width)))
        }
        guard var size else {
            throw .system("open", path: folder.appending(name(1, width: isPadded ? digits : Self.minimumDigits)).string, .noSuchFileOrDirectory)
        }
        let zero = folder.appending(name(0, width: width))
        if try Self.size(of: zero) != nil { throw .refused("a set of parts numbered from 0: \(zero.string)") }
        var paths: [FilePath] = [], sizes: [Int] = []
        var number = 1
        while true {
            paths.append(folder.appending(name(number, width: width)))
            sizes.append(size)
            number += 1
            guard number <= Self.maximumParts else { throw .refused("a set of more than \(Self.maximumParts) parts: \(path.string)") }
            guard let next = try Self.size(of: folder.appending(name(number, width: width))) else { break }
            size = next
        }
        return SplitParts(paths: paths, sizes: sizes, wholePath: folder.appending(wholeName))
    }

    /// Whether the part before this one or after it is beside `path` (this name's file): a number that isn't a part's
    /// (`report.2024`) has none.
    public func hasNeighbour(beside path: FilePath) -> Bool {
        let folder = path.removingLastComponent(), width = isPadded ? digits : Self.minimumDigits
        return [number - 1, number + 1].contains { $0 > 0 && (try? Self.size(of: folder.appending(name($0, width: width)))) != nil }
    }

    /// Where the part after the last of `parts` (a set ``parts(beside:)`` found) would be: the missing one, when the set
    /// turns out to end early.
    public static func path(after parts: SplitParts) -> FilePath {
        guard let last = parts.paths.last, let name = last.lastComponent?.string, let end = NumberedParts(fileName: name) else { return parts.wholePath }
        return last.removingLastComponent().appending(end.name(end.number + 1, width: end.isPadded ? end.digits : minimumDigits))
    }

    /// The part missing from a set found by ``parts(beside:)``: the one after its last, when the folder holds a later
    /// one. `nil` when it doesn't (or can't be listed). For what can't tell from its own bytes that they end early; the
    /// folder is read once.
    public func missingPart(after parts: SplitParts) -> FilePath? {
        laterPart(after: parts) == nil ? nil : Self.path(after: parts)
    }

    /// A part in the folder numbered past the last of `parts`: one a gap parts from them.
    public func laterPart(after parts: SplitParts) -> FilePath? {
        guard let last = parts.paths.last else { return nil }
        let folder = last.removingLastComponent()
        // Unsafe: the folder's C string, to `opendir`. Safe: valid for the call.
        guard let stream = unsafe (folder.isEmpty ? FilePath(".") : folder).withPlatformString({ unsafe opendir($0) }) else { return nil }
        defer { unsafe closedir(stream) }
        while let entry = unsafe readdir(stream) {
            // Unsafe: the entry's name, a C string in its fixed-size field. Safe: terminated by `readdir`, copied before
            // the next call.
            let name = unsafe withUnsafeBytes(of: &entry.pointee.d_name) { unsafe String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
            if let part = NumberedParts(fileName: name), part.wholeName == wholeName, part.number > parts.paths.count {
                return folder.appending(name)
            }
        }
        return nil
    }

    /// The size of the file at `path`, or `nil` when there's none.
    static func size(of path: FilePath) throws(DiskError) -> Int? {
        var info = stat()
        // Unsafe: the path's C string, to `fstatat`. Safe: valid for the call, which writes the local `stat`.
        let result = unsafe path.withPlatformString { unsafe Sys.fstatat(AT_FDCWD, $0, &info, 0) }
        if result == 0 { return Int(info.st_size) }
        let code = errno
        if code == ENOENT { return nil }
        throw .system("stat", path: path.string, Errno(rawValue: code))
    }
}
