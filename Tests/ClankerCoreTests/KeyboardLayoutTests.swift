import Carbon.HIToolbox
import XCTest
@testable import ClankerCore

final class KeyboardLayoutTests: XCTestCase {
    private func layout(_ id: String) throws -> KeyboardLayout {
        let match = [kTISPropertyInputSourceID as String: "com.apple.keylayout.\(id)"] as CFDictionary
        let found = TISCreateInputSourceList(match, true)?.takeRetainedValue() as? [TISInputSource] ?? []
        return try XCTUnwrap(KeyboardLayout(XCTUnwrap(found.first, "\(id) comes with macOS")), id)
    }

    /// The same shortcut is a different key on different keyboards. The numbers are positions, named by what a US keyboard has there.
    @MainActor
    func testAShortcutPressesTheKeyThatTypesItsLetter() throws {
        for (id, letter, position) in [("US", "a", kVK_ANSI_A), ("US", ",", kVK_ANSI_Comma), ("French", "a", kVK_ANSI_Q), ("French", "q", kVK_ANSI_A),
                                       ("French", "z", kVK_ANSI_W), ("French", "w", kVK_ANSI_Z), ("German", "z", kVK_ANSI_Y),
                                       ("Dvorak", "c", kVK_ANSI_I), ("DVORAK-QWERTYCMD", "c", kVK_ANSI_C), ("Russian", "c", kVK_ANSI_C)] {
            XCTAssertEqual(try layout(id).keyCode(typing: letter).map(Int.init), position, "\(letter) on \(id)")
        }
    }
}
