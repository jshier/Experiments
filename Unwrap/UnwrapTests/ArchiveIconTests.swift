import AppKit
import BytesTesting
import BytesTestSupport
import Foundation
import Testing
import Unwrap

@Suite(.ownThreads(timeLimit: .seconds(20)))
struct ArchiveIconTests {
    /// At each display's scale, the pixels `NSImage` draws there: the same rendition of the icon, not another size's.
    @Test(arguments: [16, 32, 64] as [CGFloat], [1, 2] as [CGFloat])
    func `an icon is what NSWorkspace's draws`(side: CGFloat, scale: CGFloat) async throws {
        let directory = try TemporaryDirectory(prefix: "UnwrapTests")
        defer { directory.remove() }
        let file = directory.url.appending(path: "Photos.zip")
        try Data("PK".utf8).write(to: file)
        let icon = try #require(await ArchiveIconModel.image(for: ArchiveIconModel.Lookup(archive: file, side: side, scale: scale)))
        let pixels = Int(side * scale)
        #expect(icon.width == pixels && icon.height == pixels)

        let place = CGRect(x: 0, y: 0, width: side, height: side)
        let shown = try Self.pixels(pixels, scale: scale) { $0.draw(icon, in: place) }
        let expected = try Self.pixels(pixels, scale: scale) { context in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            NSWorkspace.shared.icon(forFile: file.path(percentEncoded: false)).draw(in: place)
            NSGraphicsContext.restoreGraphicsState()
        }
        let differences = zip(shown, expected).map { abs(Int($0) - Int($1)) }
        // Rounding between color spaces; another rendition differs by over 100 at its edges.
        #expect(differences.max()! <= 8, "\(side) pt at \(scale)x: up to \(differences.max()!)")
        #expect(expected.contains { $0 != expected[0] })
    }

    /// A lookup that takes longer than the one after it: the later one's icon stays.
    @Test func `a late icon doesn't replace a newer one`() async throws {
        let image = try #require(try Self.context(1, scale: 1).makeImage()), newer = try #require(try Self.context(2, scale: 1).makeImage())
        let found = Watched(false), asked = Watched(0)
        let model = await ArchiveIconModel { lookup in
            asked.update { $0 += 1 }
            guard lookup.turn == 0 else { return newer }
            await found.until { $0 }
            return image
        }
        let lookup = ArchiveIconModel.Lookup(archive: URL(filePath: "/a.zip"), side: 32, scale: 2)
        async let slow: Void = model.show(lookup)
        await asked.until { $0 == 1 }
        // The app became active: the same file, asked about again.
        var again = lookup
        again.turn = 1
        await model.show(again)
        #expect(await model.icon?.width == 2)
        found.update { $0 = true }
        await slow
        #expect(await model.icon?.width == 2)
    }

    private static func context(_ pixels: Int, scale: CGFloat) throws -> CGContext {
        let context = try #require(CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.scaleBy(x: scale, y: scale)
        return context
    }

    /// What `draw` leaves in a square of `pixels`, over gray.
    private static func pixels(_ pixels: Int, scale: CGFloat, _ draw: (CGContext) -> Void) throws -> [UInt8] {
        let context = try context(pixels, scale: scale)
        context.interpolationQuality = .high
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        draw(context)
        // Unsafe: the context's own bitmap. Safe: `pixels` rows of `pixels * 4` bytes, copied while the context is alive.
        return withExtendedLifetime(context) { unsafe Array(UnsafeRawBufferPointer(start: context.data!, count: pixels * pixels * 4)) }
    }
}
