import XCTest
@testable import Keeptide

@MainActor
final class QueueShortcutTests: XCTestCase {
    func testRepeatsAndUnpairedReleasesCannotSelectAnotherEntry() {
        let keys = QueueShortcutKeys()
        let a = UUID(), b = UUID()
        keys.press(entryID: a, target: .textEdit)
        keys.press(entryID: b, target: .notes)
        XCTAssertEqual(keys.release(), QueueShortcutStroke(entryID: a, target: .textEdit))
        XCTAssertNil(keys.release())
        keys.press(entryID: b, target: .notes)
        XCTAssertEqual(keys.release(), QueueShortcutStroke(entryID: b, target: .notes))
    }

    func testEndingARegistrationDropsTheHeldGesture() {
        let keys = QueueShortcutKeys()
        keys.press(entryID: UUID(), target: .textEdit)
        keys.cancel()
        XCTAssertNil(keys.release())
    }
}
