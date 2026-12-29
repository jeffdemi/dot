import AppKit
import ApplicationServices
import CoreGraphics
import DotCore

/// Drives the Claude desktop app from the macro pad: its own dictation, and
/// jumping between Claude Code sessions.
///
/// Both are the app's own keyboard shortcuts, posted as key events: Cmd+D
/// starts and stops dictation in the open session's composer, and
/// Cmd+Shift+] / Cmd+Shift+[ open the next and previous session. Posting keys
/// needs Accessibility, which Dot already has for pasting.
@MainActor
enum ClaudeDesktop {
    static let bundleID = "com.anthropic.claudefordesktop"

    private static let keyD: CGKeyCode = 2
    private static let keyRightBracket: CGKeyCode = 30
    private static let keyLeftBracket: CGKeyCode = 33

    static var isFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
    }

    /// Starts or stops Claude's own dictation. Claude must be in front.
    static func toggleDictation() {
        press(keyD, flags: .maskCommand)
        Log.shared.info("claude.dictation.toggled")
    }

    /// Brings Claude to the front, opening it if needed, and moves to the
    /// next (Cmd+Shift+]) or previous (Cmd+Shift+[) Claude Code session.
    /// Pressed again, it keeps moving.
    static func jumpSession(forward: Bool) {
        let key = forward ? keyRightBracket : keyLeftBracket
        let direction = forward ? "next" : "previous"
        if isFrontmost {
            press(key, flags: [.maskCommand, .maskShift])
            Log.shared.info("claude.session.jump", ["direction": .string(direction)])
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            Log.shared.warn("claude.missing")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error {
                Log.shared.warn("claude.open.failed", ["error": .string(error.localizedDescription)])
                return
            }
            Task { @MainActor in
                // Wait for Claude to take the keyboard, so the shortcut lands
                // in Claude and not in the app that was in front.
                for _ in 0 ..< 40 where !isFrontmost {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard isFrontmost else {
                    Log.shared.warn("claude.activate.timeout")
                    return
                }
                press(key, flags: [.maskCommand, .maskShift])
                Log.shared.info("claude.session.jump", ["direction": .string(direction), "opened": .bool(true)])
            }
        }
    }

    // MARK: - Stop and send

    private static var app: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    /// Asks Claude (an Electron app) to build its accessibility tree, which it
    /// only does for a client that asks. Called when its dictation starts, so
    /// the tree is ready by the time the words have to be read.
    static func prepareAccessibility() {
        guard let pid = app?.processIdentifier else { return }
        let element = AXUIElementCreateApplication(pid)
        let result = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        Log.shared.info("claude.ax.prepared", ["result": .int(Int(result.rawValue))])
    }

    /// The text of the element that has the keyboard in Claude: the composer,
    /// while dictating. `nil` when Claude does not say.
    static func composerText() -> String? {
        guard let pid = app?.processIdentifier else { return nil }
        let element = AXUIElementCreateApplication(pid)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focused as! AXUIElement, kAXValueAttribute as CFString, &value
        ) == .success else { return nil }
        return value as? String
    }

    /// Stops Claude's dictation, waits for the words to stop changing in the
    /// composer, and presses Return.
    ///
    /// Claude finishes (and may clean up) the words after dictation stops, so
    /// Return waits until the composer has held still for ``settle``. When the
    /// composer cannot be read, it waits ``blindWait`` instead. An empty
    /// composer is never sent.
    static func stopDictationAndSend() async {
        let settle: Double = 0.7
        let blindWait: Double = 2.0
        let limit: Double = 8.0
        let before = composerText()
        toggleDictation()
        let start = Date()
        var last = before
        var lastChange = start
        var readable = before != nil
        var sent = false
        while Date().timeIntervalSince(start) < limit {
            try? await Task.sleep(for: .milliseconds(100))
            let now = composerText()
            if now != nil { readable = true }
            if now != last {
                last = now
                lastChange = Date()
            }
            let elapsed = Date().timeIntervalSince(start)
            let still = Date().timeIntervalSince(lastChange)
            if readable {
                guard let text = last, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                if elapsed >= 0.8, still >= settle { sent = true; break }
            } else if elapsed >= blindWait {
                sent = true
                break
            }
        }
        let elapsedMS = Int(Date().timeIntervalSince(start) * 1000)
        guard sent, isFrontmost else {
            Log.shared.warn("claude.send.skipped", [
                "readable": .bool(readable),
                "characters": .int(last?.count ?? -1),
                "frontmost": .bool(isFrontmost),
                "waited_ms": .int(elapsedMS),
            ])
            return
        }
        press(36, flags: [])
        Log.shared.info("claude.send", [
            "readable": .bool(readable),
            "characters_before": .int(before?.count ?? -1),
            "characters": .int(last?.count ?? -1),
            "waited_ms": .int(elapsedMS),
        ])
    }

    private static func press(_ key: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }
}
