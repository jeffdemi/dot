import ApplicationServices
import CoreGraphics
import DotCore
import Foundation

/// Records from lone modifier keys: one key toggles a take, another records
/// while held. A Carbon hot key cannot be a bare modifier, so this reads
/// `flagsChanged` from a session event tap, the way ``MouseButtonTrigger``
/// reads mouse buttons, and leaves the deciding to ``ModifierKeyGestures``.
///
/// The tap never takes a modifier or a typed key: they go on to the app they
/// were meant for, so the keys still work as Command and Option in shortcuts.
/// It does take the macro pad's keys (``padKeyCodes``), which are Dot's alone. Like the mouse
/// trigger it needs Accessibility, and waits for the grant if it is missing.
@MainActor
final class ModifierKeyTrigger {
    /// Called on the main thread with each gesture.
    var onGesture: ((ModifierKeyGestures.Output) -> Void)?
    /// Called on the main thread when one of ``padKeyCodes`` goes down.
    var onPadKey: ((Int64) -> Void)?

    /// Keys no Mac keyboard has (F18, F19, F20), sent by the macro pad. The
    /// tap takes them for itself, so no app ever sees a stray F18.
    nonisolated static let padKeyCodes: Set<Int64> = [79, 80, 90]

    /// Whether the hold key is down, as the main thread last heard.
    private(set) var isHoldActive = false

    private var context: ModifierTapContext?
    private var permissionObserver: NSObjectProtocol?
    private var generation = 0
    private var keys: (toggle: Int64?, hold: Int64?) = (nil, nil)

    var isListening: Bool { context != nil || permissionObserver != nil }

    func start(toggleKeyCode: Int64?, holdKeyCode: Int64?) {
        stop()
        keys = (toggleKeyCode, holdKeyCode)
        guard toggleKeyCode != nil || holdKeyCode != nil else { return }
        if !installTap() { waitForPermission() }
    }

    func stop() {
        generation += 1
        if let permissionObserver {
            DistributedNotificationCenter.default().removeObserver(permissionObserver)
            self.permissionObserver = nil
        }
        context?.stop()
        context = nil
        isHoldActive = false
    }

    private func installTap() -> Bool {
        let generation = self.generation
        let context = ModifierTapContext(
            gestures: ModifierKeyGestures(toggleKeyCode: keys.toggle, holdKeyCode: keys.hold),
            deliver: { [weak self] output in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.receive(output, generation: generation) }
                }
            },
            deliverPadKey: { [weak self] code in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.generation == generation else { return }
                        self.onPadKey?(code)
                    }
                }
            }
        )
        let mask = [CGEventType.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            .reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { @Sendable _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let consumed = Unmanaged<ModifierTapContext>.fromOpaque(userInfo)
                    .takeUnretainedValue()
                    .handle(type: type, event: event)
                return consumed ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(context).toOpaque()
        ) else {
            Log.shared.error("modifier.tap.failed")
            return false
        }
        if let permissionObserver {
            DistributedNotificationCenter.default().removeObserver(permissionObserver)
            self.permissionObserver = nil
        }
        CGEvent.tapEnable(tap: port, enable: false)
        context.run(port: port)
        self.context = context
        Log.shared.info("modifier.tap.started", [
            "toggle": .string(keys.toggle.map(String.init) ?? "none"),
            "hold": .string(keys.hold.map(String.init) ?? "none"),
        ])
        return true
    }

    private func receive(_ output: ModifierKeyGestures.Output, generation: Int) {
        guard generation == self.generation else { return }
        switch output {
        case .holdStart: isHoldActive = true
        case .holdEnd, .holdCancel: isHoldActive = false
        case .toggle: break
        }
        onGesture?(output)
    }

    private func waitForPermission() {
        let generation = self.generation
        permissionObserver = DistributedNotificationCenter.default().addObserver(
            forName: MouseButtonTrigger.accessibilityChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                for delay in MouseButtonTrigger.permissionReads {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.generation == generation,
                              self.permissionObserver != nil, AXIsProcessTrusted() else { return }
                        _ = self.installTap()
                    }
                }
            }
        }
    }
}

/// The part the tap's thread touches. The gesture state is read and written
/// on that thread only; the run loop is shared and guarded by the lock.
private final class ModifierTapContext: @unchecked Sendable {
    private var gestures: ModifierKeyGestures
    private let deliver: @Sendable (ModifierKeyGestures.Output) -> Void
    private let deliverPadKey: @Sendable (Int64) -> Void
    private var port: CFMachPort?
    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var stopped = false

    init(
        gestures: ModifierKeyGestures,
        deliver: @escaping @Sendable (ModifierKeyGestures.Output) -> Void,
        deliverPadKey: @escaping @Sendable (Int64) -> Void
    ) {
        self.gestures = gestures
        self.deliver = deliver
        self.deliverPadKey = deliverPadKey
    }

    func run(port: CFMachPort) {
        self.port = port
        let thread = Thread { [self] in
            lock.lock()
            guard !stopped, let port = self.port,
                  let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            else {
                lock.unlock()
                return
            }
            let current = CFRunLoopGetCurrent()
            runLoop = current
            CFRunLoopAddSource(current, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            lock.unlock()
            CFRunLoopRun()
        }
        thread.name = "Dot modifier trigger"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        let loop = runLoop
        lock.unlock()
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let loop { CFRunLoopStop(loop) }
    }

    /// Answers one event; `true` means the tap takes it.
    func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .keyDown || type == .keyUp {
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if ModifierKeyTrigger.padKeyCodes.contains(code) {
                if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    deliverPadKey(code)
                }
                return true
            }
        }
        let input: ModifierKeyGestures.Input
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        case .keyUp:
            return false
        case .flagsChanged:
            input = .modifier(
                keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                flags: event.flags.rawValue
            )
        case .keyDown:
            guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return false }
            input = .keyDown
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            input = .mouseDown
        default:
            return false
        }
        if let output = gestures.handle(input, at: ProcessInfo.processInfo.systemUptime) {
            deliver(output)
        }
        return false
    }
}
