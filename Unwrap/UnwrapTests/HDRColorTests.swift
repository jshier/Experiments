import SwiftUI
import Testing
import Unwrap

/// `enableHDRIfNecessary`: the data colors brighten by their stops only where the HDR setting is on.
struct HDRColorTests {
    static let blue = Color(.sRGB, red: 0.2, green: 0.5, blue: 1)

    @Test func `a color stays SDR until HDR colors are on, then gains its stops`() {
        var environment = EnvironmentValues()
        let style = Self.blue.enableHDRIfNecessary()
        let sdr = style.resolve(in: environment).resolveHDR(in: environment)
        environment.usesHDRColors = true
        let hdr = style.resolve(in: environment).resolveHDR(in: environment)

        // One stop: twice the linear light in each channel, past 1 where the color was brightest.
        #expect(abs(hdr.linearRed - 2 * sdr.linearRed) < 0.001)
        #expect(abs(hdr.linearGreen - 2 * sdr.linearGreen) < 0.001)
        #expect(abs(hdr.linearBlue - 2 * sdr.linearBlue) < 0.001)
        #expect(hdr.linearBlue > 1)
        #expect(sdr.linearBlue <= 1)
    }

    @Test func `no stops leaves a color as it is, even in HDR`() {
        var environment = EnvironmentValues()
        environment.usesHDRColors = true
        let unchanged = Self.blue.enableHDRIfNecessary(stops: 0).resolve(in: environment).resolveHDR(in: environment)
        let plain = Self.blue.resolveHDR(in: environment)
        #expect(unchanged.linearRed == plain.linearRed)
        #expect(unchanged.linearBlue == plain.linearBlue)
    }

    @Test func `a canvas's resolution matches the environment's`() {
        var environment = EnvironmentValues()
        environment.usesHDRColors = true
        let style = Self.blue.enableHDRIfNecessary(stops: 0.5)
        let fromEnvironment = style.resolve(in: environment).resolveHDR(in: environment)
        let fromCanvas = style.resolved(usesHDR: true).resolveHDR(in: environment)
        #expect(fromEnvironment.linearBlue == fromCanvas.linearBlue)
    }
}
