import AppKit

/// What scrolling over the inspector's map does (Settings, General): a plain scroll zooms or moves the map, and a
/// scroll with the chosen key held does the other. Pinching always zooms, and dragging always moves it.
///
/// Public for the unit tests: a pure decision from a scroll's deltas and the keys held, which ``MapPane`` applies.
public struct MapScrolling: Equatable, Sendable {
    public enum Action: String, CaseIterable, Sendable {
        case zoom
        case pan

        var other: Action {
            self == .zoom ? .pan : .zoom
        }
    }

    /// The key that switches a scroll to the other action.
    public enum Modifier: String, CaseIterable, Sendable {
        case command
        case option
        case control
        case shift

        public var flag: NSEvent.ModifierFlags {
            switch self {
            case .command: .command
            case .option: .option
            case .control: .control
            case .shift: .shift
            }
        }

        /// The key's symbol and name, as menus and Settings write them ("⌘ Command").
        public var title: LocalizedStringResource {
            switch self {
            case .command: .scrollKeyCommand
            case .option: .scrollKeyOption
            case .control: .scrollKeyControl
            case .shift: .scrollKeyShift
            }
        }
    }

    /// What a scroll event does to the map.
    public enum Effect: Equatable, Sendable {
        /// Zoom at the pointer by this factor (1: an event with no vertical movement, taken but doing nothing).
        case zoom(Double)
        /// Move the map by this many points, as a drag of this translation would.
        case pan(CGSize)
    }

    public static let actionKey = "MapScrollAction"
    public static let modifierKey = "MapScrollModifier"

    /// A wheel's line, in points, when a scroll moves the map: a mouse's scroll comes in lines, a trackpad's in points.
    static let pointsPerLine = 20.0

    /// What a scroll does with no key held.
    public var plainAction: Action
    public var modifier: Modifier

    public init(plainAction: Action = .zoom, modifier: Modifier = .command) {
        self.plainAction = plainAction
        self.modifier = modifier
    }

    /// The settings in `defaults`, with the defaults for anything unset or unknown. Read per event, so a change in
    /// Settings applies to the next scroll.
    public init(defaults: UserDefaults) {
        self.init(
            plainAction: defaults.string(forKey: Self.actionKey).flatMap(Action.init(rawValue:)) ?? .zoom,
            modifier: defaults.string(forKey: Self.modifierKey).flatMap(Modifier.init(rawValue:)) ?? .command
        )
    }

    public func action(holding flags: NSEvent.ModifierFlags) -> Action {
        flags.contains(modifier.flag) ? plainAction.other : plainAction
    }

    /// What a scroll event of these deltas (AppKit's `scrollingDeltaX`/`Y`: natural scrolling already applied, points
    /// when `isPrecise`, else lines) does, or `nil` when the map leaves it to others.
    ///
    /// Zooming takes mostly vertical scrolls: away from the person in, toward them out. A wheel's notch is 15%; a
    /// trackpad's or Magic Mouse's swipe is smooth, each event's factor capped so a flick's momentum (which carries on,
    /// decaying) can't fall a thousand times in. Sideways swipes aren't the map's while it zooms, except with ⇧ held:
    /// the system turns a mouse wheel's scroll sideways then, so the sideways delta zooms. Moving takes every
    /// direction, the map following the fingers as a scroll view's content does.
    public func effect(deltaX: Double, deltaY: Double, isPrecise: Bool, holding flags: NSEvent.ModifierFlags) -> Effect? {
        switch action(holding: flags) {
        case .zoom:
            let delta: Double
            if abs(deltaY) >= abs(deltaX) {
                delta = deltaY
            } else if flags.contains(.shift) {
                delta = deltaX
            } else {
                return nil
            }
            guard delta != 0 else { return .zoom(1) }
            return .zoom(isPrecise ? min(1.25, max(0.8, exp(delta * 0.005))) : pow(1.15, min(4, max(-4, delta))))
        case .pan:
            let scale = isPrecise ? 1 : Self.pointsPerLine
            return .pan(CGSize(width: deltaX * scale, height: deltaY * scale))
        }
    }
}
