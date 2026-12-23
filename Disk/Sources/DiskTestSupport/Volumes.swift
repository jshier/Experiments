import BytesTestSupport
public import Foundation

/// A disk image of another file system, attached for a test (`hdiutil`, about 2 s each): what an extraction does on a
/// USB drive (exFAT, FAT), an old Mac volume (HFS+), or a case-sensitive one.
///
/// Detach it with ``remove()``, explicitly (`defer { volume.remove() }`), before the directory holding the image goes:
/// not in `deinit` (Swift may end an object's life after its last use, before the files on it are used).
///
/// ```swift
/// let directory = try TemporaryDirectory()
/// defer { directory.remove() }
/// let volume = try TestVolume(.exFAT, in: directory.url)
/// defer { volume.remove() }
/// ```
public final class TestVolume: Sendable {
    /// The file systems, by `hdiutil create -fs`'s names.
    public enum FileSystem: String, CaseIterable, Sendable, CustomStringConvertible {
        case exFAT = "ExFAT"
        /// FAT32 (a 64 MB `MS-DOS` image would be FAT16).
        case fat32 = "MS-DOS FAT32"
        case hfsPlus = "HFS+"
        case caseSensitiveAPFS = "Case-sensitive APFS"
        /// APFS as Macs format it (case-insensitive): small images fill up (`ENOSPC`).
        case apfs = "APFS"

        /// Whether the volume has hard links (exFAT and FAT don't: `link` fails with `ENOTSUP`).
        public var hasHardLinks: Bool { self == .hfsPlus || self == .caseSensitiveAPFS || self == .apfs }

        public var description: String { rawValue }
    }

    public let fileSystem: FileSystem
    /// Where it's mounted.
    public let url: URL

    /// Whether disk images can be made and attached here: `hdiutil` is (macOS). Tests that need one carry DiskTesting's
    /// `.needs(.diskImages)`.
    public static let isSupported = FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil")

    /// Makes a `size` image of `fileSystem` in `directory` and attaches it there (`-nobrowse`: the Finder doesn't
    /// show it).
    ///
    /// - Throws: ``Unsupported`` where ``isSupported`` is `false`; what `hdiutil` fails with.
    public init(_ fileSystem: FileSystem, in directory: URL, size: String = "64m") throws {
        guard Self.isSupported else { throw Unsupported(.diskImages) }
        self.fileSystem = fileSystem
        let name = fileSystem.rawValue.filter(\.isLetter)
        let image = directory.appending(path: "\(name).dmg").path(percentEncoded: false)
        url = directory.appending(path: "\(name)-mount", directoryHint: .isDirectory)
        // `hdiutil create`, `attach`, and `detach` print that they're deprecated for `diskutil image` (macOS 27);
        // their exit status is still what's checked.
        // `create` fails now and then, with no message, while other images are made at the same time (parallel bulk
        // suites; alone it succeeds): tried three times.
        for attempt in 1...3 {
            do {
                try ExternalTool.run("/usr/bin/hdiutil", ["create", "-quiet", "-ov", "-size", size, "-fs", fileSystem.rawValue, "-volname", name, "-o", image])
                break
            } catch where attempt < 3 {
                Thread.sleep(forTimeInterval: 0.2 * Double(attempt))
            }
        }
        // `attach` too, the same way. A failed attempt may still have attached the image (left attached forever, its
        // test never reaching `remove()`): detached before each retry, and before giving up.
        for attempt in 1...3 {
            do {
                try ExternalTool.run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", url.path(percentEncoded: false), image])
                break
            } catch {
                _ = try? ExternalTool.run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", url.path(percentEncoded: false)])
                if attempt == 3 { throw error }
                Thread.sleep(forTimeInterval: 0.2 * Double(attempt))
            }
        }
    }

    /// `name` on the volume.
    public func path(_ name: String) -> URL { url.appending(path: name) }

    /// Detaches it (forcibly: a test that failed may have left something open on it). The image stays, in the
    /// directory the caller removes.
    public func remove() {
        _ = try? ExternalTool.run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", url.path(percentEncoded: false)])
    }
}

/// The space the file at `path` takes once it's flushed, in bytes, or `nil` if it can't be opened. APFS gives storage to
/// holes as it flushes a file, so the space means nothing before.
public func flushedByteCount(ofFileAt path: String) -> Int? {
    // Unsafe, here and below: the path as a C string and a local `stat`, valid for each call.
    let descriptor = path.withCString { unsafe open($0, O_RDONLY | O_CLOEXEC) }
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var info = stat()
    guard fsync(descriptor) == 0, unsafe fstat(descriptor, &info) == 0 else { return nil }
    return Int(info.st_blocks) * 512
}
