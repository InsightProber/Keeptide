import Carbon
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

    func testSwitchingTheTargetWithTheSameKeyDiscardsThePreviousWindowsHeldGesture() {
        let platform = QueueShortcutPlatformFake()
        let binding = QueueShortcutBinding(registration: platform.registration)
        XCTAssertTrue(binding.apply(.register(keyCode: 9, target: .textEdit)))
        binding.keys.press(entryID: UUID(), target: .textEdit)

        XCTAssertTrue(binding.apply(.register(keyCode: 9, target: .notes)))

        XCTAssertNil(binding.keys.release())
        XCTAssertEqual(platform.events, ["register:9", "unregister:1", "register:9"])
    }

    func testAnEventRechecksLiveEligibilityBeforeChoosingOrReleasingAnEntry() throws {
        let platform = QueueShortcutPlatformFake()
        let binding = QueueShortcutBinding(registration: platform.registration)
        XCTAssertTrue(binding.apply(makeDecision()))
        let id = try XCTUnwrap(binding.registrationID)

        let target = try XCTUnwrap(binding.target(forEvent: id) { binding.apply(self.makeDecision()) })
        binding.keys.press(entryID: UUID(), target: target)
        XCTAssertNil(binding.target(forEvent: id) { binding.apply(self.makeDecision(fallback: .secureInput)) })
        XCTAssertNil(binding.keys.release())
        XCTAssertFalse(binding.isRegistered)
        XCTAssertNil(binding.target(forEvent: id) { XCTFail("An expired callback cannot register Command-V") })
    }

    func testAQueuedCallbackForOneWindowCannotSelectAnotherWindowOfTheSameApp() throws {
        let platform = QueueShortcutPlatformFake()
        let binding = QueueShortcutBinding(registration: platform.registration)
        XCTAssertTrue(binding.apply(makeDecision()))
        let oldID = try XCTUnwrap(binding.registrationID)
        let secondWindow = PasteTarget(processIdentifier: PasteTarget.textEdit.processIdentifier,
                                       bundleIdentifier: PasteTarget.textEdit.bundleIdentifier,
                                       name: PasteTarget.textEdit.name, windowNumber: 42)
        XCTAssertNil(binding.target(forEvent: oldID) { binding.apply(.register(keyCode: 9, target: secondWindow)) })
        let newID = try XCTUnwrap(binding.registrationID)
        XCTAssertNotEqual(oldID, newID)
        XCTAssertNil(binding.target(forEvent: oldID) { XCTFail("This event belongs to the first window") })
        XCTAssertEqual(binding.target(forEvent: newID) { binding.apply(.register(keyCode: 9, target: secondWindow)) },
                       secondWindow)
        XCTAssertNil(binding.keys.release(), "An unpaired release must not consume a row")
    }

    func testBindingRegistersOnceAndExitReleasesHandleAndHeldGestureExactlyOnce() {
        let platform = QueueShortcutPlatformFake()
        let binding = QueueShortcutBinding(registration: platform.registration)

        let active = makeDecision()
        XCTAssertTrue(binding.apply(active))
        XCTAssertTrue(binding.apply(active))
        XCTAssertEqual(platform.events, ["register:9"])
        XCTAssertTrue(binding.isRegistered)
        XCTAssertEqual(binding.registeredKey, 9)

        binding.keys.press(entryID: UUID(), target: .textEdit)
        XCTAssertFalse(binding.apply(.stop(.queueUnavailable)))
        XCTAssertFalse(binding.apply(.stop(.queueUnavailable)))

        XCTAssertEqual(platform.events, ["register:9", "unregister:1"])
        XCTAssertFalse(binding.isRegistered)
        XCTAssertNil(binding.registeredKey)
        XCTAssertNil(binding.keys.release())
    }

    func testRegistrationConflictReleasesPriorHandleAndHasNoReplacementSideEffects() {
        let platform = QueueShortcutPlatformFake()
        let binding = QueueShortcutBinding(registration: platform.registration)
        XCTAssertTrue(binding.apply(makeDecision()))
        binding.keys.press(entryID: UUID(), target: .notes)
        platform.nextRegistrationStatus = OSStatus(eventHotKeyExistsErr)

        XCTAssertFalse(binding.apply(.register(keyCode: 47, target: .textEdit)))

        XCTAssertEqual(platform.events, ["register:9", "unregister:1", "register:47"])
        XCTAssertFalse(binding.isRegistered)
        XCTAssertNil(binding.registeredKey)
        XCTAssertNil(binding.keys.release())
        XCTAssertEqual(platform.liveHandles, [])
        XCTAssertEqual(binding.lastRegistrationStatus, OSStatus(eventHotKeyExistsErr))

        platform.nextRegistrationStatus = OSStatus(eventHotKeyExistsErr)
        XCTAssertFalse(binding.apply(.register(keyCode: 8, target: .textEdit)))
        XCTAssertEqual(platform.events.last, "register:8")
        XCTAssertEqual(platform.events.filter { $0.hasPrefix("unregister:") }.count, 1)
    }

    func testActiveAndUsingStatesRequestTheSemanticCommandVKey() {
        XCTAssertEqual(makeDecision(phase: .active), .register(keyCode: 9, target: .textEdit))
        XCTAssertEqual(makeDecision(phase: .using(entryID: UUID(), useID: UUID())),
                       .register(keyCode: 9, target: .textEdit))
    }

    func testMissingVExitAndPauseStatesReleaseTheProductBinding() {
        let decisions = [
            makeDecision(semanticV: nil),
            makeDecision(phase: .inactive),
            makeDecision(phase: .paused(.copiedInstead(.targetChanged), entryID: UUID())),
            makeDecision(phase: .awaitingConfirmation(entryID: UUID(), useID: UUID()))
        ]

        for decision in decisions {
            assertDecisionReleasesBinding(decision)
        }
    }

    func testHiddenQueueWindowStopsEvenWhenEntriesRemain() {
        XCTAssertEqual(
            makeDecision(windowVisible: false),
            .stop(.queueWindowHidden)
        )
    }

    func testHidingQueueWindowInvalidatesHeldGestureAndDelayedRelease() throws {
        let platform = QueueShortcutPlatformFake()
        let binding = QueueShortcutBinding(registration: platform.registration)
        XCTAssertTrue(binding.apply(makeDecision()))
        let id = try XCTUnwrap(binding.registrationID)
        binding.keys.press(entryID: UUID(), target: .textEdit)

        // This models the visibility callback racing with Carbon's delayed key-up.
        XCTAssertNil(binding.target(forEvent: id) {
            binding.apply(.stop(.queueWindowHidden))
        })
        XCTAssertNil(binding.keys.release())
        XCTAssertFalse(binding.isRegistered)
        XCTAssertEqual(platform.events, ["register:9", "unregister:1"])
    }

    func testForegroundEditingPermissionAndSecureInputStatesReleaseTheProductBinding() {
        let permission = makeDecision(fallback: .notPermitted)
        let secureInput = makeDecision(fallback: .secureInput)
        XCTAssertEqual(permission, .stop(.delivery(.notPermitted, target: .textEdit)))
        XCTAssertEqual(secureInput, .stop(.delivery(.secureInput, target: .textEdit)))
        let decisions = [
            makeDecision(applicationIsEditing: true),
            permission,
            secureInput,
            makeDecision(hasEntries: false),
            makeDecision(servicesAvailable: false)
        ]

        for decision in decisions {
            assertDecisionReleasesBinding(decision)
        }
    }

    func testStoppedStatesDoNotReadDeliveryOrInputSource() {
        let scenarios: [(Bool, Bool, Bool, PasteQueuePhase, QueueShortcutDecision, Int)] = [
            (false, true, false, .active, .stop(.servicesUnavailable), 0),
            (true, false, false, .active, .stop(.queueEmpty), 0),
            (true, true, true, .active, .stop(.keeptideActive), 1),
            (true, true, false, .paused(.copiedInstead(.targetChanged), entryID: UUID()),
             .stop(.queueUnavailable), 1)
        ]
        for (services, entries, editing, phase, expected, expectedApplicationReads) in scenarios {
            var applicationReads = 0
            var deliveryReads = 0
            var keyReads = 0
            let decision = QueueShortcutEligibility.decide(
                servicesAvailable: services,
                windowVisible: true,
                hasEntries: entries,
                phase: phase,
                applicationIsEditing: { applicationReads += 1; return editing },
                delivery: { deliveryReads += 1; return (.textEdit, nil) },
                semanticV: { keyReads += 1; return 9 }
            )

            XCTAssertEqual(decision, expected)
            XCTAssertEqual(applicationReads, expectedApplicationReads)
            XCTAssertEqual(deliveryReads, 0)
            XCTAssertEqual(keyReads, 0)
        }
    }

    private func assertDecisionReleasesBinding(_ decision: QueueShortcutDecision) {
        let platform = QueueShortcutPlatformFake()
        let binding = QueueShortcutBinding(registration: platform.registration)
        XCTAssertTrue(binding.apply(makeDecision()))
        binding.keys.press(entryID: UUID(), target: .textEdit)

        XCTAssertFalse(binding.apply(decision))

        XCTAssertEqual(platform.events, ["register:9", "unregister:1"])
        XCTAssertFalse(binding.isRegistered)
        XCTAssertNil(binding.registeredKey)
        XCTAssertNil(binding.keys.release())
    }

    private func makeDecision(
        servicesAvailable: Bool = true,
        hasEntries: Bool = true,
        applicationIsEditing: Bool = false,
        phase: PasteQueuePhase = .active,
        fallback: DirectPasteFallback? = nil,
        semanticV: UInt32? = 9,
        windowVisible: Bool = true
    ) -> QueueShortcutDecision {
        QueueShortcutEligibility.decide(
            servicesAvailable: servicesAvailable,
            windowVisible: windowVisible,
            hasEntries: hasEntries,
            phase: phase,
            applicationIsEditing: { applicationIsEditing },
            delivery: { (.textEdit, fallback) },
            semanticV: { semanticV }
        )
    }
}

@MainActor
private final class QueueShortcutPlatformFake {
    var nextRegistrationStatus: OSStatus = noErr
    private(set) var events = [String]()
    private(set) var liveHandles = [EventHotKeyRef]()
    private var nextHandle = 1

    lazy var registration = QueueShortcutRegistration(
        register: { [weak self] keyCode, _, reference in
            guard let self else { return OSStatus(paramErr) }
            self.events.append("register:\(keyCode)")
            let status = self.nextRegistrationStatus
            self.nextRegistrationStatus = noErr
            guard status == noErr else { return status }
            let handle = EventHotKeyRef(bitPattern: self.nextHandle)!
            self.nextHandle += 1
            self.liveHandles.append(handle)
            reference = handle
            return noErr
        },
        unregister: { [weak self] reference in
            guard let self else { return }
            self.events.append("unregister:\(Int(bitPattern: reference))")
            self.liveHandles.removeAll { $0 == reference }
        }
    )
}
