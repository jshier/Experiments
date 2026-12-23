import AppKit
import SwiftUI

// The inspector's data colors (Unwrap/DESIGN.md, "Data colors"): color sets in the asset catalog's Data Colors folder,
// each a step for light and one for dark appearances (Increase Contrast keeps them: the gaps between fills carry the
// separation there); only the compression scale's steps between its poles are computed. Hues come from a palette validated for color-vision
// deficiencies (worst adjacent ΔE 12.5 light, 9.6 dark, OKLab ×100; every slot ≥ 3:1 on the dark content background),
// stepped brighter and more saturated on 2026-12-19: the map draws them as a border around an interior at 70%, so the
// interior reads lighter on light backgrounds and dimmer on dark ones.
// In an area layout any two families can touch, which no palette of more than three hues survives for every pair, so
// hue never carries identity alone: fills are separated by gaps, the legend names and can isolate each family, and
// hovering or the list gives the name.

/// What kind of file an entry is, by its name's extension: the inspector's default coloring.
///
/// Seven families take the categorical slots in a fixed order (a family's color never depends on which others are
/// present); everything else is ``other``, a neutral. Red is left out so no family reads as an error.
enum TypeFamily: Int, CaseIterable, Sendable {
    case code
    case image
    case media
    case document
    case archive
    case executable
    case data
    case other

    var name: LocalizedStringResource {
        switch self {
        case .code: .legendCode
        case .image: .legendImages
        case .media: .legendMedia
        case .document: .legendDocuments
        case .archive: .legendArchives
        case .executable: .legendPrograms
        case .data: .legendData
        case .other: .legendOther
        }
    }

    /// The family's fill: its categorical slot, a step chosen for each appearance.
    var color: Color {
        Self.colors[rawValue]
    }

    private static let colors: [Color] = [
        Color(.familyCode), // blue
        Color(.familyImages), // orange
        Color(.familyMedia), // aqua
        Color(.familyDocuments), // yellow
        Color(.familyArchives), // magenta
        Color(.familyPrograms), // green
        Color(.familyData), // violet
        DataPalette.neutral,
    ]

    /// The family of a stored name (raw bytes): its extension after the last `.` of its last component, ASCII case
    /// folded, looked up packed into an integer, so classifying a catalog makes no strings.
    init(name: RawSpan) {
        // Walking back from the end, each byte goes one place higher: the last byte lowest, as the table packs.
        var key: UInt128 = 0
        var length = 0
        var index = name.byteCount
        while index > 0 {
            index -= 1
            // Unsafe: a byte load from the span. Safe: `index` is in 0..<byteCount, and any byte is a valid UInt8.
            let byte = unsafe name.unsafeLoad(fromByteOffset: index, as: UInt8.self)
            // A dot ends the extension, unless it starts the component (`.gitignore` has none) or nothing follows it.
            if byte == 0x2E {
                // Unsafe: as above; `index - 1` is in range when `index > 0`.
                let startsComponent = unsafe index == 0 || name.unsafeLoad(fromByteOffset: index - 1, as: UInt8.self) == 0x2F
                self = length == 0 || startsComponent ? .other : Self.byExtension[key] ?? .other
                return
            }
            guard byte != 0x2F, length < 16 else { break }
            let folded = byte &- 0x41 < 26 ? byte | 0x20 : byte
            key |= UInt128(folded) << (8 * length)
            length += 1
        }
        self = .other
    }

    /// The family of a file, given its permissions too: a name with no known extension and an execute bit is a
    /// program (Mach-O binaries and scripts in `bin/` carry none: without this, 42% of Xcode's bytes would be Other).
    init(name: RawSpan, mode: UInt16?) {
        self.init(name: name)
        if self == .other, let mode, mode & 0o111 != 0 { self = .executable }
    }

    /// Extensions packed last byte lowest (`"png"` is `0x706E67`).
    private static let byExtension: [UInt128: TypeFamily] = {
        let table: [(TypeFamily, [String])] = [
            (.code, ["swift", "h", "hpp", "hh", "c", "cc", "cpp", "cxx", "m", "mm", "s", "py", "rb", "js", "mjs", "ts",
                     "java", "kt", "go", "rs", "sh", "zsh", "bash", "pl", "pm", "lua", "metal", "modulemap",
                     "swiftinterface", "swiftdoc", "inc", "def", "cmake", "mk", "css", "scss"]),
            (.image, ["png", "jpg", "jpeg", "gif", "heic", "heif", "tif", "tiff", "bmp", "icns", "ico", "svg", "webp",
                      "psd", "raw", "dng", "car"]),
            (.media, ["mp3", "m4a", "aac", "wav", "aif", "aiff", "caf", "flac", "ogg", "mov", "mp4", "m4v", "avi",
                      "mkv", "webm"]),
            (.document, ["txt", "md", "rtf", "rtfd", "pdf", "html", "htm", "xhtml", "doc", "docx", "pages", "key",
                         "numbers", "xls", "xlsx", "ppt", "pptx", "epub", "1", "3", "man", "strings", "stringsdict",
                         "xcstrings", "nib", "storyboardc"]),
            (.archive, ["zip", "aar", "aea", "xip", "tar", "gz", "tgz", "bz2", "xz", "zst", "lz", "lzma", "lz4", "7z",
                        "rar", "sit", "sitx", "cpio", "pax", "xar", "pkg", "dmg", "iso", "jar", "whl", "ipa",
                        "cab", "lzh", "lha", "deb", "rpm", "zipx", "001", "z01", "cpt", "mpkg"]),
            (.executable, ["dylib", "a", "o", "so", "tbd", "exe", "dll", "app", "framework", "bundle", "plugin",
                           "appex", "xpc", "kext", "swiftmodule"]),
            (.data, ["plist", "json", "xml", "yaml", "yml", "toml", "csv", "tsv", "db", "sqlite", "sqlite3", "bin",
                     "dat", "mlmodelc", "momd", "omo", "loctable", "entitlements", "mobileprovision", "cer", "der",
                     "pem", "sig", "ttf", "otf", "ttc", "dict"]),
        ]
        var map: [UInt128: TypeFamily] = [:]
        for (family, extensions) in table {
            for ext in extensions where ext.utf8.count <= 16 {
                map[ext.utf8.reduce(0) { $0 << 8 | UInt128($1) }] = family
            }
        }
        return map
    }()
}

/// The inspector's non-categorical colors.
enum DataPalette {
    /// Files of no recognized kind, and items whose size is unknown (drawn hatched over this).
    static let neutral = Color(.dataNeutral)
    /// A region standing for many items too small to draw ("312 smaller items").
    static let aggregate = Color(.dataAggregate)
    /// Folders' own bands in layouts that draw them (an icicle's folder rows).
    static let folder = Color(.dataFolder)
    /// The gap between fills: the drawing surface's own color, so neighbours of any hue stay apart.
    static let surface = Color(nsColor: .controlBackgroundColor)

    /// Compression, as a diverging scale: stored ÷ original size, 1 (stored as is) neutral gray, smaller toward blue
    /// (compressed well), larger toward red (grew). `nil` when the format doesn't say per entry (solid blocks).
    static func compression(ratio: Double?) -> Color {
        guard let ratio, ratio.isFinite, ratio >= 0 else { return neutral }
        if ratio <= 1 {
            // 0 → full blue; 1 → gray.
            return compressedPole.mix(with: midpoint, by: ratio, in: .perceptual)
        }
        // 1 → gray; 2 or more → full red.
        return midpoint.mix(with: grewPole, by: min(ratio - 1, 1), in: .perceptual)
    }

    private static let compressedPole = Color(.compressionSmaller)
    private static let grewPole = Color(.compressionGrew)
    // A step off the folders' bands and the surface: drawn translucent inside its border, a lighter gray vanished
    // into the band behind it.
    private static let midpoint = Color(.compressionUnchanged)

    /// The selection outline: drawn in the primary ink with a ring of the surface inside it, so it shows on any fill
    /// (never a hue change, which a fill's own hue could hide).
    static let selectionInk = Color.primary
    /// The keyboard focus ring: the system's.
    static let focusRing = Color(nsColor: .keyboardFocusIndicatorColor)
}
