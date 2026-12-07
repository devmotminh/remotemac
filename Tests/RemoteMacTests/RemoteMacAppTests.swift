import AppKit
import ConnectionKit
import InputEngine
import IOSurface
import QuartzCore
import RDPSession
import XCTest
@testable import RemoteMac

final class KeyEventMappingTests: XCTestCase {
    func testDeviceBitsSeparateLeftAndRight() {
        let command = NSEvent.ModifierFlags.command.rawValue
        XCTAssertEqual(KeyEventMapping.modifiers(rawFlags: command | 0x08), [.leftCommand])
        XCTAssertEqual(KeyEventMapping.modifiers(rawFlags: command | 0x10), [.rightCommand])
        XCTAssertEqual(KeyEventMapping.modifiers(rawFlags: command | 0x18), [.leftCommand, .rightCommand])
        let option = NSEvent.ModifierFlags.option.rawValue
        XCTAssertEqual(KeyEventMapping.modifiers(rawFlags: option | 0x40), [.rightOption])
        let control = NSEvent.ModifierFlags.control.rawValue
        XCTAssertEqual(KeyEventMapping.modifiers(rawFlags: control | 0x2000), [.rightControl])
        let shift = NSEvent.ModifierFlags.shift.rawValue
        XCTAssertEqual(KeyEventMapping.modifiers(rawFlags: shift | 0x02 | 0x04), [.leftShift, .rightShift])
    }

    func testGenericBitWithoutDeviceBitCountsAsLeft() {
        XCTAssertEqual(KeyEventMapping.modifiers(rawFlags: NSEvent.ModifierFlags.command.rawValue), [.leftCommand])
    }

    func testCapsLockAndFunction() {
        let raw = NSEvent.ModifierFlags.capsLock.rawValue | NSEvent.ModifierFlags.function.rawValue
        XCTAssertEqual(KeyEventMapping.modifiers(rawFlags: raw), [.capsLock, .function])
    }

    func testFlagsChangedDirection() {
        XCTAssertEqual(KeyEventMapping.flagsChangedEvent(keyCode: 0x37, modifiers: [.leftCommand])?.isDown, true)
        XCTAssertEqual(KeyEventMapping.flagsChangedEvent(keyCode: 0x37, modifiers: [])?.isDown, false)
        XCTAssertEqual(KeyEventMapping.flagsChangedEvent(keyCode: 0x36, modifiers: [.leftCommand])?.isDown, false)
        // Caps Lock: every event is one press.
        XCTAssertEqual(KeyEventMapping.flagsChangedEvent(keyCode: 0x39, modifiers: [])?.isDown, true)
        XCTAssertNil(KeyEventMapping.flagsChangedEvent(keyCode: 0x00, modifiers: []))
    }

    func testLeftCommandOnlyDrivesTabHints() {
        let command = NSEvent.ModifierFlags.command.rawValue
        XCTAssertTrue(KeyEventMapping.isLeftCommandOnly(rawFlags: command | 0x08))
        XCTAssertTrue(KeyEventMapping.isLeftCommandOnly(rawFlags: command | 0x08 | NSEvent.ModifierFlags.capsLock.rawValue))
        XCTAssertFalse(KeyEventMapping.isLeftCommandOnly(rawFlags: command | 0x10))
        XCTAssertFalse(KeyEventMapping.isLeftCommandOnly(rawFlags: command | 0x08 | NSEvent.ModifierFlags.shift.rawValue | 0x02))
        XCTAssertFalse(KeyEventMapping.isLeftCommandOnly(rawFlags: 0))
    }

    func testTranslatorKeepsLeftCommandShortcutsLocal() {
        // ⌘1 with the left key is a local tab switch; with the right key it goes to Windows as Win+1.
        let translator = KeyTranslator(mode: .auto)
        let left = MacKeyEvent(keyCode: 0x12, isDown: true, modifiers: [.leftCommand], characters: "1", charactersIgnoringModifiers: "1")
        XCTAssertEqual(translator.translate(left), .local(.selectTab(1)))
        let right = MacKeyEvent(keyCode: 0x12, isDown: true, modifiers: [.rightCommand], characters: "1", charactersIgnoringModifiers: "1")
        if case .local = translator.translate(right) { XCTFail("right ⌘1 must be forwarded") }
    }
}

final class SessionGeometryTests: XCTestCase {
    func testFitRectLetterboxes() {
        let fit = SessionGeometry.fitRect(content: CGSize(width: 1920, height: 1080), in: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        XCTAssertEqual(fit.width, 1000, accuracy: 0.001)
        XCTAssertEqual(fit.height, 562.5, accuracy: 0.001)
        XCTAssertEqual(fit.midY, 500, accuracy: 0.001)
    }

    func testRemotePointFlipsYAndScales() {
        let bounds = CGRect(x: 0, y: 0, width: 960, height: 540)
        let remote = CGSize(width: 1920, height: 1080)
        let topLeft = SessionGeometry.remotePoint(viewPoint: CGPoint(x: 0, y: 540), viewBounds: bounds, remote: remote)
        XCTAssertEqual(topLeft?.x, 0)
        XCTAssertEqual(topLeft?.y, 0)
        let centre = SessionGeometry.remotePoint(viewPoint: CGPoint(x: 480, y: 270), viewBounds: bounds, remote: remote)
        XCTAssertEqual(centre?.x, 960)
        XCTAssertEqual(centre?.y, 540)
        let outside = SessionGeometry.remotePoint(viewPoint: CGPoint(x: 5000, y: -20), viewBounds: bounds, remote: remote)
        XCTAssertEqual(outside?.x, 1919)
        XCTAssertEqual(outside?.y, 1079)
        XCTAssertNil(SessionGeometry.remotePoint(viewPoint: .zero, viewBounds: bounds, remote: .zero))
    }

    func testDesktopPixelSizeIsEvenAndClamped() {
        let size = SessionGeometry.desktopPixelSize(points: CGSize(width: 1000.7, height: 601.3), scale: 2)
        XCTAssertEqual(size.width, 2000)
        XCTAssertEqual(size.height, 1202)
        XCTAssertEqual(SessionGeometry.desktopPixelSize(points: CGSize(width: 10, height: 10), scale: 1).width, 200)
        XCTAssertEqual(SessionGeometry.desktopPixelSize(points: CGSize(width: 9000, height: 100), scale: 2).width, 8192)
        XCTAssertEqual(SessionGeometry.desktopPixelSize(points: CGSize(width: 1001, height: 700), scale: 1).width % 2, 0)
    }
}

final class TextMatchingTests: XCTestCase {
    func testDiacriticInsensitiveIncludingD() {
        XCTAssertNotNil(TextMatching.score(query: "tieng viet", name: "tiếng-việt-box", host: "", path: ""))
        XCTAssertNotNil(TextMatching.score(query: "dong", name: "Đông Hải", host: "", path: ""))
    }

    func testMatchesHostAndPathAndSubsequence() {
        XCTAssertNotNil(TextMatching.score(query: "10.20", name: "web", host: "10.20.1.12", path: ""))
        XCTAssertNotNil(TextMatching.score(query: "prod api", name: "box", host: "", path: "Prod / API"))
        XCTAssertNotNil(TextMatching.score(query: "pw2", name: "prod-web-02", host: "", path: ""))
        XCTAssertNil(TextMatching.score(query: "zzz", name: "prod-web-02", host: "10.0.0.1", path: "Prod"))
        XCTAssertNil(TextMatching.score(query: "web zzz", name: "prod-web-02", host: "", path: ""))
    }

    func testPrefixRanksAboveSubsequence() {
        let prefix = TextMatching.score(query: "prod", name: "prod-web-01", host: "", path: "")!
        let inner = TextMatching.score(query: "web", name: "prod-web-01", host: "", path: "")!
        let fuzzy = TextMatching.score(query: "pdw", name: "prod-web-01", host: "", path: "")!
        XCTAssertGreaterThan(prefix, inner)
        XCTAssertGreaterThan(inner, fuzzy)
        XCTAssertEqual(TextMatching.score(query: "  ", name: "x", host: "", path: ""), 0)
    }

    func testHighlightRanges() {
        let ranges = TextMatching.highlightRanges(of: "viet", in: "tiếng-việt-box")
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(("tiếng-việt-box" as NSString).substring(with: ranges[0]), "việt")
    }

    func testPassphraseStrength() {
        XCTAssertEqual(PassphraseStrength.evaluate(""), .empty)
        XCTAssertEqual(PassphraseStrength.evaluate("password"), .weak)
        XCTAssertEqual(PassphraseStrength.evaluate("aaaaaaaaaaaaaaaaaaaa"), .weak)
        XCTAssertTrue(PassphraseStrength.evaluate("tiger lamp orbit").isAcceptable)
        XCTAssertEqual(PassphraseStrength.evaluate("tiger lamp orbit violet"), .strong)
        XCTAssertFalse(PassphraseStrength.evaluate("Short1!").isAcceptable)
    }
}

final class ImportPlannerTests: XCTestCase {
    private func rdp(_ name: String, _ host: String, user: String? = nil) -> Connection {
        Connection(name: name, host: host, settings: ConnectionSettings(username: user))
    }

    func testFreshIDsAndPasswordRemapIntoNewFolder() {
        let a = rdp("a", "10.0.0.1", user: "u")
        let result = ImportResult(nodes: [.connection(a)], passwords: [a.id: "secret"])
        let plan = ImportPlanner.plan(result, existing: [], options: .init(destination: .newFolder("Imported"), duplicates: .skip))
        XCTAssertEqual(plan.additions.count, 1)
        guard case .folder(let folder, let children)? = plan.additions.first?.node, case .connection(let imported)? = children.first else {
            return XCTFail("expected a folder with the connection")
        }
        XCTAssertEqual(folder.name, "Imported")
        XCTAssertNotEqual(imported.id, a.id)
        XCTAssertEqual(plan.passwords, [imported.id: "secret"])
        XCTAssertEqual(plan.importedConnections, 1)
    }

    func testSkipDuplicatesByHostAndInheritedUsername() {
        let existingFolder = Folder(name: "Prod", settings: ConnectionSettings(username: "ops"))
        let existing: [TreeNode] = [.folder(existingFolder, children: [.connection(rdp("old", "10.0.0.1"))])]
        let dup = rdp("dup", "10.0.0.1", user: "OPS")
        let fresh = rdp("fresh", "10.0.0.2", user: "ops")
        let onlyDups = Folder(name: "Dups")
        let result = ImportResult(nodes: [.connection(dup), .connection(fresh), .folder(onlyDups, children: [.connection(rdp("d2", "10.0.0.1", user: "ops"))])],
                                  passwords: [dup.id: "x", fresh.id: "y"])
        let plan = ImportPlanner.plan(result, existing: existing, options: .init(destination: .topLevel, duplicates: .skip))
        XCTAssertEqual(plan.skippedDuplicates, 2)
        XCTAssertEqual(plan.importedConnections, 1)
        XCTAssertEqual(plan.additions.map(\.node.name), ["fresh"])
        XCTAssertEqual(Array(plan.passwords.values), ["y"])
    }

    func testReplaceDeletesExistingDuplicates() {
        let old = rdp("old", "host", user: "u")
        let plan = ImportPlanner.plan(ImportResult(nodes: [.connection(rdp("new", "HOST", user: "u"))]),
                                      existing: [.connection(old)], options: .init(destination: .topLevel, duplicates: .replace))
        XCTAssertEqual(plan.deletions, [old.id])
        XCTAssertEqual(plan.importedConnections, 1)
    }

    func testKeepBothAndExclusion() {
        let a = rdp("a", "h1"), b = rdp("b", "h2")
        let folder = Folder(name: "F")
        let result = ImportResult(nodes: [.folder(folder, children: [.connection(a)]), .connection(b)])
        let plan = ImportPlanner.plan(result, existing: [.connection(rdp("x", "h2"))],
                                      options: .init(destination: .topLevel, duplicates: .keepBoth, excluded: [folder.id]))
        XCTAssertEqual(plan.additions.map(\.node.name), ["b"])
        XCTAssertEqual(plan.importedConnections, 1)
    }

    func testTopLevelMergesFoldersByName() {
        let target = Folder(name: "Prod")
        let web = Folder(name: "Web")
        let existing: [TreeNode] = [.folder(target, children: [.folder(web, children: [])])]
        let imported: [TreeNode] = [.folder(Folder(name: "prod"), children: [
            .folder(Folder(name: "Web"), children: [.connection(rdp("w1", "h"))]),
            .connection(rdp("p1", "h2")),
        ])]
        let plan = ImportPlanner.plan(ImportResult(nodes: imported), existing: existing, options: .init(destination: .topLevel, duplicates: .keepBoth))
        XCTAssertEqual(plan.additions.count, 2)
        XCTAssertEqual(plan.additions[0].parent, web.id)
        XCTAssertEqual(plan.additions[0].node.name, "w1")
        XCTAssertEqual(plan.additions[1].parent, target.id)
        XCTAssertEqual(plan.additions[1].node.name, "p1")
    }

    func testPlanAppliesToStore() throws {
        let store = ConnectionStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json"),
                                    credentials: InMemoryCredentialStore())
        let a = rdp("a", "h1")
        let result = ImportResult(nodes: [.connection(a)], passwords: [a.id: "pw"])
        // Importing the same result twice must not collide on ids.
        for _ in 0..<2 {
            let plan = ImportPlanner.plan(result, existing: store.root, options: .init(destination: .newFolder("I"), duplicates: .keepBoth))
            for addition in plan.additions { try store.add(addition.node, to: addition.parent) }
        }
        XCTAssertEqual(store.allConnections.count, 2)
    }
}

final class TreeQueriesTests: XCTestCase {
    func testLocationAncestorsAndChain() {
        let inner = Folder(name: "Web")
        let outer = Folder(name: "Prod")
        let c = Connection(name: "c", host: "h")
        let tree: [TreeNode] = [.folder(outer, children: [.folder(inner, children: [.connection(c)])])]
        XCTAssertEqual(TreeQueries.location(of: c.id, in: tree), .init(parent: inner.id, index: 0))
        XCTAssertEqual(TreeQueries.ancestors(of: c.id, in: tree)?.map(\.name), ["Prod", "Web"])
        XCTAssertEqual(TreeQueries.folderChain(to: inner.id, in: tree).map(\.name), ["Prod", "Web"])
        XCTAssertEqual(TreeQueries.folderChain(to: nil, in: tree).count, 0)
        XCTAssertTrue(TreeQueries.isSelfOrDescendant(inner.id, of: outer.id, in: tree))
        XCTAssertFalse(TreeQueries.isSelfOrDescendant(outer.id, of: inner.id, in: tree))
        XCTAssertEqual(TreeQueries.folderPaths(in: tree).map { TreeQueries.displayPath($0.path) }, ["Prod", "Prod ▸ Web"])
    }

    func testReassigningIDsMapsEverything() {
        let c = Connection(name: "c", host: "h")
        let f = Folder(name: "f")
        var mapping: [UUID: UUID] = [:]
        let copy = TreeQueries.reassigningIDs(.folder(f, children: [.connection(c)]), mapping: &mapping)
        XCTAssertEqual(Set(mapping.keys), [c.id, f.id])
        XCTAssertEqual(copy.id, mapping[f.id])
        XCTAssertTrue(TreeQueries.connectionIDs(in: copy).isDisjoint(with: [c.id]))
    }
}

final class PreferencesTests: XCTestCase {
    func testAppDefaultAppliesOnlyWhenNothingIsSet() {
        let saved = Preferences.defaultKeyboardMode
        defer { Preferences.defaultKeyboardMode = saved }
        Preferences.defaultKeyboardMode = .unicode
        let plain = Connection(name: "c", host: "h")
        XCTAssertEqual(Preferences.effectiveKeyboardMode(for: ResolvedConnection(connection: plain, folders: [])), .unicode)
        var own = plain
        own.settings.inputMode = .auto
        XCTAssertEqual(Preferences.effectiveKeyboardMode(for: ResolvedConnection(connection: own, folders: [])), .auto)
        let folder = Folder(name: "f", settings: ConnectionSettings(inputMode: .scancode))
        XCTAssertEqual(Preferences.effectiveKeyboardMode(for: ResolvedConnection(connection: plain, folders: [folder])), .scancode)
    }
}

@MainActor
final class SpyBackend: SessionBackend {
    weak var delegate: SessionBackendDelegate?
    var state: SessionState = .idle
    var visible: [Bool] = []
    var clipboard: [Bool] = []
    var connected = false
    var disconnected = false
    var sent: [RemoteInput] = []
    var resized: [(Int, Int)] = []

    func connect() { connected = true }
    func disconnect() { disconnected = true }
    func send(_ inputs: [RemoteInput]) { sent += inputs }
    func sendMouse(_ event: MouseEvent) {}
    func resize(width: Int, height: Int, scaleFactor: Double) { resized.append((width, height)) }
    func setVisible(_ visible: Bool) { self.visible.append(visible) }
    func setClipboardActive(_ active: Bool) { clipboard.append(active) }
    func syncLockKeys(capsLock: Bool, numLock: Bool) {}

    func emit(_ new: SessionState) {
        state = new
        delegate?.backend(self, didChangeState: new)
    }
}

@MainActor
final class SessionManagerTests: XCTestCase {
    private func makeTab(_ name: String, spy: SpyBackend) -> SessionViewController {
        let connection = Connection(name: name, host: "\(name).local")
        let resolved = ResolvedConnection(connection: connection, folders: [])
        let info = MainWindowController.info(for: resolved, path: [])
        return SessionViewController(info: info, launch: SessionLaunch(resolved: resolved, username: "u", password: "p"),
                                     makeBackend: { _ in spy })
    }

    func testViewOnlyTabTurnsOffInputClipboardAndAudio() {
        let connection = Connection(name: "watch", host: "watch.local")
        let resolved = ResolvedConnection(connection: connection, folders: [])
        var captured: SessionConfiguration?
        let spy = SpyBackend()
        let tab = SessionViewController(info: MainWindowController.info(for: resolved, path: []),
                                        launch: SessionLaunch(resolved: resolved, username: "u", password: "p", viewOnly: true),
                                        makeBackend: { captured = $0; return spy })
        tab.startIfNeeded()
        XCTAssertEqual(captured?.viewOnly, true)
        XCTAssertEqual(captured?.clipboard, false)
        XCTAssertEqual(captured?.audio, false)
    }

    func testStatsReachTheObserver() {
        let spy = SpyBackend()
        let tab = makeTab("stats", spy: spy)
        tab.startIfNeeded()
        var seen: [Double] = []
        tab.onStats = { _, stats in seen.append(stats.framesPerSecond) }
        spy.delegate?.backend(spy, didUpdateStats: SessionStats(framesPerSecond: 42))
        XCTAssertEqual(seen, [42])
    }

    func testOnlyTheActiveTabIsVisibleAndOwnsTheClipboard() {
        let manager = SessionManager()
        let spyA = SpyBackend(), spyB = SpyBackend()
        let a = makeTab("a", spy: spyA), b = makeTab("b", spy: spyB)
        manager.add(a)
        a.startIfNeeded()
        XCTAssertTrue(spyA.connected)
        XCTAssertEqual(spyA.visible.last, true)
        XCTAssertEqual(spyA.clipboard.last, true)

        manager.add(b)
        b.startIfNeeded()
        XCTAssertEqual(manager.activeID, b.info.connectionID)
        XCTAssertEqual(spyA.visible.last, false)
        XCTAssertEqual(spyA.clipboard.last, false)
        XCTAssertEqual(spyB.visible.last, true)
        XCTAssertEqual(spyB.clipboard.last, true)

        manager.selectTab(number: 1)
        XCTAssertEqual(spyA.visible.last, true)
        XCTAssertEqual(spyB.visible.last, false)
        XCTAssertEqual(spyB.clipboard.last, false)

        // A minimised window hides the active session but keeps its clipboard role.
        manager.setWindowVisible(false)
        XCTAssertEqual(spyA.visible.last, false)
        XCTAssertEqual(spyA.clipboard.last, true)
    }

    func testCycleCloseAndReopenFocus() {
        let manager = SessionManager()
        let spies = (0..<3).map { _ in SpyBackend() }
        let tabs = spies.enumerated().map { makeTab("t\($0.offset)", spy: $0.element) }
        tabs.forEach { manager.add($0); $0.startIfNeeded() }
        XCTAssertEqual(manager.activeIndex, 2)
        manager.selectNext()
        XCTAssertEqual(manager.activeIndex, 0)
        manager.selectPrevious()
        XCTAssertEqual(manager.activeIndex, 2)
        manager.select(tabs[1].info.connectionID)
        manager.close(tabs[1].info.connectionID)
        XCTAssertTrue(spies[1].disconnected)
        XCTAssertEqual(manager.active?.info.name, "t2")
        // Adding an already-open connection does not create a second tab.
        manager.add(tabs[0])
        XCTAssertEqual(manager.tabs.count, 2)
        manager.selectTab(number: 9)
        XCTAssertEqual(manager.active?.info.name, "t2")
    }

    func testQuitWaitsUntilEverySessionDisconnected() {
        let manager = SessionManager()
        let spyA = SpyBackend(), spyB = SpyBackend()
        let a = makeTab("a", spy: spyA), b = makeTab("b", spy: spyB)
        [a, b].forEach { manager.add($0); $0.startIfNeeded() }
        spyA.emit(.connected)
        spyB.emit(.reconnecting(attempt: 2))

        var done = false
        manager.closeAll(waitingUpTo: 5, pollInterval: 0.01) { done = true }
        XCTAssertTrue(spyA.disconnected)
        XCTAssertTrue(spyB.disconnected)
        XCTAssertTrue(manager.tabs.isEmpty)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(done, "sessions are still disconnecting")

        spyA.emit(.disconnected(reason: nil))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(done)
        spyB.emit(.failed("gone"))
        let finished = expectation(description: "finished")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { finished.fulfill() }
        wait(for: [finished], timeout: 2)
        XCTAssertTrue(done)
    }

    func testQuitGivesUpAfterTheTimeout() {
        let manager = SessionManager()
        let spy = SpyBackend()
        let tab = makeTab("stuck", spy: spy)
        manager.add(tab)
        tab.startIfNeeded()
        spy.emit(.connected)
        let started = Date()
        let done = expectation(description: "done")
        manager.closeAll(waitingUpTo: 0.2, pollInterval: 0.01) { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.2)
        XCTAssertEqual(spy.state, .connected, "the stuck session never finished")
        spy.emit(.disconnected(reason: nil))   // let the shared drain registry empty for later tests
    }

    func testQuitAlsoWaitsForATabClosedJustBefore() {
        let manager = SessionManager()
        let spy = SpyBackend()
        let tab = makeTab("closing", spy: spy)
        manager.add(tab)
        tab.startIfNeeded()
        spy.emit(.connected)
        manager.close(tab.info.connectionID)
        XCTAssertTrue(spy.disconnected)

        var done = false
        manager.closeAll(waitingUpTo: 5, pollInterval: 0.01) { done = true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(done, "the closed tab's session is still tearing down")
        spy.emit(.disconnected(reason: nil))
        let finished = expectation(description: "finished")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { finished.fulfill() }
        wait(for: [finished], timeout: 2)
        XCTAssertTrue(done)
    }

    func testQuitWithoutStartedSessionsFinishesAtOnce() {
        let manager = SessionManager()
        manager.add(makeTab("never", spy: SpyBackend()))
        var done = false
        manager.closeAll(waitingUpTo: 3) { done = true }
        XCTAssertTrue(done)
    }

    func testMissingPasswordFailsWithoutConnecting() {
        let connection = Connection(name: "nopw", host: "nopw.local")
        let resolved = ResolvedConnection(connection: connection, folders: [])
        var created = false
        let tab = SessionViewController(info: MainWindowController.info(for: resolved, path: []),
                                        launch: SessionLaunch(resolved: resolved, username: "u", password: "",
                                                              requiresPassword: true),
                                        makeBackend: { _ in created = true; return SpyBackend() })
        tab.startIfNeeded()
        XCTAssertFalse(created, "no session may try an empty password")
        XCTAssertEqual(tab.state, .failed(SessionLaunch.missingPasswordMessage))
        XCTAssertTrue(tab.hasFinished)
        tab.retry()
        XCTAssertFalse(created)
    }

    func testHiddenTabDefersResizeUntilShown() {
        let manager = SessionManager()
        let spyA = SpyBackend(), spyB = SpyBackend()
        let a = makeTab("a", spy: spyA), b = makeTab("b", spy: spyB)
        [a, b].forEach { manager.add($0); $0.startIfNeeded() }
        spyA.emit(.connected)
        spyB.emit(.connected)
        XCTAssertEqual(manager.activeID, b.info.connectionID)
        let view = SessionView(frame: .zero)
        a.sessionView(view, didResizeToPixelSize: 1600, height: 900, scale: 2)
        a.sessionView(view, didResizeToPixelSize: 1800, height: 1000, scale: 2)
        b.sessionView(view, didResizeToPixelSize: 1800, height: 1000, scale: 2)
        XCTAssertTrue(spyA.resized.isEmpty, "a hidden tab must not resize its server")
        XCTAssertEqual(spyB.resized.map(\.0), [1800])
        manager.select(a.info.connectionID)
        XCTAssertEqual(spyA.resized.map(\.0), [1800], "only the latest size, once, on activation")
        manager.select(b.info.connectionID)
        manager.select(a.info.connectionID)
        XCTAssertEqual(spyA.resized.count, 1)
    }

    func testStateChangesReachTheManager() {
        let manager = SessionManager()
        let spy = SpyBackend()
        let tab = makeTab("s", spy: spy)
        manager.add(tab)
        tab.startIfNeeded()
        let expectation = expectation(forNotification: SessionManager.didChange, object: manager)
        spy.emit(.failed("boom"))
        wait(for: [expectation], timeout: 1)
        XCTAssertEqual(manager.state(for: tab.info.connectionID), .failed("boom"))
    }
}

final class E2ELaunchOptionsTests: XCTestCase {
    private let a = UUID(), b = UUID()

    func testIgnoredWithoutTheE2EFlag() throws {
        let arguments = ["--e2e-store", "/tmp/x", "--e2e-open", a.uuidString]
        XCTAssertNil(try E2ELaunchOptions.parse(arguments))
        XCTAssertNotNil(E2ELaunchOptions.ignoredOptionsWarning(arguments))
    }

    func testIgnoredWithoutAStoreSoTheRealKeychainIsNeverUsed() throws {
        for arguments in [["--e2e", "--e2e-open", a.uuidString],
                          ["--e2e", "--e2e-credentials-stdin"],
                          ["--e2e", "--e2e-store"],
                          ["--e2e", "--e2e-store", "--e2e-open", a.uuidString],
                          ["--e2e", "--e2e-open", "nope"]] {
            XCTAssertNil(try E2ELaunchOptions.parse(arguments), "\(arguments)")
            XCTAssertNotNil(E2ELaunchOptions.ignoredOptionsWarning(arguments), "\(arguments)")
        }
        XCTAssertNil(E2ELaunchOptions.ignoredOptionsWarning(["-NSDocumentRevisionsDebugMode", "YES"]))
        XCTAssertNil(E2ELaunchOptions.ignoredOptionsWarning(["--e2e", "--e2e-store", "/tmp/x"]))
    }

    func testParsesEveryOptionAndKeepsOpenOrder() throws {
        let options = try XCTUnwrap(E2ELaunchOptions.parse([
            "-NSDocumentRevisionsDebugMode", "YES", "--e2e", "--e2e-store", "/tmp/run", "--e2e-credentials-stdin",
            "--e2e-open", b.uuidString, "--e2e-open", a.uuidString, "--e2e-open", b.uuidString,
            "--e2e-view-only", a.uuidString, "--e2e-control", "/tmp/run/ctl", "--e2e-events", "/tmp/run/ev.jsonl",
        ]))
        XCTAssertEqual(options.storeDirectory?.path, "/tmp/run")
        XCTAssertTrue(options.credentialsFromStdin)
        XCTAssertEqual(options.openIDs, [b, a])
        XCTAssertEqual(options.viewOnlyIDs, [a])
        XCTAssertEqual(options.controlPath, "/tmp/run/ctl")
        XCTAssertEqual(options.eventsPath, "/tmp/run/ev.jsonl")
    }

    func testRejectsMalformedArguments() {
        let store = ["--e2e", "--e2e-store", "/tmp/run"]
        XCTAssertThrowsError(try E2ELaunchOptions.parse(store + ["--e2e-open", "nope"])) { error in
            XCTAssertEqual(error as? E2ELaunchOptions.ParseError, .invalidUUID(option: "--e2e-open", value: "nope"))
        }
        XCTAssertThrowsError(try E2ELaunchOptions.parse(store + ["--e2e-control"])) { error in
            XCTAssertEqual(error as? E2ELaunchOptions.ParseError, .missingValue("--e2e-control"))
        }
        XCTAssertThrowsError(try E2ELaunchOptions.parse(store + ["--e2e-events", "--e2e-open"]))
        XCTAssertThrowsError(try E2ELaunchOptions.parse(store + ["--e2e-accept-certificates"])) { error in
            XCTAssertEqual(error as? E2ELaunchOptions.ParseError, .unknownOption("--e2e-accept-certificates"))
        }
    }

    func testCredentialsLine() throws {
        let line = Data(#"{"\#(a.uuidString)":"pw one"}"#.utf8)
        XCTAssertEqual(try E2ELaunchOptions.parseCredentials(line), [a: "pw one"])
        XCTAssertThrowsError(try E2ELaunchOptions.parseCredentials(Data(#"{"x":"y"}"#.utf8)))
        XCTAssertThrowsError(try E2ELaunchOptions.parseCredentials(Data(#"{"\#(a.uuidString)":1}"#.utf8)))
        XCTAssertThrowsError(try E2ELaunchOptions.parseCredentials(Data("[]".utf8)))
    }

    func testControlCommands() {
        XCTAssertEqual(E2EControlCommand(line: "select-tab 2"), .selectTab(2))
        XCTAssertEqual(E2EControlCommand(line: "close-tab  1"), .closeTab(1))
        XCTAssertEqual(E2EControlCommand(line: "quit"), .quit)
        XCTAssertNil(E2EControlCommand(line: "select-tab 0"))
        XCTAssertNil(E2EControlCommand(line: "select-tab"))
        XCTAssertNil(E2EControlCommand(line: "quit now"))
        XCTAssertNil(E2EControlCommand(line: "logoff"))
        XCTAssertEqual(E2EControlCommand(line: "open \(a.uuidString)"), .open(a))
        XCTAssertNil(E2EControlCommand(line: "open nope"))
    }

    func testStateNames() {
        XCTAssertEqual(SessionState.connected.e2eName, "connected")
        XCTAssertEqual(SessionState.connecting.e2eName, "connecting")
        XCTAssertEqual(SessionState.reconnecting(attempt: 3).e2eName, "reconnecting(3)")
        XCTAssertEqual(SessionState.disconnected(reason: "The session was logged off.").e2eName,
                       "disconnected(The session was logged off.)")
        XCTAssertEqual(SessionState.disconnected(reason: nil).e2eName, "disconnected()")
        XCTAssertEqual(SessionState.failed("The host refused the connection.").e2eName,
                       "failed(The host refused the connection.)")
    }

    func testHostClockMatchesCoreAnimationClock() {
        XCTAssertEqual(HostClock.now(), CACurrentMediaTime(), accuracy: 0.01)
    }

    func testSettingsFileReplacesUserDefaults() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("remotemac-settings-\(UUID().uuidString).plist")
        defer { Preferences.useSettingsFile(nil); try? FileManager.default.removeItem(at: url) }
        Preferences.useSettingsFile(url)
        XCTAssertTrue(Preferences.confirmQuitWithOpenSessions)
        Preferences.confirmQuitWithOpenSessions = false
        Preferences.useSettingsFile(url)   // reload from disk
        XCTAssertFalse(Preferences.confirmQuitWithOpenSessions)
        let saved = try XCTUnwrap(NSDictionary(contentsOf: url))
        XCTAssertEqual(saved["ConfirmQuitWithOpenSessions"] as? Bool, false)
    }

    func testStallMonitorSeesABlockedMainThread() {
        let monitor = MainStallMonitor()
        monitor.start()
        let settle = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            Thread.sleep(forTimeInterval: 0.08)
            DispatchQueue.main.async { settle.fulfill() }
        }
        wait(for: [settle], timeout: 2)
        XCTAssertGreaterThan(monitor.stop(), 0.05)
    }
}

@MainActor
final class SessionViewPointerTests: XCTestCase {
    private final class Spy: SessionViewDelegate {
        var moves: [MouseEvent] = []
        func sessionView(_ view: SessionView, send inputs: [RemoteInput]) {}
        func sessionView(_ view: SessionView, perform action: LocalAction) {}
        func sessionView(_ view: SessionView, mouse event: MouseEvent) { moves.append(event) }
        func sessionView(_ view: SessionView, didResizeToPixelSize width: Int, height: Int, scale: Double) {}
        func sessionViewDidGainFocus(_ view: SessionView) {}
    }

    private func surface() -> IOSurfaceRef {
        IOSurfaceCreate([kIOSurfaceWidth: 400, kIOSurfaceHeight: 300, kIOSurfaceBytesPerElement: 4,
                         kIOSurfacePixelFormat: 0x4247_5241] as CFDictionary)!
    }

    private func move(_ view: SessionView, to point: NSPoint, in window: NSWindow) {
        let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                       clickCount: 0, pressure: 0)!
        view.mouseMoved(with: event)
    }

    func testViewOnlySendsOnlyEventsOverTheView() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let view = SessionView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = view
        let spy = Spy()
        view.delegate = spy
        view.display(frame: surface(), dirty: .zero)
        view.acceptsPointer = true
        view.viewOnly = true
        XCTAssertFalse(view.acceptsInput)

        move(view, to: NSPoint(x: 900, y: 150), in: window)   // outside the view
        XCTAssertTrue(spy.moves.isEmpty)
        move(view, to: NSPoint(x: 200, y: 150), in: window)
        XCTAssertEqual(spy.moves.count, 1)

        view.viewOnly = false
        move(view, to: NSPoint(x: 900, y: 150), in: window)   // a full session clamps drags past the edge
        XCTAssertEqual(spy.moves.count, 2)
        XCTAssertEqual(spy.moves.last?.x, 399)

        view.acceptsPointer = false
        move(view, to: NSPoint(x: 200, y: 150), in: window)
        XCTAssertEqual(spy.moves.count, 2)
    }
}

@MainActor
final class ConnectionEditingTests: XCTestCase {
    private func store(credentials: CredentialStore = InMemoryCredentialStore()) -> ConnectionStore {
        ConnectionStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("remotemac-\(UUID().uuidString).json"),
                        credentials: credentials)
    }

    func testEditorRejectsAPortAfterTheHost() {
        let model = ConnectionEditorModel(mode: .newConnection(parent: nil), store: store())
        model.name = "box"
        model.host = "box.local:3390"
        XCTAssertEqual(model.validationError, "Enter the port in the Port field, not after the host.")
        model.host = "fe80::1"
        XCTAssertNil(model.validationError, "an IPv6 address is a host")
        model.host = "box.local"
        XCTAssertNil(model.validationError)
    }

    /// Removing a replaced connection's password can fail (a denied Keychain prompt) after the tree already
    /// lost the node: the import still finishes and saves, so the tree is never left half-applied.
    func testReplaceImportFinishesWhenAPasswordCannotBeRemoved() throws {
        final class DenyingCredentials: CredentialStore {
            struct Denied: Error {}
            func password(for id: UUID) throws -> String? { nil }
            func setPassword(_ password: String?, for id: UUID) throws { throw Denied() }
        }
        let store = store(credentials: DenyingCredentials())
        let old = Connection(name: "old", host: "box.local", settings: ConnectionSettings(username: "u"))
        try store.add(.connection(old))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("remotemac-\(UUID().uuidString).rdp")
        try Data("full address:s:box.local\r\nusername:s:u\r\n".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: store.fileURL) }
        let model = ImportModel()
        model.load([file])
        XCTAssertNotNil(model.result)
        model.intoNewFolder = false
        model.duplicates = .replace
        model.savePasswords = false

        let outcome = try model.apply(to: store) { _ in }
        XCTAssertEqual(outcome.imported, 1)
        XCTAssertEqual(outcome.passwordFailures, 1)
        XCTAssertEqual(store.allConnections.map(\.connection.host), ["box.local"])
        XCTAssertNotEqual(store.allConnections.first?.connection.id, old.id)
        let reloaded = ConnectionStore(fileURL: store.fileURL, credentials: InMemoryCredentialStore())
        try reloaded.load()
        XCTAssertEqual(reloaded.allConnections.map(\.connection.id), store.allConnections.map(\.connection.id), "the result was saved")
    }
}
