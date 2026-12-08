import AppKit
import XCTest
@testable import Keeptide

/// Direct paste through `PasteService`, with a real temporary store, a named pasteboard and a fake system that
/// posts nothing. Unless a test says otherwise, TextEdit is in front, access is granted, V is key code 9, and
/// the request asks for a paste.
@MainActor
final class PasteGuardTests: XCTestCase {
    private let clip = "Synthetic paste note"
    /// TextEdit, with another of its windows in front.
    private static let otherTextEditWindow = PasteTarget(
        processIdentifier: PasteTarget.textEdit.processIdentifier,
        bundleIdentifier: PasteTarget.textEdit.bundleIdentifier, name: PasteTarget.textEdit.name, windowNumber: 12)

    func testAllChecksPassingWritesHidesThenSendsOneCommandV() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        let log = PasteLog()
        fake.onSend = {
            log.boardAtSend = fixture.board.string(forType: .string)
            log.dismissalsAtSend = log.dismissals
            log.queuedJobRanAtSend = log.queuedJobRan
        }

        let outcome = await paste.execute(request(ref, session, dismiss: {
            log.dismissals += 1
            log.boardAtDismiss = fixture.board.string(forType: .string)
            // It runs at the main actor's next suspension, and there must be none before the keystroke.
            Task { @MainActor in log.queuedJobRan = true }
        }))

        XCTAssertEqual(outcome, .dispatched(.textEdit))
        XCTAssertEqual(fake.sent, [9])
        XCTAssertEqual(log.boardAtDismiss, clip)
        XCTAssertEqual(log.boardAtSend, clip)
        XCTAssertEqual(log.dismissalsAtSend, 1)
        XCTAssertEqual(log.queuedJobRanAtSend, false)
        XCTAssertEqual(log.dismissals, 1)
    }

    func testQueueShortcutUsesOnlyTheRevalidatedProcess() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        var system = fake.system
        var destinations: [pid_t] = []
        system.postQueueCommandV = { key, pid in
            XCTAssertEqual(key, 9)
            destinations.append(pid)
            return true
        }
        let paste = fixture.service(system: system)
        paste.isQueueShortcutRegistered = { true }
        let target = paste.beginSession()
        let sent = await paste.execute(request(ref, target, dismiss: {}))
        XCTAssertEqual(sent, .dispatched(.textEdit))
        XCTAssertEqual(destinations, [PasteTarget.textEdit.processIdentifier])
        XCTAssertTrue(fake.sent.isEmpty)

        let changed = await paste.execute(request(ref, target, dismiss: { fake.front = .notes }))
        XCTAssertEqual(changed, .copiedInstead(.targetChanged))
        XCTAssertEqual(destinations.count, 1)
        XCTAssertTrue(fake.sent.isEmpty)
    }

    func testEndingTheQueueBeforeSendingRestoresOrdinaryPasteDelivery() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        var system = fake.system
        var directedSends = 0
        system.postQueueCommandV = { _, _ in
            directedSends += 1
            return true
        }
        let paste = fixture.service(system: system)
        var registered = true
        paste.isQueueShortcutRegistered = { registered }
        let target = paste.beginSession()
        let outcome = await paste.execute(request(ref, target, dismiss: { registered = false }))

        XCTAssertFalse(registered)
        XCTAssertEqual(outcome, .dispatched(.textEdit))
        XCTAssertEqual(fake.sent, [9])
        XCTAssertEqual(directedSends, 0)
    }

    func testQueueDeliveryUsesTheTargetProcessEvenWhileThePanelHidesToPaste() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        var system = fake.system
        var targets: [pid_t] = []
        var visible = true
        system.postQueueCommandV = { _, pid in targets.append(pid); return true }
        let paste = fixture.service(system: system)
        let session = paste.beginSession(target: .textEdit, queueWindowIsVisible: { visible })
        let outcome = await paste.execute(request(ref, session, dismiss: { visible = false }))

        XCTAssertEqual(outcome, .dispatched(.textEdit))
        XCTAssertEqual(targets, [PasteTarget.textEdit.processIdentifier])
        XCTAssertTrue(fake.sent.isEmpty)
    }

    func testReturnDownJustBeforeThePanelHidesCopiesInstead() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let repository = ContentRepository(controller: fixture.controller)
        let gate = PasteReadGate()
        let started = expectation(description: "Read started")
        // The second request reads through the open gate.
        started.assertForOverFulfill = false
        let paste = fixture.service(system: fake.system, read: { ref in
            started.fulfill()
            await gate.wait()
            return try await repository.read(ref)
        })
        let session = paste.beginSession()
        let log = PasteLog()

        // Return goes down again while the clip is read. Hidden then, the panel would leave the key's repeats to the
        // target, where a terminal would run what it holds: the clip is copied as usual, and nothing is hidden or sent.
        let pending = Task {
            await paste.execute(self.request(ref, session, dismiss: { log.dismissals += 1 },
                                             returnIsDown: { log.returnIsDown }))
        }
        await fulfillment(of: [started], timeout: 3)
        log.returnIsDown = true
        await gate.open()
        let outcome = await pending.value

        XCTAssertEqual(outcome, .copiedInstead(.returnHeld))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(log.dismissals, 0)
        XCTAssertEqual(fake.sent, [])
        try await SearchTestSupport.waitUntil { try await fixture.useCount(ref) == 1 }

        // With Return up, the same request hides the panel and sends ⌘V.
        log.returnIsDown = false
        let pasted = await paste.execute(request(ref, session, dismiss: { log.dismissals += 1 },
                                                 returnIsDown: { log.returnIsDown }))
        XCTAssertEqual(pasted, .dispatched(.textEdit))
        XCTAssertEqual(log.dismissals, 1)
        XCTAssertEqual(fake.sent, [9])
    }

    func testCopyDeliveryNeverSends() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        let log = PasteLog()

        let outcome = await paste.execute(request(ref, session, delivery: .copy, dismiss: { log.dismissals += 1 }))

        XCTAssertEqual(outcome, .copied)
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(log.dismissals, 0)
        // A copy runs no target check: the only probe is the one that recorded the session's target.
        XCTAssertEqual(fake.probes, 1)
    }

    func testTargetAppSwitchedCopiesInstead() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        let log = PasteLog()
        fake.front = .notes

        let outcome = await paste.execute(request(ref, session, dismiss: { log.dismissals += 1 }))

        XCTAssertEqual(outcome, .copiedInstead(.targetChanged))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(log.dismissals, 0)
    }

    func testTargetQuitCopiesInstead() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        fake.front = nil

        let outcome = await paste.execute(request(ref, session))

        XCTAssertEqual(outcome, .copiedInstead(.targetChanged))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])
    }

    func testTargetWindowChangedCopiesInstead() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        XCTAssertEqual(session.target?.windowNumber, 11)
        fake.front = Self.otherTextEditWindow

        let outcome = await paste.execute(request(ref, session))

        XCTAssertEqual(outcome, .copiedInstead(.targetChanged))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])
    }

    func testANewerSessionCopiesInstead() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        _ = paste.beginSession()

        let outcome = await paste.execute(request(ref, session))

        XCTAssertEqual(outcome, .copiedInstead(.targetChanged))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])

        // A session that keeps a recorded target is newer too.
        let reopened = paste.beginSession()
        _ = paste.beginSession(target: .textEdit)
        let afterKeptTarget = await paste.execute(request(ref, reopened))
        XCTAssertEqual(afterKeptTarget, .copiedInstead(.targetChanged))
        XCTAssertEqual(fake.sent, [])
    }

    func testSecureInputCopiesInstead() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        fake.secureInput = true

        let outcome = await paste.execute(request(ref, session))

        XCTAssertEqual(outcome, .copiedInstead(.secureInput))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])
    }

    func testWithoutPermissionCopiesInstead() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        fake.permitted = false
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()

        let outcome = await paste.execute(request(ref, session))

        XCTAssertEqual(outcome, .copiedInstead(.notPermitted))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(fake.accessRequests, 0)
    }

    func testAccessStateAlwaysReadsWhetherTheSystemCurrentlyPermitsPostingEvents() async throws {
        let (fixture, _) = try await makeFixture()
        let refusing = FakeDirectPasteSystem()
        let refused = fixture.service(system: refusing.system)
        XCTAssertEqual(refused.accessState(), .on)

        // Not permitted, and not asked for in this run: off.
        refusing.permitted = false
        XCTAssertEqual(refused.accessState(), .off)

        // Merely opening System Settings does not claim that access changed.
        refused.requestDirectPasteAccess()
        XCTAssertEqual(refusing.accessRequests, 1)
        XCTAssertEqual(refusing.settingsOpened, 1)
        XCTAssertEqual(refused.accessState(), .off)

        // The request API's answer is not a permission-state reading. Even when it accepts the request, the state
        // remains off until the system's preflight says this process may post events.
        let granting = FakeDirectPasteSystem()
        granting.permitted = false
        granting.grantsOnRequest = true
        let granted = fixture.service(system: granting.system)
        granted.requestDirectPasteAccess()
        XCTAssertEqual(granting.accessRequests, 1)
        XCTAssertEqual(granting.settingsOpened, 0)
        XCTAssertEqual(granted.accessState(), .off)

        // Once this run may send keystrokes, it is on, however it got there.
        granting.permitted = true
        XCTAssertEqual(granted.accessState(), .on)
        XCTAssertEqual(granting.sent, [], "Reading the state sends nothing")
    }

    func testSetupNamesTheListThisMacOSShows() {
        func setup(_ major: Int, _ minor: Int) -> DirectPasteSetup {
            DirectPasteSetup(OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0))
        }
        XCTAssertEqual(setup(26, 4).path, "System Settings › Privacy & Security › Accessibility")
        // macOS 27 renamed the same list Device Control and Data Access, and 27.3 System & App Protection Override.
        XCTAssertEqual(setup(27, 0).path, "System Settings › Privacy & Security › Device Control and Data Access")
        XCTAssertEqual(setup(27, 2).path, "System Settings › Privacy & Security › Device Control and Data Access")
        XCTAssertEqual(setup(27, 3).path, "System Settings › Privacy & Security › System & App Protection Override")
        XCTAssertEqual(setup(28, 0), .appProtectionOverride)
    }

    func testTheStepsUseWhatThisMacOSShowsAndLeadToEveryApp() {
        for setup in [DirectPasteSetup.accessibility, .deviceControl, .appProtectionOverride] {
            // The list is named as System Settings names it, and every step list ends where a grant is seen.
            XCTAssertTrue(setup.steps.contains { $0.contains("Privacy & Security › \(setup.listName)") }, "\(setup)")
            XCTAssertEqual(setup.steps.last, "Quit and reopen Keeptide.")
            // Against macOS's warnings: what the access is for.
            XCTAssertTrue(setup.reassurance.contains("only to press ⌘C when you ask to copy a selection"), "\(setup)")
            XCTAssertTrue(setup.reassurance.contains("⌘V after you choose what to paste"), "\(setup)")
        }
        // From 27.3 Keeptide is added with + and the verified system override is named exactly.
        let override = DirectPasteSetup.appProtectionOverride
        XCTAssertTrue(override.steps.contains { $0.contains("click + and choose Keeptide") })
        XCTAssertTrue(override.steps.contains { $0.contains("Click Override System Protections") })
    }

    func testARequestNeverSubstitutesForVerifiedPermissionInThisOrANewService() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        fake.setup = .appProtectionOverride
        fake.permitted = false
        let paste = fixture.service(system: fake.system)

        XCTAssertEqual(paste.accessState(), .off)
        paste.requestDirectPasteAccess()
        XCTAssertEqual(fake.accessRequests, 1)
        XCTAssertEqual(paste.accessState(), .off)
        let asked = await paste.execute(request(ref, paste.beginSession()))
        XCTAssertEqual(asked, .copiedInstead(.notPermitted))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])

        // A newly constructed service over the same system state, as after reopening, still has no verified access.
        let reopened = fixture.service(system: fake.system)
        XCTAssertEqual(reopened.accessState(), .off)
        XCTAssertEqual(reopened.availability(for: reopened.beginSession()), .copy(.notPermitted))
        XCTAssertEqual(reopened.queueShortcutFallback(for: .textEdit), .notPermitted)
        let afterReopen = await reopened.execute(request(ref, reopened.beginSession()))
        XCTAssertEqual(afterReopen, .copiedInstead(.notPermitted))
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(fake.accessRequests, 1, "Reading the state asks nothing")

        // Only a fresh verified preflight turns it on.
        fake.permitted = true
        XCTAssertEqual(reopened.accessState(), .on)
    }

    func testUnresolvedKeyCopiesInstead() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let log = PasteLog()
        fake.keyCode = nil

        let outcome = await paste.execute(request(ref, paste.beginSession(), dismiss: { log.dismissals += 1 }))

        XCTAssertEqual(outcome, .copiedInstead(.cannotSendKeystroke))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(log.dismissals, 0)

        // A keystroke the system cannot post is the same failure, found after the panel hid.
        fake.keyCode = 9
        fake.postSucceeds = false
        let unposted = await paste.execute(request(ref, paste.beginSession(), dismiss: { log.dismissals += 1 }))
        XCTAssertEqual(unposted, .copiedInstead(.cannotSendKeystroke))
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(log.dismissals, 1)
    }

    func testTestSessionsPasteOnlyIntoTheHost() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system,
                                    directPasteOnlyTo: CaptureTestConfiguration.systemTestHostBundleIdentifier)

        let intoTextEdit = await paste.execute(request(ref, paste.beginSession()))

        XCTAssertEqual(intoTextEdit, .copiedInstead(.testSessionTarget))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])

        // An app without a bundle identifier is not the host either.
        fake.front = PasteTarget(processIdentifier: 505, bundleIdentifier: nil, name: "App", windowNumber: 51)
        let intoUnidentified = await paste.execute(request(ref, paste.beginSession()))

        XCTAssertEqual(intoUnidentified, .copiedInstead(.testSessionTarget))
        XCTAssertEqual(fake.sent, [])

        fake.front = .testHost
        let intoHost = await paste.execute(request(ref, paste.beginSession()))

        XCTAssertEqual(intoHost, .dispatched(.testHost))
        XCTAssertEqual(fake.sent, [9])
    }

    func testTargetChangingWhileThePanelHidesCopiesInstead() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        let log = PasteLog()

        let outcome = await paste.execute(request(ref, session, dismiss: {
            log.dismissals += 1
            fake.front = Self.otherTextEditWindow
        }))

        XCTAssertEqual(outcome, .copiedInstead(.targetChanged))
        XCTAssertEqual(log.dismissals, 1)
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])

        // A panel that ends its session while it hides gives up the target too.
        fake.front = .textEdit
        let ending = paste.beginSession()
        let endedWhileHiding = await paste.execute(request(ref, ending, dismiss: { ending.end() }))
        XCTAssertEqual(endedWhileHiding, .copiedInstead(.targetChanged))
        XCTAssertEqual(fake.sent, [])
    }

    func testUnreadyOrStaleContentDoesNothing() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let log = PasteLog()
        let before = fixture.board.changeCount

        let unreadable = fixture.service(system: fake.system, read: { _ in throw StoreError.staleReference })
        let unread = await unreadable.execute(request(ref, unreadable.beginSession(),
                                                      dismiss: { log.dismissals += 1 }))
        XCTAssertEqual(unread, .refused(.contentUnavailable))

        let paste = fixture.service(system: fake.system)
        let changed = ContentRef(itemID: ref.itemID, facet: ref.facet, version: ref.version,
                                 digest: Data(repeating: 1, count: 32))
        let changedOutcome = await paste.execute(request(changed, paste.beginSession(),
                                                         dismiss: { log.dismissals += 1 }))
        XCTAssertEqual(changedOutcome, .refused(.contentUnavailable))

        let session = paste.beginSession()
        let old = request(ref, session, dismiss: { log.dismissals += 1 })
        session.advanceQueryGeneration()
        let oldOutcome = await paste.execute(old)
        XCTAssertEqual(oldOutcome, .refused(.stale))

        // The selection moves on while the clip is being read.
        let repository = ContentRepository(controller: fixture.controller)
        let gate = PasteReadGate()
        let started = expectation(description: "Read started")
        let held = fixture.service(system: fake.system, read: { ref in
            started.fulfill()
            await gate.wait()
            return try await repository.read(ref)
        })
        let heldSession = held.beginSession()
        let pending = Task { await held.execute(self.request(ref, heldSession, dismiss: { log.dismissals += 1 })) }
        await fulfillment(of: [started], timeout: 3)
        heldSession.advanceQueryGeneration()
        await gate.open()
        let heldOutcome = await pending.value
        XCTAssertEqual(heldOutcome, .refused(.stale))

        XCTAssertEqual(fixture.board.changeCount, before)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(log.dismissals, 0)
        try await Task.sleep(for: .milliseconds(100))
        let uses = try await fixture.useCount(ref)
        XCTAssertEqual(uses, 0)
    }

    func testNoTargetOnlyCopies() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        fake.front = nil
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()

        XCTAssertNil(session.target)
        XCTAssertEqual(paste.availability(for: session), .copy(.noTarget))
        // An app that comes forward later does not give the session a target.
        fake.front = .textEdit
        let outcome = await paste.execute(request(ref, session))

        XCTAssertEqual(outcome, .copiedInstead(.noTarget))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])
    }

    func testKeyCodeIsResolvedWhenSending() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        XCTAssertEqual(paste.availability(for: session), .paste(.textEdit))
        fake.keyCode = 47

        let outcome = await paste.execute(request(ref, session))

        XCTAssertEqual(outcome, .dispatched(.textEdit))
        XCTAssertEqual(fake.sent, [47])

        // A layout that changes while the panel hides is the one the keystroke uses.
        let changedWhileHiding = await paste.execute(request(ref, paste.beginSession(), dismiss: { fake.keyCode = 9 }))
        XCTAssertEqual(changedWhileHiding, .dispatched(.textEdit))
        XCTAssertEqual(fake.sent, [47, 9])
    }

    func testAvailabilityReflectsTheChecksAtOpen() throws {
        let fixture = try PasteFixture(self)
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)

        XCTAssertEqual(paste.availability(for: paste.beginSession()), .paste(.textEdit))
        fake.permitted = false
        XCTAssertEqual(paste.availability(for: paste.beginSession()), .copy(.notPermitted))
        fake.permitted = true
        fake.secureInput = true
        XCTAssertEqual(paste.availability(for: paste.beginSession()), .copy(.secureInput))
        fake.secureInput = false
        fake.keyCode = nil
        XCTAssertEqual(paste.availability(for: paste.beginSession()), .copy(.cannotSendKeystroke))

        // With several checks failing, the first one in order is the reason.
        fake.secureInput = true
        XCTAssertEqual(paste.availability(for: paste.beginSession()), .copy(.secureInput))
        fake.permitted = false
        XCTAssertEqual(paste.availability(for: paste.beginSession()), .copy(.notPermitted))
        // Checking only asks: it neither sends nor asks for access.
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(fake.accessRequests, 0)
        XCTAssertEqual(fake.settingsOpened, 0)
    }

    /// Each pair of neighbouring checks fails together here, and the earlier one must be the reason.
    /// `testAvailabilityReflectsTheChecksAtOpen` pins secure input before the key code.
    func testAnEarlierCheckWinsOverTheNextOne() throws {
        let fixture = try PasteFixture(self)
        let fake = FakeDirectPasteSystem()
        let testSession = fixture.service(system: fake.system,
                                          directPasteOnlyTo: CaptureTestConfiguration.systemTestHostBundleIdentifier)

        // No target comes before the test session's host rule.
        XCTAssertEqual(testSession.availability(for: testSession.beginSession(target: nil)), .copy(.noTarget))

        // The host rule comes before permission.
        let nonHost = testSession.beginSession()
        fake.permitted = false
        XCTAssertEqual(testSession.availability(for: nonHost), .copy(.testSessionTarget))

        // Permission comes before the target, and without it the window list is not read.
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()
        fake.front = Self.otherTextEditWindow
        let probes = fake.probes
        XCTAssertEqual(paste.availability(for: session), .copy(.notPermitted))
        XCTAssertEqual(fake.probes, probes)

        // The target comes before secure input.
        fake.permitted = true
        fake.secureInput = true
        XCTAssertEqual(paste.availability(for: session), .copy(.targetChanged))
    }

    func testBeginSessionProbesOnceAndAnExplicitTargetIsNotProbed() throws {
        let fixture = try PasteFixture(self)
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)

        let session = paste.beginSession()
        XCTAssertEqual(fake.probes, 1)
        XCTAssertEqual(session.target, .textEdit)

        let kept = paste.beginSession(target: .notes)
        XCTAssertEqual(fake.probes, 1)
        XCTAssertEqual(kept.target, .notes)
        XCTAssertNotEqual(kept.sessionGeneration, session.sessionGeneration)
        XCTAssertNil(paste.beginSession(target: nil).target)
        XCTAssertEqual(fake.probes, 1)
    }

    func testEachFinishedActionRecordsOneReceipt() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let session = paste.beginSession()

        let dispatched = await paste.execute(request(ref, session))
        XCTAssertEqual(dispatched, .dispatched(.textEdit))
        try await SearchTestSupport.waitUntil { try await fixture.useCount(ref) == 1 }

        fake.secureInput = true
        let copiedBeforeHiding = await paste.execute(request(ref, session))
        XCTAssertEqual(copiedBeforeHiding, .copiedInstead(.secureInput))
        try await SearchTestSupport.waitUntil { try await fixture.useCount(ref) == 2 }

        fake.secureInput = false
        let copiedAfterHiding = await paste.execute(request(ref, session, dismiss: { fake.front = .notes }))
        XCTAssertEqual(copiedAfterHiding, .copiedInstead(.targetChanged))
        try await SearchTestSupport.waitUntil { try await fixture.useCount(ref) == 3 }

        let copied = await paste.execute(request(ref, session, delivery: .copy))
        XCTAssertEqual(copied, .copied)
        try await SearchTestSupport.waitUntil { try await fixture.useCount(ref) == 4 }

        let stale = request(ref, session)
        session.advanceQueryGeneration()
        let refused = await paste.execute(stale)
        XCTAssertEqual(refused, .refused(.stale))
        try await Task.sleep(for: .milliseconds(100))
        let uses = try await fixture.useCount(ref)
        XCTAssertEqual(uses, 4)
        XCTAssertEqual(fake.sent, [9])
    }

    func testRequestingAccessOpensSettingsWhenTheSystemDoesNotGrantIt() throws {
        let fixture = try PasteFixture(self)
        let refusing = FakeDirectPasteSystem()
        let granting = FakeDirectPasteSystem()
        granting.grantsOnRequest = true

        fixture.service(system: refusing.system).requestDirectPasteAccess()
        fixture.service(system: granting.system).requestDirectPasteAccess()

        XCTAssertEqual(refusing.accessRequests, 1)
        XCTAssertEqual(refusing.settingsOpened, 1)
        XCTAssertEqual(granting.accessRequests, 1)
        XCTAssertEqual(granting.settingsOpened, 0)
    }

    func testAPasteRequestThatCannotHideThePanelOnlyCopies() async throws {
        let (fixture, ref) = try await makeFixture()
        let fake = FakeDirectPasteSystem()
        let paste = fixture.service(system: fake.system)
        let log = PasteLog()
        // A debug build stops at the report; the test records it instead.
        paste.reportProgrammingError = { log.programmingErrors.append($0) }
        let session = paste.beginSession()
        let unhidable = PasteRequest(ref: ref, queryGeneration: session.queryGeneration, mode: .original,
                                     session: session, delivery: .paste)

        let outcome = await paste.execute(unhidable)

        XCTAssertEqual(outcome, .copiedInstead(.cannotSendKeystroke))
        XCTAssertEqual(fixture.board.string(forType: .string), clip)
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(log.programmingErrors.count, 1)

        // It is the reason whatever the checks would say.
        fake.permitted = false
        let withoutPermission = await paste.execute(unhidable)
        XCTAssertEqual(withoutPermission, .copiedInstead(.cannotSendKeystroke))
        XCTAssertEqual(fake.sent, [])
        XCTAssertEqual(log.programmingErrors.count, 2)
    }

    private func makeFixture() async throws -> (PasteFixture, ContentRef) {
        let fixture = try PasteFixture(self)
        let ref = try await fixture.insert([[("public.utf8-plain-text", Data(clip.utf8))]])
        return (fixture, ref)
    }

    /// Every request can hide the panel, as the panel's are: a paste request without `dismiss` is a programming
    /// error, which `testAPasteRequestThatCannotHideThePanelOnlyCopies` covers.
    private func request(_ ref: ContentRef, _ session: PasteSession, delivery: PasteDelivery = .paste,
                         dismiss: @escaping @MainActor () -> Void = {},
                         returnIsDown: (@MainActor () -> Bool)? = nil) -> PasteRequest {
        PasteRequest(ref: ref, queryGeneration: session.queryGeneration, mode: .original, session: session,
                     delivery: delivery, dismiss: dismiss, returnIsDown: returnIsDown)
    }
}

/// What the panel and the system saw during one paste.
@MainActor
private final class PasteLog {
    var dismissals = 0
    /// What the panel answers when the paste asks whether Return or keypad Enter is down.
    var returnIsDown = false
    var boardAtDismiss: String?
    var boardAtSend: String?
    var dismissalsAtSend: Int?
    var queuedJobRan = false
    var queuedJobRanAtSend: Bool?
    var programmingErrors: [String] = []
}
