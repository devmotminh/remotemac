@testable import InputEngine
import XCTest

/// Checks the positional table against kVK values from Carbon's Events.h and set-1 scancodes
/// from Microsoft's keyboard scan code specification, both written out literally here.
final class ScancodeTableTests: XCTestCase {
    private func assertTable(
        _ rows: [(UInt16, UInt16, Bool)],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for (macKeyCode, scancode, extended) in rows {
            XCTAssertEqual(
                ScancodeTable.key(forMacKeyCode: macKeyCode),
                .scancode(scancode, extended: extended),
                String(format: "Mac key code 0x%02X", macKeyCode),
                file: file,
                line: line
            )
        }
    }

    func testLetters() {
        assertTable([
            (0x00, 0x1E, false), (0x0B, 0x30, false), (0x08, 0x2E, false), (0x02, 0x20, false),
            (0x0E, 0x12, false), (0x03, 0x21, false), (0x05, 0x22, false), (0x04, 0x23, false),
            (0x22, 0x17, false), (0x26, 0x24, false), (0x28, 0x25, false), (0x25, 0x26, false),
            (0x2E, 0x32, false), (0x2D, 0x31, false), (0x1F, 0x18, false), (0x23, 0x19, false),
            (0x0C, 0x10, false), (0x0F, 0x13, false), (0x01, 0x1F, false), (0x11, 0x14, false),
            (0x20, 0x16, false), (0x09, 0x2F, false), (0x0D, 0x11, false), (0x07, 0x2D, false),
            (0x10, 0x15, false), (0x06, 0x2C, false),
        ])
    }

    func testDigitRow() {
        assertTable([
            (0x12, 0x02, false), (0x13, 0x03, false), (0x14, 0x04, false), (0x15, 0x05, false),
            (0x17, 0x06, false), (0x16, 0x07, false), (0x1A, 0x08, false), (0x1C, 0x09, false),
            (0x19, 0x0A, false), (0x1D, 0x0B, false),
        ])
    }

    func testPunctuation() {
        assertTable([
            (0x1B, 0x0C, false), (0x18, 0x0D, false), (0x21, 0x1A, false), (0x1E, 0x1B, false),
            (0x29, 0x27, false), (0x27, 0x28, false), (0x32, 0x29, false), (0x2A, 0x2B, false),
            (0x2B, 0x33, false), (0x2F, 0x34, false), (0x2C, 0x35, false),
        ])
    }

    func testEditingKeys() {
        assertTable([
            (0x24, 0x1C, false), (0x30, 0x0F, false), (0x31, 0x39, false), (0x33, 0x0E, false),
            (0x35, 0x01, false),
        ])
    }

    func testFunctionKeysF1ToF20() {
        assertTable([
            (0x7A, 0x3B, false), (0x78, 0x3C, false), (0x63, 0x3D, false), (0x76, 0x3E, false),
            (0x60, 0x3F, false), (0x61, 0x40, false), (0x62, 0x41, false), (0x64, 0x42, false),
            (0x65, 0x43, false), (0x6D, 0x44, false), (0x67, 0x57, false), (0x6F, 0x58, false),
            (0x69, 0x64, false), (0x6B, 0x65, false), (0x71, 0x66, false), (0x6A, 0x67, false),
            (0x40, 0x68, false), (0x4F, 0x69, false), (0x50, 0x6A, false), (0x5A, 0x6B, false),
        ])
    }

    func testArrowsAndNavigationAreExtended() {
        assertTable([
            (0x7B, 0x4B, true), (0x7C, 0x4D, true), (0x7E, 0x48, true), (0x7D, 0x50, true),
            (0x73, 0x47, true), (0x77, 0x4F, true), (0x74, 0x49, true), (0x79, 0x51, true),
            (0x75, 0x53, true), (0x72, 0x52, true), (0x6E, 0x5D, true),
        ])
    }

    func testKeypad() {
        assertTable([
            (0x52, 0x52, false), (0x53, 0x4F, false), (0x54, 0x50, false), (0x55, 0x51, false),
            (0x56, 0x4B, false), (0x57, 0x4C, false), (0x58, 0x4D, false), (0x59, 0x47, false),
            (0x5B, 0x48, false), (0x5C, 0x49, false), (0x41, 0x53, false), (0x43, 0x37, false),
            (0x45, 0x4E, false), (0x4E, 0x4A, false), (0x4B, 0x35, true), (0x4C, 0x1C, true),
            (0x51, 0x59, false), (0x47, 0x45, false),
        ])
    }

    func testModifiersByPosition() {
        assertTable([
            (0x3B, 0x1D, false), (0x3E, 0x1D, true),  // Control → Ctrl
            (0x38, 0x2A, false), (0x3C, 0x36, false),  // Shift
            (0x3A, 0x38, false), (0x3D, 0x38, true),  // Option → Alt
            (0x37, 0x5B, true), (0x36, 0x5C, true),  // Command → Win (by position)
            (0x39, 0x3A, false),  // Caps Lock
        ])
    }

    func testISOAndJISExtras() {
        assertTable([
            (0x0A, 0x56, false),  // ISO §, the 102nd key
            (0x5D, 0x7D, false),  // JIS ¥
            (0x5E, 0x73, false),  // JIS _ (Ro)
            (0x5F, 0x7E, false),  // JIS keypad comma
            (0x66, 0x7B, false),  // Eisu → NonConvert
            (0x68, 0x79, false),  // Kana → Convert
        ])
    }

    func testKeysWithoutPCEquivalentAreUnmapped() {
        for code: UInt16 in [0x34, 0x3F, 0x42, 0x44, 0x46, 0x48, 0x49, 0x4A, 0x4D, 0x6C, 0x70, 0x7F] {
            XCTAssertNil(ScancodeTable.key(forMacKeyCode: code), String(format: "0x%02X", code))
        }
    }

    func testEveryMacKeyMapsToADistinctScancode() {
        let values = Array(ScancodeTable.entries.values)
        XCTAssertEqual(Set(values).count, values.count)
    }

    func testUSCharacters() {
        XCTAssertEqual(ScancodeTable.usCharacter(forMacKeyCode: 0x00, shifted: false), "a")
        XCTAssertEqual(ScancodeTable.usCharacter(forMacKeyCode: 0x00, shifted: true), "A")
        XCTAssertEqual(ScancodeTable.usCharacter(forMacKeyCode: 0x12, shifted: true), "!")
        XCTAssertEqual(ScancodeTable.usCharacter(forMacKeyCode: 0x27, shifted: true), "\"")
        XCTAssertEqual(ScancodeTable.usCharacter(forMacKeyCode: 0x32, shifted: false), "`")
        XCTAssertEqual(ScancodeTable.usCharacter(forMacKeyCode: 0x31, shifted: false), " ")
        XCTAssertEqual(ScancodeTable.usCharacter(forMacKeyCode: 0x53, shifted: false), "1")
        XCTAssertNil(ScancodeTable.usCharacter(forMacKeyCode: 0x0A, shifted: false))  // ISO §
        XCTAssertNil(ScancodeTable.usCharacter(forMacKeyCode: 0x24, shifted: false))  // Return
    }

    func testReverseUSMappingPrefersMainKeys() {
        XCTAssertEqual(ScancodeTable.usKey(for: "a")?.macKeyCode, 0x00)
        XCTAssertEqual(ScancodeTable.usKey(for: "a")?.shifted, false)
        XCTAssertEqual(ScancodeTable.usKey(for: "Z")?.macKeyCode, 0x06)
        XCTAssertEqual(ScancodeTable.usKey(for: "Z")?.shifted, true)
        XCTAssertEqual(ScancodeTable.usKey(for: "~")?.macKeyCode, 0x32)
        XCTAssertEqual(ScancodeTable.usKey(for: "1")?.macKeyCode, 0x12)  // not keypad 1
        XCTAssertEqual(ScancodeTable.usKey(for: "*")?.macKeyCode, 0x1C)  // Shift+8, not keypad *
        XCTAssertEqual(ScancodeTable.usKey(for: " ")?.shifted, false)
        XCTAssertNil(ScancodeTable.usKey(for: "ă"))
    }
}
