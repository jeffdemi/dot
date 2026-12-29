import DotCore
import XCTest

final class ModifierKeyGesturesTests: XCTestCase {
    // Flag words as macOS sends them: device bit plus the generic bit.
    private let rightCmd: UInt64 = 0x10 | 0x100000
    private let leftCmd: UInt64 = 0x08 | 0x100000
    private let rightOpt: UInt64 = 0x40 | 0x80000
    private let shift: UInt64 = 0x02 | 0x20000
    private let none: UInt64 = 0

    private func gestures() -> ModifierKeyGestures {
        ModifierKeyGestures(toggleKeyCode: 54, holdKeyCode: 61)
    }

    func testALoneRightCommandTapToggles() {
        var g = gestures()
        XCTAssertNil(g.handle(.modifier(keyCode: 54, flags: rightCmd), at: 0))
        XCTAssertEqual(g.handle(.modifier(keyCode: 54, flags: none), at: 0.1), .toggle)
    }

    func testRightCommandWithAKeyIsAShortcut() {
        var g = gestures()
        _ = g.handle(.modifier(keyCode: 54, flags: rightCmd), at: 0)
        XCTAssertNil(g.handle(.keyDown, at: 0.05))
        XCTAssertNil(g.handle(.modifier(keyCode: 54, flags: none), at: 0.1))
        // The next lone tap still works.
        _ = g.handle(.modifier(keyCode: 54, flags: rightCmd), at: 1)
        XCTAssertEqual(g.handle(.modifier(keyCode: 54, flags: none), at: 1.1), .toggle)
    }

    func testRightCommandWithAClickOrAnotherModifierIsAShortcut() {
        var g = gestures()
        _ = g.handle(.modifier(keyCode: 54, flags: rightCmd), at: 0)
        _ = g.handle(.mouseDown, at: 0.05)
        XCTAssertNil(g.handle(.modifier(keyCode: 54, flags: none), at: 0.1))

        _ = g.handle(.modifier(keyCode: 54, flags: rightCmd), at: 1)
        _ = g.handle(.modifier(keyCode: 56, flags: rightCmd | shift), at: 1.05)
        _ = g.handle(.modifier(keyCode: 56, flags: rightCmd), at: 1.08)
        XCTAssertNil(g.handle(.modifier(keyCode: 54, flags: none), at: 1.1))
    }

    func testLeftCommandIsNotTheToggle() {
        var g = gestures()
        XCTAssertNil(g.handle(.modifier(keyCode: 55, flags: leftCmd), at: 0))
        XCTAssertNil(g.handle(.modifier(keyCode: 55, flags: none), at: 0.1))
    }

    func testRightCommandPressedWhileLeftIsHeldDoesNotToggle() {
        var g = gestures()
        _ = g.handle(.modifier(keyCode: 55, flags: leftCmd), at: 0)
        _ = g.handle(.modifier(keyCode: 54, flags: leftCmd | rightCmd), at: 0.05)
        XCTAssertNil(g.handle(.modifier(keyCode: 54, flags: leftCmd), at: 0.1))
    }

    func testARealHoldStartsAndEnds() {
        var g = gestures()
        XCTAssertEqual(g.handle(.modifier(keyCode: 61, flags: rightOpt), at: 0), .holdStart)
        XCTAssertTrue(g.isHolding)
        XCTAssertEqual(g.handle(.modifier(keyCode: 61, flags: none), at: 2), .holdEnd)
        XCTAssertFalse(g.isHolding)
    }

    func testAQuickTapOfTheHoldKeyCancels() {
        var g = gestures()
        _ = g.handle(.modifier(keyCode: 61, flags: rightOpt), at: 0)
        XCTAssertEqual(g.handle(.modifier(keyCode: 61, flags: none), at: 0.1), .holdCancel)
    }

    func testAKeyEarlyInAHoldCancelsButLateIsIgnored() {
        var g = gestures()
        _ = g.handle(.modifier(keyCode: 61, flags: rightOpt), at: 0)
        XCTAssertEqual(g.handle(.keyDown, at: 0.1), .holdCancel)
        XCTAssertNil(g.handle(.modifier(keyCode: 61, flags: none), at: 0.5))

        _ = g.handle(.modifier(keyCode: 61, flags: rightOpt), at: 1)
        XCTAssertNil(g.handle(.keyDown, at: 1.5))
        XCTAssertEqual(g.handle(.modifier(keyCode: 61, flags: none), at: 3), .holdEnd)
    }

    func testAClickDuringAHoldIsFine() {
        var g = gestures()
        _ = g.handle(.modifier(keyCode: 61, flags: rightOpt), at: 0)
        XCTAssertNil(g.handle(.mouseDown, at: 0.05))
        XCTAssertEqual(g.handle(.modifier(keyCode: 61, flags: none), at: 1), .holdEnd)
    }

    func testTheHoldKeyWithAnotherModifierDownDoesNotStart() {
        var g = gestures()
        _ = g.handle(.modifier(keyCode: 56, flags: shift), at: 0)
        XCTAssertNil(g.handle(.modifier(keyCode: 61, flags: shift | rightOpt), at: 0.05))
        XCTAssertNil(g.handle(.modifier(keyCode: 61, flags: shift), at: 1))
    }

    func testTheModeFollowsTheTrigger() {
        XCTAssertEqual(
            RecordKeyInteraction.action(for: .release, trigger: .holdKey, configuredMode: .toggle, phase: .recording),
            .stop
        )
        XCTAssertEqual(
            RecordKeyInteraction.action(for: .release, trigger: .toggleKey, configuredMode: .hold, phase: .recording),
            .ignore
        )
    }
}
