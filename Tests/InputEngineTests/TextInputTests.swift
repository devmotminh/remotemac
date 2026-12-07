import InputEngine
import XCTest

/// IME text path: Unicode output, marked-text sync (Vietnamese Telex), corrections and emoji.
final class TextInputTests: XCTestCase {
    private func unicodeEvents(_ text: String) -> [RemoteInput] {
        text.utf16.flatMap { [RemoteInput.unicode($0, down: true), .unicode($0, down: false)] }
    }

    private func assertClean(_ harness: Harness, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(harness.remote.keysDown, [], "keys still held on the remote", file: file, line: line)
        XCTAssertEqual(harness.remote.protocolErrors, [], file: file, line: line)
    }

    // MARK: Unicode output

    func testVietnameseSampleGoesOutAsUnicodeCodeUnits() {
        let sample = "Tiếng Việt có dấu: ă â đ ê ô ơ ư ạ ả ã ấ ầ ẩ ẫ ậ"
        for mode in [KeyboardInputMode.auto, .unicode] {
            let translator = KeyTranslator(mode: mode)
            let inputs = translator.commitText(sample, replacing: "")
            XCTAssertEqual(inputs, unicodeEvents(sample), "mode \(mode)")
            XCTAssertEqual(inputs.count, sample.utf16.count * 2)

            var remote = RemoteSimulator()
            remote.apply(inputs)
            XCTAssertEqual(remote.text, sample)
            XCTAssertEqual(remote.protocolErrors, [])
        }
    }

    func testEmojiGoesOutAsSurrogatePairs() {
        let text = "👍🏽 😀"
        let translator = KeyTranslator(mode: .unicode)
        let inputs = translator.commitText(text, replacing: "")
        let units: [UInt16] = [0xD83D, 0xDC4D, 0xD83C, 0xDFFD, 0x0020, 0xD83D, 0xDE00]
        XCTAssertEqual(inputs, units.flatMap { [RemoteInput.unicode($0, down: true), .unicode($0, down: false)] })

        var remote = RemoteSimulator()
        remote.apply(inputs)
        XCTAssertEqual(remote.text, text)
        XCTAssertEqual(remote.protocolErrors, [])
    }

    func testLineBreaksAndTabsUseTheirKeys() {
        let translator = KeyTranslator(mode: .unicode)
        let inputs = translator.commitText("a\r\nb\tc\nd", replacing: "")
        var remote = RemoteSimulator()
        remote.apply(inputs)
        XCTAssertEqual(remote.text, "a\nb\tc\nd")
        XCTAssertEqual(inputs.filter { $0 == .key(SC.returnKey, down: true) }.count, 2, "CRLF is one Return")
        XCTAssertEqual(remote.keysDown, [])
    }

    // MARK: Telex marked text

    /// macOS Telex typing "tiếng" from t-i-e-e-n-g-s: the IME rewrites its marked text on every key.
    func testTelexTiengFromKeystrokes() {
        let harness = Harness(mode: .auto, remoteText: "Xin chào ")
        let keystrokes: [(UInt16, String)] = [
            (VK.t, "t"), (VK.i, "ti"), (VK.e, "tie"), (VK.e, "tiê"),
            (VK.n, "tiên"), (VK.g, "tiêng"), (VK.s, "tiếng"),
        ]
        var marked = ""
        for (keyCode, newMarked) in keystrokes {
            XCTAssertEqual(harness.key(keyCode, down: true), .ignore, "printable keys go to the IME")
            harness.mark(newMarked, previous: marked)
            XCTAssertEqual(harness.key(keyCode, down: false), .ignore)
            marked = newMarked
            XCTAssertEqual(harness.remote.text, "Xin chào " + marked, "remote shows the composition live")
        }
        XCTAssertEqual(harness.translator.commitText("tiếng", replacing: marked), [], "commit equal to marked sends nothing")
        XCTAssertEqual(harness.remote.text, "Xin chào tiếng")
        assertClean(harness)
    }

    func testTelexCorrectionsSendBackspacesThenTheNewSuffix() {
        let translator = KeyTranslator(mode: .auto)
        let backspace = SC.tap(SC.backspace)
        XCTAssertEqual(translator.updateMarkedText("tie", previous: "ti"), unicodeEvents("e"))
        XCTAssertEqual(translator.updateMarkedText("tiê", previous: "tie"), backspace + unicodeEvents("ê"))
        XCTAssertEqual(translator.updateMarkedText("tiên", previous: "tiê"), unicodeEvents("n"))
        XCTAssertEqual(
            translator.updateMarkedText("tiếng", previous: "tiêng"),
            backspace + backspace + backspace + unicodeEvents("ếng")
        )
    }

    func testCommitAfterTelexThenSpace() {
        let harness = Harness(mode: .auto)
        harness.mark("tiếng", previous: "")
        XCTAssertEqual(harness.key(VK.space, down: true), .ignore)
        harness.commit("tiếng", replacing: "tiếng")
        XCTAssertEqual(harness.translator.commitText(" ", replacing: ""), SC.tap(SC.space))
        harness.remote.apply(SC.tap(SC.space))
        harness.key(VK.space, down: false)
        XCTAssertEqual(harness.remote.text, "tiếng ")
        assertClean(harness)
    }

    func testCommitThatDiffersFromMarkedTextReplacesIt() {
        let harness = Harness(mode: .auto)
        harness.mark("tiếng", previous: "")
        harness.commit("tieengs", replacing: "tiếng")
        XCTAssertEqual(harness.remote.text, "tieengs")
        assertClean(harness)
    }

    func testBackspaceInsideCompositionAndCancel() {
        let harness = Harness(mode: .auto, remoteText: "abc ")
        harness.mark("tiếng", previous: "")
        XCTAssertEqual(harness.key(VK.delete, down: true), .ignore, "the IME handles Backspace while composing")
        harness.mark("tiến", previous: "tiếng")
        harness.key(VK.delete, down: false)
        XCTAssertEqual(harness.remote.text, "abc tiến")

        XCTAssertEqual(harness.key(VK.escape, down: true), .ignore)
        harness.mark("", previous: "tiến")
        harness.key(VK.escape, down: false)
        XCTAssertEqual(harness.remote.text, "abc ")

        // With no composition, Backspace is a plain scancode again.
        XCTAssertEqual(harness.press(VK.delete), .forward([.key(SC.backspace, down: true)]))
        XCTAssertEqual(harness.remote.text, "abc")
        assertClean(harness)
    }

    func testBackspaceCountsUnicodeScalars() {
        let translator = KeyTranslator(mode: .auto)
        // One emoji (a surrogate pair) is one character to delete.
        XCTAssertEqual(translator.updateMarkedText("a", previous: "a😀"), SC.tap(SC.backspace))
        // A decomposed accent is deleted separately from its base letter, as Windows does.
        XCTAssertEqual(translator.updateMarkedText("e", previous: "e\u{301}"), SC.tap(SC.backspace))
        XCTAssertEqual(
            translator.updateMarkedText("😀", previous: "👍"),
            SC.tap(SC.backspace) + unicodeEvents("😀")
        )
    }

    func testEmojiInsideMarkedTextRoundTrips() {
        let harness = Harness(mode: .auto, remoteText: "> ")
        harness.mark("a", previous: "")
        harness.mark("a😀", previous: "a")
        harness.mark("a😀🏽", previous: "a😀")
        harness.mark("a👍", previous: "a😀🏽")
        XCTAssertEqual(harness.remote.text, "> a👍")
        harness.commit("a👍b", replacing: "a👍")
        XCTAssertEqual(harness.remote.text, "> a👍b")
        assertClean(harness)
    }

    // MARK: Scancode or Unicode for committed text

    func testAutoModeSendsUSKeyTextAsScancode() {
        let harness = Harness(mode: .auto)
        harness.key(VK.a, down: true)
        XCTAssertEqual(harness.translator.commitText("a", replacing: ""), SC.tap(SC.a))
        harness.remote.apply(SC.tap(SC.a))
        harness.key(VK.a, down: false)

        harness.modifier(VK.shift, down: true)
        harness.key(VK.a, down: true)
        harness.commit("A")
        harness.key(VK.a, down: false)
        harness.modifier(VK.shift, down: false)
        XCTAssertEqual(harness.remote.text, "aA")
        assertClean(harness)
    }

    func testAutoModeSendsTextThatDiffersFromTheKeyAsUnicode() {
        // An input source produced "ế" from the A key position.
        let harness = Harness(mode: .auto)
        harness.key(VK.a, down: true)
        XCTAssertEqual(harness.translator.commitText("ế", replacing: ""), unicodeEvents("ế"))

        // Caps Lock: the Mac typed "A" without Shift, so the US key comparison fails and Unicode is used.
        let caps = Harness(mode: .auto)
        caps.send(MacKeyEvent(keyCode: VK.a, isDown: true, modifiers: .capsLock))
        XCTAssertEqual(caps.translator.commitText("A", replacing: ""), unicodeEvents("A"))
    }

    func testCandidateIsUsedOnlyOnce() {
        let translator = KeyTranslator(mode: .auto)
        _ = translator.translate(MacKeyEvent(keyCode: VK.a, isDown: true))
        XCTAssertEqual(translator.commitText("a", replacing: ""), SC.tap(SC.a))
        XCTAssertEqual(translator.commitText("a", replacing: ""), unicodeEvents("a"))
    }

    func testUnicodeModeNeverUsesScancodesForText() {
        let harness = Harness(mode: .unicode)
        harness.key(VK.a, down: true)
        XCTAssertEqual(harness.translator.commitText("a", replacing: ""), unicodeEvents("a"))
    }

    func testScancodeModeTypesTextWithSynthesizedShift() {
        let harness = Harness(mode: .scancode)
        harness.commit("Hi! ~ă")
        XCTAssertEqual(harness.remote.text, "Hi! ~ă")
        XCTAssertEqual(harness.remote.combos.first, RemoteCombo(modifiers: [SC.lshift], key: .scancode(0x23, extended: false)))
        assertClean(harness)
    }

    func testScancodeModeTextHonoursCapsLock() {
        let harness = Harness(mode: .scancode)
        harness.send(MacKeyEvent(keyCode: VK.capsLock, isDown: true, modifiers: .capsLock))
        harness.commit("Ab1")
        XCTAssertEqual(harness.remote.text, "Ab1")
        assertClean(harness)
    }

    func testScancodeModeTextRestoresAHeldShift() {
        let harness = Harness(mode: .scancode)
        harness.modifier(VK.shift, down: true)
        harness.commit("a")
        XCTAssertEqual(harness.remote.heldModifiers, [SC.lshift], "the user still holds Shift")
        harness.modifier(VK.shift, down: false)
        XCTAssertEqual(harness.remote.text, "a")
        assertClean(harness)
    }
}
