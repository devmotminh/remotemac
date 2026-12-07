import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// Checks that must hold before the harness posts a single synthetic event.
enum Preflight {
    struct Status: Codable {
        var accessibility: Bool
        var screenRecording: Bool
        var screenLocked: Bool
        var secureEventInput: Bool
        var capsLock: Bool
    }

    static func status() -> Status {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
        return Status(accessibility: AXIsProcessTrusted(), screenRecording: CGPreflightScreenCaptureAccess(),
                      screenLocked: locked, secureEventInput: IsSecureEventInputEnabled(),
                      capsLock: CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift))
    }

    /// Throws a PENDING-USER style error when a GUI run cannot proceed safely.
    static func requireGUI(needsCapture: Bool) throws {
        let s = status()
        if s.screenLocked { throw PendingUser("The Mac screen is locked; GUI checks need an unlocked session (the harness never types the login password).") }
        if !s.accessibility { throw PendingUser("Accessibility is not granted to the terminal running the harness.") }
        if needsCapture, !s.screenRecording { throw PendingUser("Screen Recording is not granted to the terminal running the harness.") }
        if s.secureEventInput { throw PendingUser("Secure Event Input is active (a password field has focus somewhere); synthetic keys would be dropped.") }
        if s.capsLock { throw PendingUser("Caps Lock is on; turn it off so typed text is predictable.") }
    }
}

/// A GUI precondition only the user can fix: the subcommand reports PENDING-USER.
struct PendingUser: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// Synthetic keyboard and mouse input through the HID event tap (reaches the frontmost app
/// exactly as a physical keyboard would, including the input method).
enum KeyInjector {
    private static let source = CGEventSource(stateID: .hidSystemState)
    /// Device-dependent bit for the right Command key (NX_DEVICERCMDKEYMASK).
    static let rightCommandDeviceFlag = CGEventFlags(rawValue: 0x10)

    struct Modifiers: OptionSet {
        let rawValue: Int
        static let shift = Modifiers(rawValue: 1)
        static let command = Modifiers(rawValue: 2)
        static let option = Modifiers(rawValue: 4)
        static let control = Modifiers(rawValue: 8)
        /// The right Command key, which RemoteMac maps to the Windows key.
        static let rightCommand = Modifiers(rawValue: 16)

        var flags: CGEventFlags {
            var flags: CGEventFlags = []
            if contains(.shift) { flags.insert(.maskShift) }
            if contains(.command) || contains(.rightCommand) { flags.insert(.maskCommand) }
            if contains(.rightCommand) { flags.insert(KeyInjector.rightCommandDeviceFlag) }
            if contains(.option) { flags.insert(.maskAlternate) }
            if contains(.control) { flags.insert(.maskControl) }
            return flags
        }

        var keyCodes: [UInt16] {
            var codes: [UInt16] = []
            if contains(.control) { codes.append(VirtualKey.control) }
            if contains(.option) { codes.append(VirtualKey.option) }
            if contains(.command) { codes.append(VirtualKey.command) }
            if contains(.rightCommand) { codes.append(VirtualKey.rightCommand) }
            if contains(.shift) { codes.append(VirtualKey.shift) }
            return codes
        }
    }

    private static func post(_ keyCode: UInt16, down: Bool, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { return }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    /// Presses a key with modifiers (modifier keys go down first and up last, like a person).
    /// Returns the host time of the key-down post.
    @discardableResult
    static func press(_ keyCode: UInt16, modifiers: Modifiers = [], hold: TimeInterval = 0.012) -> UInt64 {
        var flags: CGEventFlags = []
        let modifierKeys = modifiers.keyCodes
        var active = Modifiers()
        for (code, option) in zip(modifierKeys, modifierOptions(modifiers)) {
            active.insert(option)
            flags = active.flags
            post(code, down: true, flags: flags)
            usleep(8_000)
        }
        let t0 = HostClock.now()
        post(keyCode, down: true, flags: modifiers.flags)
        usleep(useconds_t(hold * 1_000_000))
        post(keyCode, down: false, flags: modifiers.flags)
        for (code, option) in zip(modifierKeys, modifierOptions(modifiers)).reversed() {
            usleep(8_000)
            active.remove(option)
            post(code, down: false, flags: active.flags)
        }
        return t0
    }

    private static func modifierOptions(_ modifiers: Modifiers) -> [Modifiers] {
        [Modifiers.control, .option, .command, .rightCommand, .shift].filter { modifiers.contains($0) }
    }

    /// Types strokes with a random pause in `pacingMs` between keys, pumping events meanwhile.
    static func type(_ strokes: [KeyStroke], pacingMs: ClosedRange<Int> = 30...50) {
        for stroke in strokes {
            press(stroke.keyCode, modifiers: stroke.shift ? .shift : [])
            spin(Double(Int.random(in: pacingMs)) / 1000)
        }
    }

    /// Types ASCII on the ABC layout.
    static func typeABC(_ text: String, pacingMs: ClosedRange<Int> = 12...20) throws {
        type(try ABCLayout.strokes(for: text), pacingMs: pacingMs)
    }

    /// A line-unit scroll at `point` (global display coordinates, top-left origin). Positive is up.
    @discardableResult
    static func scroll(lines: Int32, at point: CGPoint) -> UInt64 {
        moveMouse(to: point)
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0)
        else { return HostClock.now() }
        event.location = point
        let t0 = HostClock.now()
        event.post(tap: .cghidEventTap)
        return t0
    }

    static func moveMouse(to point: CGPoint) {
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    static func click(at point: CGPoint) {
        moveMouse(to: point)
        usleep(30_000)
        CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(40_000)
        CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }
}

/// Text Input Sources: selection, enabling and restoring.
enum InputSources {
    static let simpleTelex = "com.apple.inputmethod.VietnameseIM.VietnameseSimpleTelex"
    static let telex = "com.apple.inputmethod.VietnameseIM.VietnameseTelex"
    static let abcCandidates = ["com.apple.keylayout.ABC", "com.apple.keylayout.US"]

    static func id(of source: TISInputSource) -> String? {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    static func find(_ id: String, includeAllInstalled: Bool) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, includeAllInstalled)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        return list.first
    }

    static func currentID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return id(of: source)
    }

    static func isEnabled(_ id: String) -> Bool { find(id, includeAllInstalled: false) != nil }

    /// Enables `id` if needed (and disables it again on exit). Returns false if not installed.
    static func ensureEnabled(_ id: String) -> Bool {
        if isEnabled(id) { return true }
        guard let source = find(id, includeAllInstalled: true) else { return false }
        guard TISEnableInputSource(source) == noErr else { return false }
        Log.info("enabled input source \(id) for this run")
        Cleanup.shared.add("disable input source enabled by the harness") {
            if let source = find(id, includeAllInstalled: true) { TISDisableInputSource(source) }
        }
        return true
    }

    /// Selects `id` and waits until it is current; then a 300 ms settle.
    static func select(_ id: String, timeout: TimeInterval = 3) -> Bool {
        guard let source = find(id, includeAllInstalled: false), TISSelectInputSource(source) == noErr else { return false }
        let ok = spin(timeout) { currentID() == id }
        spin(0.3)
        return ok
    }

    /// Saves the current source and restores it on exit, including on signals.
    static func saveAndRestoreOnExit() {
        guard let original = currentID() else { return }
        Cleanup.shared.add("restore input source") {
            if currentID() != original, let source = find(original, includeAllInstalled: false) {
                TISSelectInputSource(source)
            }
        }
    }

    static func abcID() -> String? {
        abcCandidates.first { isEnabled($0) } ?? abcCandidates.first { ensureEnabled($0) }
    }
}
