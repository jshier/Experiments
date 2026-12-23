#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import BytesTestSupport
public import Foundation

/// The disk a test's files are on: where to make them, and what its format keeps and tells apart. Tests state what they
/// expect in its terms, so one test is right on every format, and set aside (`.needs(…)`) only where there's nothing to
/// check.
///
/// ```swift
/// let disk = TestDisk.current

/// // Two entries that are one item on this disk: `A` where names ignore case, `a` again where they don't.
/// let steps = [.file("a", 0), .file(disk.spelling("A", of: "a"), 1)]
/// // An attribute, where the disk keeps them; none elsewhere.
/// #expect(extendedAttribute("com.example.t", of: url) == disk.kept(value, .extendedAttributes))
/// ```
///
/// The capabilities are measured, by making items on the disk, never asked of the code the tests check.
///
/// The suites run on one disk, ``current``: the one their temporary directories are on. Two ways lead to another:
/// `EXPERIMENTS_TEST_DIRECTORY=/path/on/it` moves a whole suite (`TemporaryDirectory.root`), and ``TestVolume/disk``
/// describes an attached image, for a test given its disk.
public struct TestDisk: Sendable, CustomStringConvertible {
    /// Where tests make their directories.
    public let directory: URL
    /// What the disk has.
    public let capabilities: Set<TestCapability>

    /// The disk tests run on: the one temporary directories are made on (`TemporaryDirectory.root`). Measured once.
    public static let current: TestDisk = {
        do {
            return try TestDisk(at: TemporaryDirectory.root)
        } catch {
            fatalError("the tests' disk can't be measured: \(error)")
        }
    }()

    /// The disk holding `directory`, measured in a directory made there and removed.
    ///
    /// - Parameter directory: An existing directory that can be written to.
    /// - Throws: What making items there throws.
    public init(at directory: URL) throws {
        self.directory = directory
        let probe = try TemporaryDirectory(prefix: "TestDisk", in: directory)
        defer { probe.remove() }
        capabilities = try Self.measure(probe)
    }

    /// Whether the disk has `capability`.
    public func has(_ capability: TestCapability) -> Bool { capabilities.contains(capability) }

    /// `value` where the disk keeps `capability`, else `nil`: what's expected of an item given it.
    public func kept<Value>(_ value: Value, _ capability: TestCapability) -> Value? {
        has(capability) ? value : nil
    }

    /// A path that's the same item as `name` on this disk: `variant`, another spelling of it in case only, where names
    /// ignore case; `name` itself where they don't. Tests of entries that collide do so on every disk.
    public func spelling(_ variant: String, of name: String) -> String {
        precondition(variant.lowercased() == name.lowercased(), "\(variant) isn't \(name) in another case")
        return has(.caseInsensitiveNames) ? variant : name
    }

    public var description: String {
        "\(directory.path(percentEncoded: false)) (\(capabilities.map(\.description).sorted().joined(separator: ", ")))"
    }

    // MARK: Measuring

    private static func measure(_ probe: TemporaryDirectory) throws -> Set<TestCapability> {
        let file = probe.path("name").path(percentEncoded: false)
        try Data([1]).write(to: probe.path("name"))
        var found: Set<TestCapability> = []
        var info = stat()
        // Unsafe, here and below: paths as C strings and locals the calls write, valid for each call.
        if unsafe lstat(probe.path("NAME").path(percentEncoded: false), &info) == 0 { found.insert(.caseInsensitiveNames) }
        if unsafe link(file, probe.path("second").path(percentEncoded: false)) == 0 { found.insert(.hardLinks) }
        if TestVolume.isSupported { found.insert(.diskImages) }
        // A hole of 20 MiB: APFS gives storage to smaller ones as it flushes.
        let holes = probe.path("holes")
        try Data([1]).write(to: holes)
        if unsafe truncate(holes.path(percentEncoded: false), 20 << 20) == 0, let taken = flushedByteCount(ofFileAt: holes.path(percentEncoded: false)), taken < 1 << 20 {
            found.insert(.sparseFiles)
        }
        #if canImport(Darwin)
        let value: [UInt8] = [1]
        if unsafe setxattr(file, "com.example.probe", value, value.count, 0, XATTR_NOFOLLOW) == 0 { found.insert(.extendedAttributes) }
        if unsafe chflags(file, UInt32(UF_NODUMP)) == 0, unsafe lstat(file, &info) == 0, info.st_flags & UInt32(UF_NODUMP) != 0 {
            found.insert(.fileFlags)
        }
        if unsafe pathconf(file, _PC_EXTENDED_SECURITY_NP) == 1 { found.insert(.accessControlLists) }
        var volume = statfs()
        if unsafe statfs(file, &volume) == 0 {
            let format = withUnsafeBytes(of: volume.f_fstypename) { unsafe String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if format == "apfs" || format == "hfs" { found.insert(.fileCompression) }
        }
        found.insert(.creationTimes)
        let symbolicLink = probe.path("link").path(percentEncoded: false)
        if unsafe symlink("name", symbolicLink) == 0, unsafe lchmod(symbolicLink, 0o644) == 0,
           unsafe lstat(symbolicLink, &info) == 0, info.st_mode & 0o7777 == 0o644 {
            found.insert(.symbolicLinkModes)
        }
        #endif
        // Linux: Disk writes no extended attributes, flags, creation times, ACLs, or compressed files there, whatever
        // the format, and a link's mode is always 0777.
        return found
    }
}

public extension TestVolume {
    /// The volume as a disk to test on (``TestDisk``), measured.
    var disk: TestDisk {
        get throws { try TestDisk(at: url) }
    }
}
