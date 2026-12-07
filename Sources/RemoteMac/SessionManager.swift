import AppKit
import Foundation
import RDPSession

/// The ordered list of open session tabs and which one is active. Posts `didChange` on any change,
/// including a session's state or stats.
@MainActor
final class SessionManager {
    static let didChange = Notification.Name("SessionManager.didChange")

    private(set) var tabs: [SessionViewController] = []
    private(set) var activeID: UUID?
    /// False while the window is minimised, hidden or fully covered: then no session presents frames.
    private(set) var windowVisible = true

    var active: SessionViewController? { activeID.flatMap(tab(for:)) }
    var activeIndex: Int? { activeID.flatMap { id in tabs.firstIndex { $0.info.connectionID == id } } }

    func tab(for connectionID: UUID) -> SessionViewController? {
        tabs.first { $0.info.connectionID == connectionID }
    }

    func index(of connectionID: UUID) -> Int? {
        tabs.firstIndex { $0.info.connectionID == connectionID }
    }

    func state(for connectionID: UUID) -> SessionState? {
        tab(for: connectionID)?.state
    }

    func add(_ tab: SessionViewController) {
        guard self.tab(for: tab.info.connectionID) == nil else { return }
        tabs.append(tab)
        tab.onChange = { [weak self] _ in self?.notify() }
        select(tab.info.connectionID)
    }

    func select(_ connectionID: UUID) {
        guard tab(for: connectionID) != nil else { return }
        activeID = connectionID
        applyVisibility()
        notify()
    }

    /// 1-based, as in ⌘1 … ⌘9.
    func selectTab(number: Int) {
        guard number >= 1, number <= tabs.count else { return }
        select(tabs[number - 1].info.connectionID)
    }

    func selectNext() { cycle(by: 1) }
    func selectPrevious() { cycle(by: -1) }

    private func cycle(by step: Int) {
        guard !tabs.isEmpty else { return }
        let current = activeIndex ?? 0
        let next = (current + step + tabs.count) % tabs.count
        select(tabs[next].info.connectionID)
    }

    /// Disconnects and removes a tab; the neighbour to the right (else left) becomes active.
    func close(_ connectionID: UUID) {
        guard let index = index(of: connectionID) else { return }
        let tab = tabs.remove(at: index)
        tab.onChange = nil
        tab.setActive(false, windowVisible: windowVisible)
        tab.disconnect()
        if activeID == connectionID {
            activeID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].info.connectionID
        }
        applyVisibility()
        notify()
    }

    func closeAll() {
        for tab in tabs {
            tab.onChange = nil
            tab.disconnect()
        }
        tabs.removeAll()
        activeID = nil
        notify()
    }

    /// Disconnects every tab (a normal disconnect, never a log-off) and calls `completion` on the main
    /// queue once every session has finished disconnecting, or after `timeout` seconds at most.
    func closeAll(waitingUpTo timeout: TimeInterval, pollInterval: TimeInterval = 0.05,
                  completion: @escaping @MainActor () -> Void) {
        let closing = tabs
        closeAll()
        let deadline = Date().addingTimeInterval(timeout)
        func check() {
            if (closing.allSatisfy(\.hasFinished) && DrainingBackends.allFinished) || Date() >= deadline {
                completion()
            } else {
                // The main queue also runs while the app waits to terminate (modal panel run loop mode).
                DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) { MainActor.assumeIsolated { check() } }
            }
        }
        check()
    }

    func setWindowVisible(_ visible: Bool) {
        guard visible != windowVisible else { return }
        windowVisible = visible
        applyVisibility()
    }

    private func applyVisibility() {
        // Hide first, then show, so at most one session holds the clipboard at any moment.
        for tab in tabs where tab.info.connectionID != activeID {
            tab.setActive(false, windowVisible: windowVisible)
        }
        active?.setActive(true, windowVisible: windowVisible)
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
