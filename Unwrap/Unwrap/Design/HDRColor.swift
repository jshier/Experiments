import SwiftUI

// High dynamic range for the data colors (Unwrap/DESIGN.md, "HDR"): off by default, chosen in Settings › General
// (`MapPalette.usesHDRKey`). Each inspector window reads the setting once and puts it in its environment
// (`usesHDRColors`); a color made adaptive with `enableHDRIfNecessary(stops:)` resolves against that wherever it's drawn
// (a view's fill or foreground, or a canvas), so changing the setting redraws everything that uses one.
// The color sets in the asset catalog stay SDR: a color set can't follow an app setting, and the HDR step is an
// exposure of the SDR color, which tone-maps back to about itself on a display without headroom.

public extension EnvironmentValues {
    /// Whether data colors are drawn in high dynamic range: the setting, as the inspector window read it. Views that
    /// show them also need `.allowedDynamicRange(.high)`, and canvases the `.extendedLinear` color mode.
    @Entry var usesHDRColors = false
}

public extension Color {
    /// How much brighter the data hues are in HDR, in exposure stops: twice the light, where the display has the
    /// headroom (tone mapped back where it doesn't).
    static let hdrStops = 1.0

    /// This color, made `stops` exposure stops brighter where HDR colors are on (``EnvironmentValues/usesHDRColors``),
    /// as itself where they're off: resolved where it's drawn.
    func enableHDRIfNecessary(stops: Double = hdrStops) -> HDRAdaptiveColor {
        HDRAdaptiveColor(color: self, stops: stops)
    }
}

/// A color that's brighter where HDR colors are on: ``SwiftUI/Color/enableHDRIfNecessary(stops:)``.
public struct HDRAdaptiveColor: ShapeStyle {
    public let color: Color
    /// Exposure stops added in HDR; 0 or less leaves the color as it is (neutrals: brightening gray only glares).
    public let stops: Double

    public func resolve(in environment: EnvironmentValues) -> Color {
        resolved(usesHDR: environment.usesHDRColors)
    }

    /// The color to draw, for a canvas that resolves once per frame rather than per fill.
    public func resolved(usesHDR: Bool) -> Color {
        usesHDR && stops > 0 ? color.exposureAdjust(stops) : color
    }
}
