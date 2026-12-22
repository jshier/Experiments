// Writes Unwrap's app icon as an Icon Composer document: a disk drive with flames behind it and an exclamation mark on
// its face, in layers the system renders as Liquid Glass (light, dark, tinted, and clear appearances).
//
//   mise run icons    (from Unwrap/: both icons; `mise run --force icons` when up to date)
//
//   swift Icon/make-icon.swift [--debug] OUTPUT.icon
//
// OUTPUT.icon is a folder: `icon.json` (groups, layers, and their glass settings) and one SVG per layer in `Assets/`.
// Every shape is drawn here with CoreGraphics paths (text through CoreText's glyph outlines): no hand-made assets.
// Xcode compiles the document into the app's icon; `ictool` (in Icon Composer.app) renders it for a look without the
// app. The canvas is 1024×1024 points and is the whole icon tile: the system masks it to its shape and adds the
// margin, the edge light, and the shadow. Coordinates below are those of the flat icon this replaced (an 824×824 tile
// at (100, 100) in a 1024 canvas, y up), mapped onto the document's canvas when written, so the art keeps its
// proportions to the tile.
//
// Groups, front to back: the activity light and its glow (not glass), the drive (exclamation mark, groove, front panel,
// body), and the flames (three tiers of three tongues, each tongue a layer, over the fire's glow on the tile). The
// background is the document's fill in the default appearance and the system's own in the others (dark, tinted, clear),
// where the fire's glow is hidden too. `--debug` writes the Debug build's icon (`AppIcon-Debug`, "Unwrap Debug"): the
// same with a construction-tape sash reading DEBUG across the top-right corner, the lowest group, just above the
// background, so the two builds are told apart in the Dock, the Finder, and Open With.

import CoreGraphics
import CoreText
import Foundation

var arguments = Array(CommandLine.arguments.dropFirst())
let isDebug = arguments.first == "--debug"
if isDebug { arguments.removeFirst() }
guard arguments.count == 1, !arguments[0].hasPrefix("-"), arguments[0].hasSuffix(".icon") else {
    FileHandle.standardError.write(Data("usage: swift make-icon.swift [--debug] OUTPUT.icon\n".utf8))
    exit(2)
}

let output = URL(fileURLWithPath: arguments[0])
let assets = output.appendingPathComponent("Assets")

// MARK: Geometry

/// The old tile's frame, mapped onto the whole 1024-point canvas (and flipped: SVG's y grows down).
let tileOrigin: CGFloat = 100
let tileScale: CGFloat = 1024 / 824
let toCanvas = CGAffineTransform(
    a: tileScale, b: 0, c: 0, d: -tileScale, tx: -tileOrigin * tileScale, ty: 1024 + tileOrigin * tileScale
)

func roundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// A flame tongue: a teardrop standing on `base` (its bottom center), `width` across at its widest, its tip
/// `height` above the base and `lean` to the right of it.
func flame(base: CGPoint, width: CGFloat, height: CGFloat, lean: CGFloat) -> CGPath {
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: base.x + x, y: base.y + y) }
    let half = width / 2
    let path = CGMutablePath()
    path.move(to: point(0, -height * 0.04))
    // Left side: out to the belly, then in to the tip, arriving from below and a little from the left.
    path.addCurve(
        to: point(-half, height * 0.30),
        control1: point(-half * 0.60, -height * 0.04), control2: point(-half, height * 0.10)
    )
    path.addCurve(
        to: point(lean, height),
        control1: point(-half, height * 0.58), control2: point(lean * 0.2 - half * 0.10, height * 0.70)
    )
    // Right side: the tip's hook, then the belly.
    path.addCurve(
        to: point(half, height * 0.30),
        control1: point(lean * 0.9 + half * 0.25, height * 0.74), control2: point(half, height * 0.56)
    )
    path.addCurve(
        to: point(0, -height * 0.04),
        control1: point(half, height * 0.10), control2: point(half * 0.60, -height * 0.04)
    )
    path.closeSubpath()
    return path
}

/// The outline around two circles on one vertical line, `top` the larger: both arcs and their outer tangents.
func taperedBar(x: CGFloat, top: (y: CGFloat, radius: CGFloat), bottom: (y: CGFloat, radius: CGFloat)) -> CGPath {
    // The tangents' normals rise from the horizontal by this angle (the top circle is the larger).
    let angle = asin((top.radius - bottom.radius) / (top.y - bottom.y))
    let path = CGMutablePath()
    path.addArc(
        center: CGPoint(x: x, y: top.y), radius: top.radius, startAngle: angle, endAngle: .pi - angle, clockwise: false
    )
    path.addArc(
        center: CGPoint(x: x, y: bottom.y), radius: bottom.radius, startAngle: .pi - angle, endAngle: 2 * .pi + angle,
        clockwise: false
    )
    path.closeSubpath()
    return path
}

// MARK: SVG

/// SVG path data for `path` after `transform`, rounded to hundredths of a point.
func pathData(_ path: CGPath, _ transform: CGAffineTransform = toCanvas) -> String {
    var transform = transform
    let mapped = path.copy(using: &transform)!
    func number(_ value: CGFloat) -> String {
        let rounded = (value * 100).rounded() / 100
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.2f", rounded)
    }
    func point(_ p: CGPoint) -> String { "\(number(p.x)) \(number(p.y))" }
    var data: [String] = []
    mapped.applyWithBlock { element in
        let points = element.pointee.points
        switch element.pointee.type {
        case .moveToPoint: data.append("M\(point(points[0]))")
        case .addLineToPoint: data.append("L\(point(points[0]))")
        case .addQuadCurveToPoint: data.append("Q\(point(points[0])) \(point(points[1]))")
        case .addCurveToPoint: data.append("C\(point(points[0])) \(point(points[1])) \(point(points[2]))")
        case .closeSubpath: data.append("Z")
        @unknown default: fatalError("unknown path element")
        }
    }
    return data.joined(separator: " ")
}

/// A vertical linear gradient in canvas coordinates, from `bottom` (old coordinates, y up) to `top`.
struct Gradient {
    var colors: [String]
    var locations: [CGFloat]?
    var bottom: CGFloat
    var top: CGFloat
}

/// One shape of a layer: its path and either a solid color or a gradient.
struct Shape {
    var path: CGPath
    var color: String = "#000000"
    var gradient: Gradient?
    var transform: CGAffineTransform = toCanvas
}

func svg(_ shapes: [Shape], definitions: String = "") -> String {
    var gradients: [String] = []
    var bodies: [String] = []
    for (index, shape) in shapes.enumerated() {
        var fill = shape.color
        if let gradient = shape.gradient {
            let id = "g\(index)"
            let y1 = CGPoint(x: 0, y: gradient.bottom).applying(toCanvas).y
            let y2 = CGPoint(x: 0, y: gradient.top).applying(toCanvas).y
            let locations = gradient.locations
                ?? gradient.colors.indices.map { CGFloat($0) / CGFloat(max(gradient.colors.count - 1, 1)) }
            let stops = zip(gradient.colors, locations).map { color, location in
                "<stop offset=\"\(location)\" stop-color=\"\(color)\"/>"
            }
            gradients.append(
                "<linearGradient id=\"\(id)\" gradientUnits=\"userSpaceOnUse\" x1=\"0\" y1=\"\(y1)\" x2=\"0\" y2=\"\(y2)\">"
                    + stops.joined() + "</linearGradient>"
            )
            fill = "url(#\(id))"
        }
        bodies.append("<path fill=\"\(fill)\" d=\"\(pathData(shape.path, shape.transform))\"/>")
    }
    return """
    <svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
    <defs>\(gradients.joined())\(definitions)</defs>
    \(bodies.joined(separator: "\n"))
    </svg>

    """
}

// MARK: Glow

// The fire's glow on the tile: not glass, so it stays a soft light behind the flames.
let glowCenter = CGPoint(x: 512, y: 560).applying(toCanvas)
let glowSVG = """
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
<defs><radialGradient id="glow" gradientUnits="userSpaceOnUse" cx="\(glowCenter.x)" cy="\(glowCenter.y)" \
r="\(430 * tileScale)"><stop offset="0" stop-color="#FF7A1A" stop-opacity="0.55"/>\
<stop offset="0.55" stop-color="#FF5A10" stop-opacity="0.18"/>\
<stop offset="1" stop-color="#FF5A10" stop-opacity="0"/></radialGradient></defs>
<rect width="1024" height="1024" fill="url(#glow)"/>
</svg>

"""

// MARK: Flames

// Three tongues (left, right, then the tall middle one over them), each in three tiers: red-orange outside,
// orange-yellow inside, a pale core. They stand behind the disk, which hides their bases. Every tongue of every tier is
// its own glass layer, so the tiers build on each other with an edge of light at each step.
struct Tongue {
    var name: String, x: CGFloat, width: CGFloat, height: CGFloat, lean: CGFloat
}

let baseline: CGFloat = 430
// Back to front within a tier.
let tongues = [
    Tongue(name: "left", x: 366, width: 244, height: 330, lean: -52),
    Tongue(name: "right", x: 660, width: 244, height: 290, lean: 58),
    Tongue(name: "middle", x: 512, width: 340, height: 450, lean: 44),
]
// Front to back. `tinted` is the tier's fill in the tinted appearance (the system colors it with the user's tint by
// its lightness): the SVG's colors come out too dark there, so the tiers step up to white toward the core.
let tiers: [(name: String, scale: CGFloat, colors: [String], tinted: String)] = [
    ("flame-core", 0.42, ["#FFF7C2", "#FFE566", "#FFC62E"], "extended-gray:1.00000,1.00000"),
    ("flame-middle", 0.70, ["#FFD23A", "#FFA412", "#FF7A0A"], "extended-gray:0.82000,1.00000"),
    ("flame-outer", 1.00, ["#FF6A00", "#FF3B1F", "#E8261C"], "extended-gray:0.64000,1.00000"),
]

func tongueSVG(_ tongue: Tongue, scale: CGFloat, colors: [String]) -> String {
    svg([
        Shape(
            path: flame(
                base: CGPoint(x: tongue.x, y: baseline),
                width: tongue.width * scale, height: tongue.height * scale, lean: tongue.lean * scale
            ),
            gradient: Gradient(colors: colors, bottom: baseline, top: baseline + tongue.height * scale)
        ),
    ])
}

/// The flame layers, front to back: the cores, then the middles, then the outer tongues; the middle tongue first in
/// each.
let flameLayers = tiers.flatMap { tier in
    tongues.reversed().map { tongue in
        (name: "\(tier.name)-\(tongue.name)", tinted: tier.tinted,
         svg: tongueSVG(tongue, scale: tier.scale, colors: tier.colors))
    }
}

// MARK: Disk

let disk = CGRect(x: 212, y: 232, width: 600, height: 282)
let diskRadius: CGFloat = 64
let band: CGFloat = 96

let bodySVG = svg([
    Shape(
        path: roundedRect(disk, radius: diskRadius),
        gradient: Gradient(
            colors: ["#C9CBD2", "#E2E3E8", "#F7F8FA"], locations: [0, 0.4, 1], bottom: disk.minY, top: disk.maxY
        )
    ),
])

/// The front panel: the body's bottom `band` points, its lower corners rounded with the body's.
let panel: CGPath = {
    let path = CGMutablePath()
    let top = disk.minY + band
    path.move(to: CGPoint(x: disk.minX, y: top))
    path.addLine(to: CGPoint(x: disk.minX, y: disk.minY + diskRadius))
    path.addArc(
        tangent1End: CGPoint(x: disk.minX, y: disk.minY), tangent2End: CGPoint(x: disk.midX, y: disk.minY),
        radius: diskRadius
    )
    path.addArc(
        tangent1End: CGPoint(x: disk.maxX, y: disk.minY), tangent2End: CGPoint(x: disk.maxX, y: top),
        radius: diskRadius
    )
    path.addLine(to: CGPoint(x: disk.maxX, y: top))
    path.closeSubpath()
    return path
}()

let panelSVG = svg([
    Shape(path: panel, gradient: Gradient(colors: ["#8C909C", "#B1B4BE"], bottom: disk.minY, top: disk.minY + band)),
])
let grooveSVG = svg([
    Shape(path: CGPath(rect: CGRect(x: disk.minX, y: disk.minY + band, width: disk.width, height: 7), transform: nil),
          color: "#6E727E"),
])

// The activity light, lit orange by all the work.
let light = CGRect(x: disk.maxX - 112, y: disk.minY + band / 2 - 19, width: 38, height: 38)
let lightSVG = svg([
    Shape(
        path: CGPath(ellipseIn: light, transform: nil),
        gradient: Gradient(colors: ["#FF9020", "#FFE08A"], bottom: light.minY, top: light.maxY)
    ),
])
// Its glow on the panel: not glass, a soft orange halo under the light, added to what's below it (plus-lighter) so it
// reads as light rather than paint.
let lightCenter = CGPoint(x: light.midX, y: light.midY).applying(toCanvas)
let lightGlowSVG = """
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
<defs><radialGradient id="glow" gradientUnits="userSpaceOnUse" cx="\(lightCenter.x)" cy="\(lightCenter.y)" \
r="\(46 * tileScale)"><stop offset="0.3" stop-color="#FF9A2E" stop-opacity="0.9"/>\
<stop offset="0.6" stop-color="#FF8A1E" stop-opacity="0.35"/>\
<stop offset="1" stop-color="#FF8A1E" stop-opacity="0"/></radialGradient></defs>
<circle cx="\(lightCenter.x)" cy="\(lightCenter.y)" r="\(46 * tileScale)" fill="url(#glow)"/>
</svg>

"""

// An exclamation mark on the face above the panel: a bar tapering to its foot, round at both ends, over a dot.
let mark = CGMutablePath()
mark.addPath(taperedBar(x: 512, top: (473, 19.5), bottom: (406, 11.5)))
mark.addEllipse(in: CGRect(x: 512 - 18, y: 366 - 18, width: 36, height: 36))
let markSVG = svg([
    Shape(path: mark, gradient: Gradient(colors: ["#3A3D46", "#5A5E69"], bottom: 348, top: 493)),
])

// MARK: Debug sash

// Construction tape across the top-right corner: a yellow band edged with black-and-yellow hazard stripes, DEBUG in
// heavy black type along it. Drawn in the band's own coordinates (x along it, upper left to lower right; y across it;
// the origin at its center), then turned and placed.
let sashCenter = CGPoint(x: 776, y: 776)
let sashThickness: CGFloat = 156
let sashEdge: CGFloat = 26
let sashLength: CGFloat = 900
let sashTransform = CGAffineTransform(rotationAngle: -.pi / 4)
    .concatenating(CGAffineTransform(translationX: sashCenter.x, y: sashCenter.y))
    .concatenating(toCanvas)
let sashRect = CGRect(x: -sashLength / 2, y: -sashThickness / 2, width: sashLength, height: sashThickness)

let sashTapeSVG = svg([
    Shape(
        path: CGPath(rect: sashRect, transform: nil),
        gradient: nil, transform: sashTransform
    ),
].map { shape in
    var shape = shape
    shape.color = "#FFC824"
    return shape
})

let sashMarks: CGPath = {
    let path = CGMutablePath()
    // Hazard stripes along both edges: parallelograms leaning 45°, 28 wide every 56, cut to the strip.
    for y in [sashRect.minY, sashRect.maxY - sashEdge] {
        var x = sashRect.minX
        while x < sashRect.maxX {
            let left = max(x, sashRect.minX), right = min(x + 28, sashRect.maxX)
            if right > left {
                path.move(to: CGPoint(x: left, y: y))
                path.addLine(to: CGPoint(x: right, y: y))
                path.addLine(to: CGPoint(x: min(right + sashEdge, sashRect.maxX), y: y + sashEdge))
                path.addLine(to: CGPoint(x: min(left + sashEdge, sashRect.maxX), y: y + sashEdge))
                path.closeSubpath()
            }
            x += 56
        }
    }
    // DEBUG, centered in the yellow between the stripes, as glyph outlines (Icon Composer wants no SVG text).
    let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 74, nil)!
    let heavy = CTFontCreateCopyWithAttributes(
        font, 74, nil,
        CTFontDescriptorCreateWithAttributes([kCTFontTraitsAttribute: [kCTFontWeightTrait: 0.62]] as CFDictionary)
    )
    let text = NSAttributedString(
        string: "DEBUG",
        attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): heavy,
            NSAttributedString.Key(kCTKernAttributeName as String): 6,
        ]
    )
    let line = CTLineCreateWithAttributedString(text)
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let origin = CGPoint(x: -bounds.midX, y: -bounds.midY)
    for run in CTLineGetGlyphRuns(line) as! [CTRun] {
        let attributes = CTRunGetAttributes(run) as NSDictionary
        let runFont = attributes[kCTFontAttributeName as String] as! CTFont
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
        for (glyph, position) in zip(glyphs, positions) {
            guard let outline = CTFontCreatePathForGlyph(runFont, glyph, nil) else { continue }
            path.addPath(
                outline,
                transform: CGAffineTransform(translationX: origin.x + position.x, y: origin.y + position.y)
            )
        }
    }
    return path
}()

let sashMarksSVG = svg([Shape(path: sashMarks, color: "#1A1A1A", transform: sashTransform)])

// MARK: Document

/// An `extended-srgb` color string for icon.json from a hex RGB value.
func documentColor(_ hex: UInt32, alpha: Double = 1) -> String {
    let components = [(hex >> 16) & 0xFF, (hex >> 8) & 0xFF, hex & 0xFF].map { String(format: "%.5f", Double($0) / 255) }
    return "extended-srgb:" + components.joined(separator: ",") + String(format: ",%.5f", alpha)
}

var files: [(name: String, contents: String)] = [
    ("glow.svg", glowSVG),
    ("drive-body.svg", bodySVG),
    ("drive-panel.svg", panelSVG),
    ("drive-groove.svg", grooveSVG),
    ("drive-light-glow.svg", lightGlowSVG),
    ("drive-light.svg", lightSVG),
    ("drive-mark.svg", markSVG),
]
files += flameLayers.map { ("\($0.name).svg", $0.svg) }

func layer(_ name: String, glass: Bool = true, extra: [String: Any] = [:]) -> [String: Any] {
    ["name": name, "image-name": "\(name).svg", "glass": glass].merging(extra) { _, new in new }
}

// Groups front to back (a document shows at most four): the activity light, the drive, the flames, and the Debug
// build's sash, lowest, just above the background. Every glass group lets some of what's behind it through, so the
// drive shows the fire's bases and the flames the sash.
var groups: [[String: Any]] = [
    // The light and its glow, in front of the drive's translucency (which would dim them) and not glass: the glow is
    // added to what's below it (plus-lighter), so it reads as light rather than paint.
    [
        "name": "Activity light",
        "layers": [
            layer("drive-light", glass: false),
            layer("drive-light-glow", glass: false, extra: ["blend-mode": "plus-lighter"]),
        ],
        "shadow": ["kind": "none", "opacity": 0],
        "translucency": ["enabled": false, "value": 0],
        "specular": false,
    ],
    [
        "name": "Drive",
        "layers": [layer("drive-mark"), layer("drive-groove"), layer("drive-panel"), layer("drive-body")],
        "shadow": ["kind": "neutral", "opacity": 0.5],
        "translucency": ["enabled": true, "value": 0.5],
        "blur-material": 0.4,
        "specular": true,
        "lighting": "combined",
    ],
    [
        "name": "Flames",
        "layers": flameLayers.map { flame in
            layer(flame.name, extra: ["fill-specializations": [["appearance": "tinted", "value": ["solid": flame.tinted]]]])
        } + [
            // The fire's glow on the tile, behind the tongues: the default appearance's background, so hidden in the
            // others, whose backgrounds are the system's own (dark, the user's tint, clear).
            layer("glow", glass: false, extra: [
                "hidden-specializations": [["appearance": "dark", "value": true], ["appearance": "tinted", "value": true]],
            ]),
        ],
        "shadow": ["kind": "layer-color", "opacity": 0.5],
        "translucency": ["enabled": true, "value": 0.4],
        "specular": true,
        "lighting": "individual",
    ],
]
if isDebug {
    files += [("sash-marks.svg", sashMarksSVG), ("sash-tape.svg", sashTapeSVG)]
    groups.append([
        "name": "Debug sash",
        "layers": [layer("sash-marks", glass: false), layer("sash-tape")],
        "shadow": ["kind": "neutral", "opacity": 0.5],
        "translucency": ["enabled": true, "value": 0.15],
        "specular": true,
    ])
}

let document: [String: Any] = [
    // Night blue at the top, warming toward the bottom; the system's own background in the other appearances, flat
    // like every other icon's, so dark, the user's tint, and clear come through.
    "fill-specializations": [
        ["value": ["linear-gradient": [documentColor(0x3A2A4E), documentColor(0x141A30)]]],
        ["appearance": "dark", "value": "automatic"],
        ["appearance": "tinted", "value": "automatic"],
    ],
    "groups": groups,
    "supported-platforms": ["squares": ["macOS"]],
]

do {
    let manager = FileManager.default
    try manager.createDirectory(at: assets, withIntermediateDirectories: true)
    // Remove SVGs a previous version wrote that this one doesn't (only this program's outputs live here).
    let names = Set(files.map(\.name))
    for existing in try manager.contentsOfDirectory(atPath: assets.path)
        where existing.hasSuffix(".svg") && !names.contains(existing) {
        try manager.removeItem(at: assets.appendingPathComponent(existing))
    }
    for file in files {
        try Data(file.contents.utf8).write(to: assets.appendingPathComponent(file.name), options: .atomic)
    }
    let json = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
    try (json + Data("\n".utf8)).write(to: output.appendingPathComponent("icon.json"), options: .atomic)
} catch {
    FileHandle.standardError.write(Data("can't write \(output.path): \(error)\n".utf8))
    exit(1)
}
