import AppKit
import ApplicationServices
import Foundation

/// Thin Accessibility (AX) helpers for finding, moving and closing windows of other apps.
enum AX {
    static func app(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }

    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    static func windows(of pid: pid_t) -> [AXUIElement] {
        attribute(app(pid), kAXWindowsAttribute) ?? []
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute) ?? []
    }

    static func role(_ element: AXUIElement) -> String? { attribute(element, kAXRoleAttribute) }
    static func subrole(_ element: AXUIElement) -> String? { attribute(element, kAXSubroleAttribute) }
    static func title(_ element: AXUIElement) -> String? { attribute(element, kAXTitleAttribute) }

    static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    /// Window frame in global display coordinates (top-left origin, points).
    static func frame(_ window: AXUIElement) -> CGRect? {
        guard let positionValue: AXValue = attribute(window, kAXPositionAttribute),
              let sizeValue: AXValue = attribute(window, kAXSizeAttribute) else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position), AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    @discardableResult
    static func setFrame(_ window: AXUIElement, _ frame: CGRect) -> Bool {
        var position = frame.origin
        var size = frame.size
        guard let positionValue = AXValueCreate(.cgPoint, &position), let sizeValue = AXValueCreate(.cgSize, &size) else { return false }
        let a = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
        let b = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        // Position again: a size change can move the window when it would leave the screen.
        let c = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
        return a == .success && b == .success && c == .success
    }

    static func raise(_ window: AXUIElement) {
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    static func press(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// Presses the window's close button.
    static func close(_ window: AXUIElement) -> Bool {
        guard let button: AXUIElement = attribute(window, kAXCloseButtonAttribute) else { return false }
        return press(button)
    }

    static func focusedElement(of pid: pid_t) -> AXUIElement? {
        attribute(app(pid), kAXFocusedUIElementAttribute)
    }

    /// True when the focused element of `pid` is a secure text field owned by `pid` itself.
    static func focusedSecureField(of pid: pid_t) -> AXUIElement? {
        guard let element = focusedElement(of: pid), AX.pid(of: element) == pid,
              subrole(element) == (kAXSecureTextFieldSubrole as String) else { return nil }
        return element
    }

    /// Depth-first search under `root` (bounded), for prompt buttons and fields.
    static func find(in root: AXUIElement, maxDepth: Int = 8, where predicate: (AXUIElement) -> Bool) -> AXUIElement? {
        if predicate(root) { return root }
        guard maxDepth > 0 else { return nil }
        for child in children(root) {
            if let match = find(in: child, maxDepth: maxDepth - 1, where: predicate) { return match }
        }
        return nil
    }

    static func button(titled titles: Set<String>, in root: AXUIElement) -> AXUIElement? {
        find(in: root) { role($0) == (kAXButtonRole as String) && titles.contains(title($0) ?? "") }
    }
}

/// The app currently receiving keyboard events.
enum Frontmost {
    static func pid() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    /// Activates `pid` and waits until it is frontmost.
    @discardableResult
    static func activate(_ pid: pid_t, timeout: TimeInterval = 3) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        app.activate()
        return spin(timeout) { self.pid() == pid }
    }
}
