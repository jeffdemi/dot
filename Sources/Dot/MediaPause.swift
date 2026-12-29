import AppKit
import CoreAudio
import DotCore
import Foundation

/// Pauses Spotify and YouTube (in Chrome) while a take records, and plays
/// exactly what it paused again after. It never starts something that was not
/// playing.
///
/// Each player is asked directly, because nothing system-wide can be trusted:
/// macOS answers "not playing" to untrusted apps about Now Playing, Spotify
/// keeps its audio output open while paused, and the Play/Pause media key
/// *toggles* whatever owns Now Playing, which may be a paused player.
///
/// - Spotify: asked its player state over Apple Events; paused only when
///   playing, resumed with `play`.
/// - Chrome: only when it is making sound, each tab runs a line of JavaScript
///   that pauses playing `<video>`/`<audio>` and tags them, and resume plays
///   only the tagged ones. Needs Chrome's View > Developer > Allow JavaScript
///   from Apple Events.
///
/// Apple Events block, so every step runs on one serial queue: a resume always
/// runs after the pause it undoes.
@MainActor
final class MediaPause {
    private struct Paused: Sendable {
        var players: [String] = []
        var chromeTabs = false
        var isEmpty: Bool { players.isEmpty && !chromeTabs }
    }

    nonisolated static let spotify = "com.spotify.client"
    nonisolated static let chrome = "com.google.Chrome"

    private nonisolated static let queue = DispatchQueue(label: "dot.media", qos: .userInitiated)
    /// Touched only on ``queue``.
    private nonisolated(unsafe) static var paused = Paused()

    /// A take started: pause what is playing, if anything is.
    func pauseIfPlaying() {
        Self.queue.async { Self.pauseNow() }
    }

    /// The take ended: play again what the take paused.
    func resume() {
        Self.queue.async { Self.resumeNow() }
    }

    // MARK: - On the queue

    private nonisolated static func pauseNow() {
        guard paused.isEmpty else { return }
        var next = Paused()
        var notes: [String: LogValue] = [:]
        for player in [spotify] where isRunning(player) {
            let answer = run("""
                tell application id "\(player)"
                    if player state is playing then
                        pause
                        return "paused"
                    end if
                end tell
                return "idle"
                """)
            if answer == "paused" { next.players.append(player) }
            notes[player] = .string(answer ?? "error")
        }
        let sounding = appsMakingSound()
        if sounding.contains(where: { $0.hasPrefix(chrome) }), isRunning(chrome) {
            let count = Int(run(chromeScript(pauseJS)) ?? "") ?? -1
            next.chromeTabs = count > 0
            notes["chrome"] = .string(count < 0 ? "javascript blocked" : "\(count) paused")
        }
        paused = next
        notes["paused"] = .bool(!next.isEmpty)
        Log.shared.info("media.pause", notes)
    }

    private nonisolated static func resumeNow() {
        let was = paused
        paused = Paused()
        guard !was.isEmpty else { return }
        for player in was.players {
            _ = run("tell application id \"\(player)\" to play")
        }
        if was.chromeTabs { _ = run(chromeScript(resumeJS)) }
        Log.shared.info("media.resumed", [
            "players": .string(was.players.joined(separator: ",")),
            "chrome": .bool(was.chromeTabs),
        ])
    }

    private nonisolated static func isRunning(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// Runs AppleScript and returns its result as text, or `nil` on error
    /// (including a refused Automation permission).
    private nonisolated static func run(_ source: String) -> String? {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            Log.shared.warn("media.applescript.failed", [
                "error": .string((error[NSAppleScript.errorMessage] as? String) ?? "unknown"),
            ])
            return nil
        }
        return result?.stringValue
    }

    // MARK: - Chrome

    private nonisolated static let pauseJS =
        "(()=>{let n=0;for(const m of document.querySelectorAll('video,audio')){"
        + "if(!m.paused&&!m.ended&&!m.muted){m.pause();m.setAttribute('data-dot-paused','1');n++}}return n})()"
    private nonisolated static let resumeJS =
        "(()=>{let n=0;for(const m of document.querySelectorAll('[data-dot-paused]')){"
        + "m.removeAttribute('data-dot-paused');m.play();n++}return n})()"

    /// Runs `javascript` in every Chrome tab and returns the sum of its
    /// results, or -1 when Chrome refuses JavaScript from Apple Events.
    private nonisolated static func chromeScript(_ javascript: String) -> String {
        """
        tell application id "\(chrome)"
            set total to 0
            set blocked to false
            repeat with w in windows
                repeat with t in tabs of w
                    try
                        set total to total + (execute t javascript "\(javascript)")
                    on error
                        set blocked to true
                    end try
                end repeat
            end repeat
            if blocked and total is 0 then return -1
            return total
        end tell
        """
    }

    // MARK: - Audio output

    /// Bundle ids of the other processes sending sound to an output now.
    nonisolated static func appsMakingSound() -> [String] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        return ids.compactMap { id in
            guard integer(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1,
                  integer(id, kAudioProcessPropertyPID, pid_t(0)) != me
            else { return nil }
            return bundleID(id) ?? "unknown"
        }
    }

    private nonisolated static func integer<T: FixedWidthInteger>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private nonisolated static func bundleID(_ object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
