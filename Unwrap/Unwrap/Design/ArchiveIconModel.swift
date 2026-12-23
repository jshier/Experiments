import AppKit
import Disk
import Observation

/// The icon an ``ArchiveIcon`` shows: looked up off the main actor, each lookup's answer shown only while it's the last
/// one asked for.
@MainActor @Observable
public final class ArchiveIconModel {
    /// What an icon is for.
    public struct Lookup: Equatable, Sendable {
        public var archive: URL
        /// The side it's shown at, in points, and the display's pixels per point.
        public var side: CGFloat
        public var scale: CGFloat
        /// Changes to look the same file up again: its icon may have changed.
        public var turn: Int

        public init(archive: URL, side: CGFloat, scale: CGFloat, turn: Int = 0) {
            self.archive = archive
            self.side = side
            self.scale = scale
            self.turn = turn
        }
    }

    /// `nil` until the first is found.
    public private(set) var icon: CGImage?
    @ObservationIgnored private var lookups = 0
    private let find: @Sendable (Lookup) async -> CGImage?

    public init(find: @escaping @Sendable (Lookup) async -> CGImage? = { await ArchiveIconModel.image(for: $0) }) {
        self.find = find
    }

    /// Shows `lookup`'s icon, unless another is asked for before it's found.
    public func show(_ lookup: Lookup) async {
        lookups += 1
        let own = lookups
        let found = await find(lookup)
        guard own == lookups else { return }
        icon = found
    }

    /// The Finder's icon as `NSImage` draws it at that size and scale: the rendition is chosen for the points, and its
    /// pixels for the scale.
    ///
    /// Off the main actor (AppKit takes this call on any thread): it reads the file's attributes and Launch Services'
    /// database. As pixels, not an `NSImage`, which opens its cached image when it's first drawn, on the main thread.
    @concurrent
    public nonisolated static func image(for lookup: Lookup) async -> CGImage? {
        MainThreadCalls.note("looking up an icon")
        let icon = NSWorkspace.shared.icon(forFile: lookup.archive.path(percentEncoded: false))
        var place = CGRect(x: 0, y: 0, width: lookup.side, height: lookup.side)
        let scale = NSAffineTransform()
        scale.scale(by: lookup.scale)
        // Unsafe: the rectangle's address, which AppKit writes the image's own to. Safe: a local, for the length of the call.
        return unsafe icon.cgImage(forProposedRect: &place, context: nil, hints: [.ctm: scale])
    }
}
