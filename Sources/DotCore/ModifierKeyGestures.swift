import Foundation

/// Turns the raw modifier and key events of a session event tap into the two
/// record gestures that use a single modifier key on its own: one key that
/// toggles a take, and one that records while it is held.
///
/// A modifier on its own is also half of every shortcut, so the rules are
/// about telling a lone press from a chord:
///
/// - The toggle key fires on its *release*, and only when nothing else was
///   pressed while it was down: Right Command then C is a copy, not a take.
/// - The hold key starts the take as it goes down, so no word is lost. Any
///   other key, or another modifier, inside the first ``chordWindow`` means a
///   shortcut was meant, and the take is cancelled. After that the take is the
///   person's: keys and clicks are ignored until the key comes up.
/// - A hold released inside ``chordWindow`` was a tap, not a take, and is
///   cancelled too.
///
/// Pure: the tap feeds it events and acts on what it returns.
public struct ModifierKeyGestures: Sendable, Equatable {
    public enum Output: Sendable, Equatable {
        /// The toggle key was pressed and released on its own.
        case toggle
        /// The hold key went down on its own.
        case holdStart
        /// The hold key came up after a real hold.
        case holdEnd
        /// The hold turned out to be a tap or a shortcut: drop the take.
        case holdCancel
    }

    public enum Input: Sendable, Equatable {
        /// A `flagsChanged` event: `keyCode` is the modifier that changed and
        /// `flags` the event's full flag word, device bits included.
        case modifier(keyCode: Int64, flags: UInt64)
        /// A key that types went down.
        case keyDown
        /// A mouse button went down.
        case mouseDown
    }

    /// How long a hold must last, and how long a chord can still cancel it.
    public static let chordWindow: TimeInterval = 0.3

    public var toggleKeyCode: Int64?
    public var holdKeyCode: Int64?

    private var toggleDown = false
    private var toggleDirty = false
    private var holdStartedAt: TimeInterval?

    public init(toggleKeyCode: Int64?, holdKeyCode: Int64?) {
        self.toggleKeyCode = toggleKeyCode
        self.holdKeyCode = holdKeyCode
    }

    /// Whether the hold key is down and owns a take.
    public var isHolding: Bool { holdStartedAt != nil }

    public mutating func handle(_ input: Input, at time: TimeInterval) -> Output? {
        switch input {
        case .keyDown:
            if toggleDown { toggleDirty = true }
            return chordDuringHold(at: time)
        case .mouseDown:
            // A click while holding is fine: clicking into a field and then
            // talking is a normal thing to do.
            if toggleDown { toggleDirty = true }
            return nil
        case let .modifier(keyCode, flags):
            let down = Self.isDown(keyCode: keyCode, flags: flags)
            if keyCode == toggleKeyCode {
                if down {
                    toggleDown = true
                    toggleDirty = Self.othersDown(except: keyCode, flags: flags)
                    return chordDuringHold(at: time)
                }
                guard toggleDown else { return nil }
                toggleDown = false
                return toggleDirty ? nil : .toggle
            }
            if keyCode == holdKeyCode {
                if down {
                    if toggleDown { toggleDirty = true }
                    guard !Self.othersDown(except: keyCode, flags: flags) else { return nil }
                    holdStartedAt = time
                    return .holdStart
                }
                guard let started = holdStartedAt else { return nil }
                holdStartedAt = nil
                return time - started < Self.chordWindow ? .holdCancel : .holdEnd
            }
            // Some other modifier moved.
            guard down else { return nil }
            if toggleDown { toggleDirty = true }
            return chordDuringHold(at: time)
        }
    }

    private mutating func chordDuringHold(at time: TimeInterval) -> Output? {
        guard let started = holdStartedAt, time - started < Self.chordWindow else { return nil }
        holdStartedAt = nil
        return .holdCancel
    }

    // MARK: - Flag bits

    /// The device-dependent bit macOS sets in a flag word while the modifier
    /// with `keyCode` is down (IOKit's `NX_DEVICE…KEYMASK`, and the secondary
    /// Fn bit for fn, which has no device bit).
    public static func deviceBit(forKeyCode keyCode: Int64) -> UInt64? {
        switch keyCode {
        case 59: 0x0000_0001 // left control
        case 56: 0x0000_0002 // left shift
        case 60: 0x0000_0004 // right shift
        case 55: 0x0000_0008 // left command
        case 54: 0x0000_0010 // right command
        case 58: 0x0000_0020 // left option
        case 61: 0x0000_0040 // right option
        case 62: 0x0000_2000 // right control
        case 63: 0x0080_0000 // fn
        default: nil
        }
    }

    static let modifierKeyCodes: [Int64] = [59, 56, 60, 55, 54, 58, 61, 62, 63]

    static func isDown(keyCode: Int64, flags: UInt64) -> Bool {
        guard let bit = deviceBit(forKeyCode: keyCode) else { return false }
        return flags & bit != 0
    }

    static func othersDown(except keyCode: Int64, flags: UInt64) -> Bool {
        modifierKeyCodes.contains { $0 != keyCode && isDown(keyCode: $0, flags: flags) }
    }
}
