import AppKit
import Foundation
import Testing
import Unwrap

/// What a scroll over the inspector's map does, for each setting and key held: the decision ``MapScrolling`` makes and
/// the map applies.
struct MapScrollingTests {
    @Test func `a plain scroll zooms by default, and the Command key switches it to moving the map`() {
        let scrolling = MapScrolling()
        #expect(scrolling.effect(deltaX: 0, deltaY: 50, isPrecise: true, holding: []) == .zoom(1.25))
        #expect(scrolling.effect(deltaX: 0, deltaY: -50, isPrecise: true, holding: []) == .zoom(0.8))
        #expect(scrolling.effect(deltaX: 3, deltaY: -7, isPrecise: true, holding: .command) == .pan(CGSize(width: 3, height: -7)))
    }

    @Test func `set to move the map, a plain scroll moves it, and the chosen key zooms`() {
        let scrolling = MapScrolling(plainAction: .pan, modifier: .option)
        #expect(scrolling.effect(deltaX: -4, deltaY: 9, isPrecise: true, holding: []) == .pan(CGSize(width: -4, height: 9)))
        #expect(scrolling.effect(deltaX: 0, deltaY: 50, isPrecise: true, holding: .option) == .zoom(1.25))
        // Another key isn't the switch.
        #expect(scrolling.effect(deltaX: 0, deltaY: 5, isPrecise: true, holding: .command) == .pan(CGSize(width: 0, height: 5)))
    }

    @Test func `every key can be the switch`() {
        for modifier in MapScrolling.Modifier.allCases {
            let scrolling = MapScrolling(plainAction: .zoom, modifier: modifier)
            #expect(scrolling.action(holding: []) == .zoom)
            #expect(scrolling.action(holding: modifier.flag) == .pan, "\(modifier)")
            #expect(scrolling.action(holding: [modifier.flag, .function]) == .pan, "\(modifier) beside another flag")
        }
    }

    @Test func `a wheel's lines move the map by points, and zoom a notch at a time`() {
        let scrolling = MapScrolling(plainAction: .pan)
        #expect(scrolling.effect(deltaX: 0, deltaY: -2, isPrecise: false, holding: []) == .pan(CGSize(width: 0, height: -40)))
        let notch = MapScrolling().effect(deltaX: 0, deltaY: 1, isPrecise: false, holding: [])
        #expect(notch == .zoom(1.15))
    }

    @Test func `zooming leaves sideways swipes to others, except with Shift held`() {
        #expect(MapScrolling().effect(deltaX: 30, deltaY: 2, isPrecise: true, holding: []) == nil)
        // The system turns a wheel's scroll sideways with Shift held: as the switch to zooming, its sideways delta zooms.
        let shiftZooms = MapScrolling(plainAction: .pan, modifier: .shift)
        #expect(shiftZooms.effect(deltaX: 1, deltaY: 0, isPrecise: false, holding: .shift) == .zoom(1.15))
        // An event with no movement is taken, and does nothing.
        #expect(MapScrolling().effect(deltaX: 0, deltaY: 0, isPrecise: true, holding: []) == .zoom(1))
    }

    @Test func `the settings are read from the defaults, falling back for anything unset or unknown`() throws {
        let suite = "MapScrollingTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(MapScrolling(defaults: defaults) == MapScrolling(plainAction: .zoom, modifier: .command))
        defaults.set("pan", forKey: MapScrolling.actionKey)
        defaults.set("control", forKey: MapScrolling.modifierKey)
        #expect(MapScrolling(defaults: defaults) == MapScrolling(plainAction: .pan, modifier: .control))
        defaults.set("sideways", forKey: MapScrolling.actionKey)
        #expect(MapScrolling(defaults: defaults).plainAction == .zoom)
    }
}
