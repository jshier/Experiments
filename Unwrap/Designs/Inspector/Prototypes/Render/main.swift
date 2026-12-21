import AppKit
import SwiftUI

// Renders every design in every state and appearance to Designs/Inspector/Images (render.sh builds and runs it).
// Arguments: DATA_DIR OUTPUT_DIR [DESIGN…]. DATA_DIR holds xcode.tsv (and tree-zip.tsv), made by render.sh.

@main
struct Render {
    @MainActor
    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 3 else {
            FileHandle.standardError.write(Data("usage: render DATA_DIR OUTPUT_DIR [DESIGN…]\n".utf8))
            exit(2)
        }
        let data = arguments[1]
        let output = arguments[2]
        let only = Set(arguments.dropFirst(3))
        _ = NSApplication.shared

        let xcode = try Listing.load(tsv: "\(data)/xcode.tsv", title: "Xcode_27.3_Release_Candidate.aea")
        let full = ArchiveTree(listing: xcode, prefix: xcode.count)
        let partial = ArchiveTree(listing: xcode, prefix: xcode.count * 2 / 5)
        // The streaming render's progress: the share of the archive read when 40% of the entries are in (entries and
        // bytes don't arrive at the same rate: a stream format knows its bytes read, not its entries to come).
        let streamingProgress = Double(partial.total[0]) / Double(full.total[0])

        func node(_ path: String) -> Int32 {
            guard let n = full.node(at: path) else { fatalError("no \(path)") }
            return n
        }
        let toolchainBin = "Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin"
        let selection: Set<Int32> = [
            node("\(toolchainBin)/swift-frontend"),
            node("Xcode.app/Contents/SharedFrameworks/LLDB.framework"),
            node("Xcode.app/Contents/Resources/Packages/CoreTypes.pkg"),
        ]
        let hovered = node("\(toolchainBin)/clang")

        func states() -> [(String, InspectorState)] {
            [
                ("full", InspectorState(tree: full, progress: 1)),
                ("streaming", InspectorState(tree: partial, progress: streamingProgress)),
                ("selected", InspectorState(tree: full, progress: 1, selection: selection, hovered: hovered, showsPane: true)),
            ]
        }

        let designs: [(String, (String, InspectorState) -> AnyView)] = [
            ("map", { name, state in
                AnyView(MapDesign(state: state, zoom: name == "selected" ? node("Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr") : nil))
            }),
            ("layers", { name, state in
                AnyView(LayersDesign(state: state, zoom: name == "selected" ? node("Xcode.app/Contents") : nil))
            }),
            ("stream", { _, state in AnyView(StreamDesign(state: state)) }),
            ("browser", { name, state in
                AnyView(BrowserDesign(
                    state: state,
                    expanded: name == "streaming" ? [] : [
                        node("Xcode.app/Contents/Developer"),
                        node("Xcode.app/Contents/Resources"),
                        node("Xcode.app/Contents/Resources/Packages"),
                    ]
                ))
            }),
        ]

        // The Map's selection state over the ZIP too: a small archive with a directory (its catalog is complete
        // at once, so no streaming state).
        let zip = try Listing.load(tsv: "\(data)/tree-zip.tsv", title: "tree-ditto.zip")
        let zipTree = ArchiveTree(listing: zip, prefix: zip.count)

        for (designName, make) in designs where only.isEmpty || only.contains(designName) {
            for (stateName, state) in states() {
                for scheme in [ColorScheme.light, .dark] {
                    let view = make(stateName, state)
                    try render(view, scheme: scheme, to: "\(output)/\(designName)-\(stateName)-\(scheme == .light ? "light" : "dark").png")
                }
            }
        }
        if only.isEmpty || only.contains("map") {
            for scheme in [ColorScheme.light, .dark] {
                try render(AnyView(MapDesign(state: InspectorState(tree: zipTree, progress: 1))), scheme: scheme, to: "\(output)/map-zip-\(scheme == .light ? "light" : "dark").png")
            }
            // The legend's isolation: Code clicked, every other family dimmed to the neutral.
            try render(AnyView(MapDesign(state: InspectorState(tree: full, progress: 1, isolated: .code))), scheme: .light, to: "\(output)/map-isolated-light.png")
        }
    }

    @MainActor
    static func render(_ view: AnyView, scheme: ColorScheme, to path: String) throws {
        let appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)!
        var written = false
        appearance.performAsCurrentDrawingAppearance {
            NSApp.appearance = appearance
            let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme))
            renderer.scale = 2
            guard let image = renderer.cgImage else { return }
            let rep = NSBitmapImageRep(cgImage: image)
            guard let png = rep.representation(using: .png, properties: [:]) else { return }
            written = FileManager.default.createFile(atPath: path, contents: png)
        }
        guard written else { throw CocoaError(.fileWriteUnknown) }
        print(path)
    }
}
