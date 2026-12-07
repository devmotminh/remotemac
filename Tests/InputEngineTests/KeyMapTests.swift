import InputEngine
import XCTest

/// Key map, local actions, modifier hygiene, key repeat and releaseAll.
final class KeyMapTests: XCTestCase {
    private func assertClean(_ harness: Harness, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(harness.remote.keysDown, [], "keys still held on the remote", file: file, line: line)
        XCTAssertEqual(harness.remote.protocolErrors, [], file: file, line: line)
    }

    // MARK: Modifier key map

    func testModifierKeysMapToWindowsModifiers() {
        let cases: [(UInt16, WindowsKey)] = [
            (VK.command, SC.lctrl), (VK.rightCommand, SC.lwin),
            (VK.option, SC.lalt), (VK.rightOption, SC.ralt),
            (VK.control, SC.lctrl), (VK.rightControl, SC.rctrl),
            (VK.shift, SC.lshift), (VK.rightShift, SC.rshift),
        ]
        for (keyCode, expected) in cases {
            let harness = Harness()
            XCTAssertEqual(harness.modifier(keyCode, down: true), .forward([.key(expected, down: true)]))
            XCTAssertEqual(harness.modifier(keyCode, down: false), .forward([.key(expected, down: false)]))
            assertClean(harness)
        }
    }

    func testFunctionKeyAloneIsNotForwarded() {
        let harness = Harness()
        XCTAssertEqual(harness.modifier(VK.function, down: true), .ignore)
        XCTAssertEqual(harness.modifier(VK.function, down: false), .ignore)
    }

    func testCapsLockEventIsForwardedAsOneToggle() {
        let harness = Harness()
        let on = harness.send(MacKeyEvent(keyCode: VK.capsLock, isDown: true, modifiers: .capsLock))
        XCTAssertEqual(on, .forward(SC.tap(SC.capsLock)))
        XCTAssertTrue(harness.remote.capsLock)
        harness.send(MacKeyEvent(keyCode: VK.capsLock, isDown: false, modifiers: []))
        XCTAssertFalse(harness.remote.capsLock)
        assertClean(harness)
    }

    func testCommandCopyIsCtrlCWithNoStuckModifier() {
        let harness = Harness()
        XCTAssertEqual(harness.modifier(VK.command, down: true), .forward([.key(SC.lctrl, down: true)]))
        XCTAssertEqual(harness.key(VK.c, down: true), .forward([.key(SC.c, down: true)]))
        XCTAssertEqual(harness.key(VK.c, down: false), .forward([.key(SC.c, down: false)]))
        XCTAssertEqual(harness.modifier(VK.command, down: false), .forward([.key(SC.lctrl, down: false)]))
        XCTAssertEqual(harness.remote.combos, [RemoteCombo(modifiers: [SC.lctrl], key: SC.c)])
        assertClean(harness)
    }

    func testCommandShortcutsGoAsCtrlInEveryMode() {
        for mode in KeyboardInputMode.allCases {
            let harness = Harness(mode: mode)
            harness.chord([VK.command], VK.v)
            harness.chord([VK.command], VK.z)
            harness.chord([VK.command], VK.w)  // ⌘W closes the remote window, not the local tab
            XCTAssertEqual(harness.remote.combos, [
                RemoteCombo(modifiers: [SC.lctrl], key: SC.v),
                RemoteCombo(modifiers: [SC.lctrl], key: SC.z),
                RemoteCombo(modifiers: [SC.lctrl], key: SC.w),
            ], "mode \(mode)")
            XCTAssertEqual(harness.localActions, [])
            assertClean(harness)
        }
    }

    func testCommandArrowGoesAsCtrlArrow() {
        let harness = Harness()
        harness.chord([VK.command], VK.leftArrow)
        XCTAssertEqual(harness.remote.combos, [RemoteCombo(modifiers: [SC.lctrl], key: SC.left)])
        assertClean(harness)
    }

    func testCommandShiftZBecomesCtrlYAndRestoresShift() {
        let harness = Harness()
        XCTAssertEqual(harness.modifier(VK.command, down: true), .forward([.key(SC.lctrl, down: true)]))
        XCTAssertEqual(harness.modifier(VK.shift, down: true), .forward([.key(SC.lshift, down: true)]))
        XCTAssertEqual(
            harness.key(VK.z, down: true),
            .forward([.key(SC.lshift, down: false), .key(SC.y, down: true)])
        )
        XCTAssertEqual(
            harness.key(VK.z, down: false),
            .forward([.key(SC.y, down: false), .key(SC.lshift, down: true)])
        )
        XCTAssertEqual(harness.modifier(VK.shift, down: false), .forward([.key(SC.lshift, down: false)]))
        XCTAssertEqual(harness.modifier(VK.command, down: false), .forward([.key(SC.lctrl, down: false)]))
        XCTAssertEqual(harness.remote.combos, [RemoteCombo(modifiers: [SC.lctrl], key: SC.y)])
        assertClean(harness)
    }

    func testCommandShiftZWithModifiersReleasedBeforeKeyLeavesNothingHeld() {
        let harness = Harness()
        harness.modifier(VK.command, down: true)
        harness.modifier(VK.rightShift, down: true)
        harness.key(VK.z, down: true)
        harness.modifier(VK.rightShift, down: false)
        harness.modifier(VK.command, down: false)
        harness.key(VK.z, down: false)
        XCTAssertEqual(harness.remote.combos, [RemoteCombo(modifiers: [SC.lctrl], key: SC.y)])
        assertClean(harness)
    }

    func testRightCommandShiftZIsNotRedo() {
        let harness = Harness()
        harness.chord([VK.rightCommand, VK.shift], VK.z)
        XCTAssertEqual(harness.remote.combos, [RemoteCombo(modifiers: [SC.lwin, SC.lshift], key: SC.z)])
        assertClean(harness)
    }

    func testOptionTabIsAltTabAndCyclesWithoutStuckAlt() {
        let harness = Harness()
        harness.modifier(VK.option, down: true)
        harness.press(VK.tab)
        harness.press(VK.tab)
        harness.modifier(VK.shift, down: true)
        harness.press(VK.tab)
        harness.modifier(VK.shift, down: false)
        harness.modifier(VK.option, down: false)
        XCTAssertEqual(harness.remote.combos, [
            RemoteCombo(modifiers: [SC.lalt], key: SC.tab),
            RemoteCombo(modifiers: [SC.lalt], key: SC.tab),
            RemoteCombo(modifiers: [SC.lalt, SC.lshift], key: SC.tab),
        ])
        XCTAssertEqual(harness.localActions, [])
        assertClean(harness)
    }

    func testOptionLetterIsAltLetterNotText() {
        let harness = Harness()
        XCTAssertEqual(harness.modifier(VK.option, down: true), .forward([.key(SC.lalt, down: true)]))
        XCTAssertEqual(harness.key(VK.e, down: true), .forward([.key(SC.e, down: true)]))
        harness.key(VK.e, down: false)
        harness.modifier(VK.option, down: false)
        XCTAssertEqual(harness.remote.text, "")
        assertClean(harness)
    }

    func testControlLetterIsCtrlLetter() {
        let harness = Harness()
        harness.chord([VK.control], VK.c)
        harness.chord([VK.rightControl], VK.c)
        XCTAssertEqual(harness.remote.combos, [
            RemoteCombo(modifiers: [SC.lctrl], key: SC.c),
            RemoteCombo(modifiers: [SC.rctrl], key: SC.c),
        ])
        assertClean(harness)
    }

    func testRightCommandIsWindowsKey() {
        let harness = Harness()
        harness.chord([VK.rightCommand], VK.r)
        XCTAssertEqual(harness.remote.combos, [RemoteCombo(modifiers: [SC.lwin], key: SC.r)])
        assertClean(harness)
    }

    func testCommandAndControlShareCtrlUntilBothAreReleased() {
        let harness = Harness()
        harness.modifier(VK.command, down: true)
        XCTAssertEqual(harness.modifier(VK.control, down: true), .ignore)
        XCTAssertEqual(harness.modifier(VK.command, down: false), .ignore)
        XCTAssertEqual(harness.remote.heldModifiers, [SC.lctrl])
        XCTAssertEqual(harness.modifier(VK.control, down: false), .forward([.key(SC.lctrl, down: false)]))
        assertClean(harness)
    }

    func testModifiersAreReconciledFromTheKeyEvent() {
        // ⌘ was pressed before the view had focus, so no flagsChanged was seen.
        let harness = Harness()
        let down = harness.send(MacKeyEvent(keyCode: VK.c, isDown: true, modifiers: .leftCommand))
        XCTAssertEqual(down, .forward([.key(SC.lctrl, down: true), .key(SC.c, down: true)]))
        harness.send(MacKeyEvent(keyCode: VK.c, isDown: false, modifiers: .leftCommand))
        harness.send(MacKeyEvent(keyCode: VK.command, isDown: false, modifiers: []))
        assertClean(harness)
    }

    // MARK: Local actions

    func testLocalActions() {
        let cases: [([UInt16], UInt16, LocalAction)] = [
            ([VK.command], VK.q, .quit),
            ([VK.command], VK.h, .hide),
            ([VK.command], VK.m, .minimize),
            ([VK.command, VK.shift], VK.w, .closeTab),
            ([VK.command], VK.k, .quickSwitch),
            ([VK.control], VK.tab, .nextTab),
            ([VK.control, VK.shift], VK.tab, .previousTab),
            ([VK.control, VK.command], VK.f, .toggleFullScreen),
            ([VK.rightCommand], VK.q, .quit),
            ([VK.rightControl], VK.tab, .nextTab),
        ]
        for mode in KeyboardInputMode.allCases {
            for (modifiers, keyCode, action) in cases {
                let harness = Harness(mode: mode)
                XCTAssertEqual(harness.chord(modifiers, keyCode), .local(action), "mode \(mode)")
                XCTAssertEqual(harness.localActions, [action])
                XCTAssertEqual(harness.remote.combos, [], "\(action) must not reach the remote")
                assertClean(harness)
            }
        }
    }

    func testCommandDigitSelectsTab() {
        for (index, keyCode) in VK.digits.enumerated() {
            let harness = Harness()
            XCTAssertEqual(harness.chord([VK.command], keyCode), .local(.selectTab(index + 1)))
            XCTAssertEqual(harness.remote.combos, [])
            assertClean(harness)
        }
        let harness = Harness()
        XCTAssertEqual(harness.chord([VK.command], VK.zero), .forward([.key(SC.zero, down: true)]))
    }

    func testRightCommandShortcutsReachWindowsExceptQuit() {
        for keyCode in [VK.m, VK.h, VK.k] + VK.digits {
            let harness = Harness()
            guard case .forward = harness.chord([VK.rightCommand], keyCode) else {
                return XCTFail("right ⌘ + key \(keyCode) must be forwarded as Win + key")
            }
            XCTAssertEqual(harness.localActions, [])
            XCTAssertEqual(harness.remote.combos.count, 1)
            assertClean(harness)
        }
        let shifted = Harness()
        if case .local = shifted.chord([VK.rightCommand, VK.shift], VK.w) { XCTFail("right ⌘⇧W must reach Windows") }
    }

    func testNearMissesOfLocalShortcutsAreForwarded() {
        let harness = Harness()
        harness.chord([VK.command, VK.shift], VK.q)
        harness.chord([VK.command, VK.option], VK.h)
        harness.chord([VK.control], VK.q)
        XCTAssertEqual(harness.localActions, [])
        XCTAssertEqual(harness.remote.combos.count, 3)
        assertClean(harness)
    }

    func testLocalActionKeyUpIsIgnoredAndRepeatOnlyCyclesTabs() {
        let harness = Harness()
        harness.modifier(VK.command, down: true)
        XCTAssertEqual(harness.key(VK.q, down: true), .local(.quit))
        XCTAssertEqual(harness.key(VK.q, down: true, isRepeat: true), .ignore)
        XCTAssertEqual(harness.key(VK.q, down: false), .ignore)
        harness.modifier(VK.command, down: false)

        harness.modifier(VK.control, down: true)
        XCTAssertEqual(harness.key(VK.tab, down: true), .local(.nextTab))
        XCTAssertEqual(harness.key(VK.tab, down: true, isRepeat: true), .local(.nextTab))
        XCTAssertEqual(harness.key(VK.tab, down: false), .ignore)
        harness.modifier(VK.control, down: false)
        assertClean(harness)
    }

    func testLocalActionWithRightCommandMasksTheStartMenu() {
        let harness = Harness()
        harness.modifier(VK.rightCommand, down: true)
        XCTAssertEqual(harness.press(VK.q), .local(.quit))
        XCTAssertEqual(
            harness.modifier(VK.rightCommand, down: false),
            .forward(SC.tap(SC.lctrl) + [.key(SC.lwin, down: false)])
        )
        assertClean(harness)

        // A plain right ⌘ tap still reaches Windows as a bare Win tap (opens Start on purpose).
        let plain = Harness()
        plain.modifier(VK.rightCommand, down: true)
        XCTAssertEqual(plain.modifier(VK.rightCommand, down: false), .forward([.key(SC.lwin, down: false)]))
    }

    // MARK: Hybrid routing of physical keys

    func testPrintableKeysGoToTheIMEInAutoAndUnicodeModes() {
        for mode in [KeyboardInputMode.auto, .unicode] {
            let harness = Harness(mode: mode)
            XCTAssertEqual(harness.key(VK.a, down: true), .ignore)
            XCTAssertEqual(harness.key(VK.a, down: false), .ignore)
            harness.modifier(VK.shift, down: true)
            XCTAssertEqual(harness.key(VK.a, down: true), .ignore)
            XCTAssertEqual(harness.key(VK.space, down: true), .ignore)
        }
    }

    func testNonPrintableKeysUseScancodesInEveryMode() {
        let cases: [(UInt16, WindowsKey)] = [
            (VK.returnKey, SC.returnKey), (VK.tab, SC.tab), (VK.escape, SC.escape),
            (VK.delete, SC.backspace), (VK.f5, SC.f5), (VK.leftArrow, SC.left),
            (VK.home, .scancode(0x47, extended: true)), (VK.forwardDelete, .scancode(0x53, extended: true)),
            (VK.keypadEnter, .scancode(0x1C, extended: true)),
        ]
        for mode in KeyboardInputMode.allCases {
            for (keyCode, expected) in cases {
                let harness = Harness(mode: mode)
                XCTAssertEqual(harness.key(keyCode, down: true), .forward([.key(expected, down: true)]))
                XCTAssertEqual(harness.key(keyCode, down: false), .forward([.key(expected, down: false)]))
                assertClean(harness)
            }
        }
    }

    func testScancodeModeSendsPrintableKeysAsScancodes() {
        let harness = Harness(mode: .scancode)
        XCTAssertEqual(harness.press(VK.a), .forward([.key(SC.a, down: true)]))
        harness.modifier(VK.shift, down: true)
        harness.press(VK.a)
        harness.modifier(VK.shift, down: false)
        harness.press(VK.space)
        XCTAssertEqual(harness.remote.text, "aA ")
        assertClean(harness)
    }

    func testUnmappedKeyGoesToTheIME() {
        let harness = Harness(mode: .auto)
        XCTAssertEqual(harness.key(0x34, down: true), .ignore)
        XCTAssertEqual(harness.key(0x34, down: false), .ignore)
    }

    func testCompositionKeysGoToTheIMEWhileMarkedTextIsActive() {
        let harness = Harness(mode: .auto)
        harness.mark("t", previous: "")
        for keyCode in [VK.delete, VK.returnKey, VK.keypadEnter, VK.escape] {
            XCTAssertEqual(harness.key(keyCode, down: true), .ignore)
            XCTAssertEqual(harness.key(keyCode, down: false), .ignore)
        }
        // Arrows are not composition keys.
        XCTAssertEqual(harness.key(VK.leftArrow, down: true), .forward([.key(SC.left, down: true)]))
        harness.key(VK.leftArrow, down: false)

        harness.commit("t", replacing: "t")
        XCTAssertEqual(harness.key(VK.delete, down: true), .forward([.key(SC.backspace, down: true)]))
        harness.key(VK.delete, down: false)
        XCTAssertEqual(harness.remote.text, "")
        assertClean(harness)
    }

    // MARK: Key repeat

    func testRepeatOfAScancodeKeyResendsKeyDown() {
        let harness = Harness()
        harness.key(VK.leftArrow, down: true)
        XCTAssertEqual(harness.key(VK.leftArrow, down: true, isRepeat: true), .forward([.key(SC.left, down: true)]))
        XCTAssertEqual(harness.key(VK.leftArrow, down: true, isRepeat: true), .forward([.key(SC.left, down: true)]))
        XCTAssertEqual(harness.key(VK.leftArrow, down: false), .forward([.key(SC.left, down: false)]))
        assertClean(harness)
    }

    func testRepeatOfRemappedComboRepeatsTheRemappedKey() {
        let harness = Harness()
        harness.modifier(VK.command, down: true)
        harness.modifier(VK.shift, down: true)
        harness.key(VK.z, down: true)
        XCTAssertEqual(harness.key(VK.z, down: true, isRepeat: true), .forward([.key(SC.y, down: true)]))
        harness.key(VK.z, down: false)
        harness.modifier(VK.shift, down: false)
        harness.modifier(VK.command, down: false)
        assertClean(harness)
    }

    func testFreshKeyDownUnderAnotherMappingReleasesThePreviousKey() {
        // Z was pressed as ⌘⇧Z (sent as Y); a fresh Z down arrives after the modifiers changed.
        let harness = Harness(mode: .scancode)
        harness.modifier(VK.command, down: true)
        harness.modifier(VK.shift, down: true)
        harness.key(VK.z, down: true)
        harness.modifier(VK.shift, down: false)
        harness.modifier(VK.command, down: false)
        XCTAssertEqual(
            harness.key(VK.z, down: true),
            .forward([.key(SC.y, down: false), .key(SC.z, down: true)])
        )
        harness.key(VK.z, down: false)
        assertClean(harness)
    }

    func testRepeatInScancodeModeTypesRepeatedly() {
        let harness = Harness(mode: .scancode)
        harness.key(VK.a, down: true)
        harness.key(VK.a, down: true, isRepeat: true)
        harness.key(VK.a, down: true, isRepeat: true)
        harness.key(VK.a, down: false)
        XCTAssertEqual(harness.remote.text, "aaa")
        assertClean(harness)
    }

    func testRepeatOfPrintableKeyInAutoModeGoesToTheIME() {
        let harness = Harness()
        XCTAssertEqual(harness.key(VK.a, down: true), .ignore)
        harness.commit("a")
        XCTAssertEqual(harness.key(VK.a, down: true, isRepeat: true), .ignore)
        harness.commit("a")
        harness.key(VK.a, down: false)
        XCTAssertEqual(harness.remote.text, "aa")
        assertClean(harness)
    }

    // MARK: releaseAll

    func testReleaseAllReleasesHeldKeysAndModifiers() {
        let harness = Harness()
        harness.modifier(VK.command, down: true)
        harness.modifier(VK.shift, down: true)
        harness.modifier(VK.option, down: true)
        harness.modifier(VK.rightControl, down: true)
        harness.key(VK.leftArrow, down: true)
        XCTAssertEqual(harness.remote.keysDown.count, 5)

        let inputs = harness.translator.releaseAll()
        XCTAssertEqual(inputs.first, .key(SC.left, down: false), "non-modifier keys are released first")
        XCTAssertTrue(inputs.allSatisfy { if case .key(_, down: false) = $0 { true } else { false } })
        harness.remote.apply(inputs)
        assertClean(harness)

        XCTAssertEqual(harness.translator.releaseAll(), [], "nothing left to release")
        // Late physical releases after focus loss send nothing.
        XCTAssertEqual(harness.key(VK.leftArrow, down: false), .ignore)
        XCTAssertEqual(harness.send(MacKeyEvent(keyCode: VK.command, isDown: false)), .ignore)
    }

    func testReleaseAllDuringRemappedCombo() {
        let harness = Harness()
        harness.modifier(VK.command, down: true)
        harness.modifier(VK.shift, down: true)
        harness.key(VK.z, down: true)
        harness.releaseAll()
        assertClean(harness)
    }

    func testReleaseAllWithWindowsKeyHeldMasksTheStartMenu() {
        let harness = Harness()
        harness.modifier(VK.rightCommand, down: true)
        XCTAssertEqual(harness.translator.releaseAll(), SC.tap(SC.lctrl) + [.key(SC.lwin, down: false)])
    }

    func testKeysWorkAgainAfterReleaseAll() {
        let harness = Harness()
        harness.modifier(VK.command, down: true)
        harness.releaseAll()
        harness.chord([VK.command], VK.c)
        XCTAssertEqual(harness.remote.combos, [RemoteCombo(modifiers: [SC.lctrl], key: SC.c)])
        assertClean(harness)
    }
}
