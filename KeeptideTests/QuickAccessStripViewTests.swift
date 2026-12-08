import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest
@testable import Keeptide

@MainActor
final class QuickAccessStripViewTests: XCTestCase {
    /// A band 1360 pt wide with frames 164 pt wide and 176 pt apart, docked 24 pt in from its ends: the geometry the
    /// numbers below were worked out for. It is no card size's own.
    private var metrics: StripMetrics {
        StripMetrics(cardSize: .medium, bandWidth: 1360, frameSize: CGSize(width: 164, height: 109), gap: 12,
                     cornerRadius: 12, dockInset: 24, headerHeight: 56, footerHeight: 30, iconSize: 40, toolbarGap: 20,
                     bottomPadding: 22)
    }
    private var centre: CGFloat { metrics.bandWidth / 2 }
    /// The middle of the frame resting at the left dock.
    private var dock: CGFloat { metrics.dockInset + metrics.frameSize.width / 2 }

    /// Medium cards as an earlier design sized them, on a screen 1440 pt wide, with the selected card enlarged by 1.12:
    /// a band 1376 wide, frames 228 by 250 and 242 apart, their neighbours 18 aside, and 15 pt of room above and below
    /// for the enlarged card. The numbers below were worked out for it. The strip lays every size out the same way;
    /// `StripLayoutTests` holds the sizes themselves.
    private var focused: StripMetrics {
        StripMetrics(cardSize: .medium, bandWidth: 1376, frameSize: CGSize(width: 228, height: 250), gap: 14,
                     cornerRadius: 20, dockInset: 20, headerHeight: 56, footerHeight: 30, iconSize: 40, toolbarGap: 35,
                     bottomPadding: 37, selectedScale: 1.12, neighbourPush: 18, fadesEnds: true)
    }

    func testADockedEndIsHardWhileTheFarEndFades() {
        let strip = makeStrip(focused), rows = makeRows(20)
        for (index, expected) in [(0, StripEdgeFades(leading: 0, trailing: 1)),
                                  (10, StripEdgeFades(leading: 1, trailing: 1)),
                                  (19, StripEdgeFades(leading: 1, trailing: 0))] {
            strip.show(rows, selection: rows[index].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            XCTAssertEqual(strip.edgeFades, expected)
            if index == 10 {
                let loaded = drawings(in: strip).compactMap { title(of: $0) }
                XCTAssertFalse(loaded.contains("Row 0"))
                XCTAssertFalse(loaded.contains("Row 19"))
            }
        }
        let wing = makeWing(frequent: 3, recent: 20)
        for (index, leading) in [(3, CGFloat(1)), (0, CGFloat(0))] {
            strip.show(wing, selection: wing[index].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            XCTAssertEqual(strip.edgeFades, StripEdgeFades(leading: leading, trailing: 1))
        }
        strip.show(rows, selection: rows[19].id, details: [:], metrics: focused, applicationNames: ApplicationNames(),
                   oldestIsLoaded: false)
        XCTAssertEqual(strip.edgeFades, StripEdgeFades(leading: 1, trailing: 0))
    }

    func testAShortFilteredListHasHardEnds() {
        let strip = makeStrip(focused)
        for count in [0, 3, 5, 6] {
            let rows = makeRows(count)
            strip.show(rows, selection: rows.first?.id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            XCTAssertEqual(strip.edgeFades, StripEdgeFades(leading: 0, trailing: count == 6 ? 1 : 0))
            XCTAssertEqual(strip.layer?.mask == nil, count < 6)
        }
    }

    func testTheFadeFollowsTheFilmWhileItSlides() async throws {
        let rows = makeRows(20), frozen = makeStrip(focused)
        frozen.show(rows, selection: rows[4].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        try freeze(frozen)
        frozen.show(rows, selection: rows[1].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        CATransaction.flush()
        frozen.updateEdgeFades()
        XCTAssertEqual(frozen.edgeFades.leading, 1)
        XCTAssertTrue(frozen.isFollowingMotion)
        // Let the shown window/link register its first frames before timing the intermediate update.
        try await Task.sleep(for: .milliseconds(40))
        // Move the frozen render clock into the fade ramp. Only a display-link frame may now update the mask.
        frozen.superview?.layer?.timeOffset = 0.195
        CATransaction.flush()
        let expected = min(1, max(0, -(try drawnRect(of: "Row 0", in: frozen)).minX / StripLayout.fadeRamp))
        XCTAssertGreaterThan(expected, 0)
        XCTAssertLessThan(expected, 1)
        let deadline = Date().addingTimeInterval(0.2)
        while abs(frozen.edgeFades.leading - expected) >= 0.001 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(frozen.edgeFades.leading, expected, accuracy: 0.001,
                       "A display-link frame must update the mask before the settle deadline")
        frozen.removeFromSuperview()
        XCTAssertFalse(frozen.isFollowingMotion)

        let strip = makeStrip(focused)
        strip.show(rows, selection: rows[4].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        strip.window?.orderFront(nil)
        CATransaction.flush()
        strip.show(rows, selection: rows[1].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertTrue(strip.isFollowingMotion)
        try await waitUntil { strip.edgeFades.leading == 0 && !strip.isFollowingMotion }
    }

    func testTheFadeFollowsTheFingersWithoutStartingALink() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        strip.haptics = RecordingHaptics()
        strip.show(rows, selection: rows[2].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertEqual(strip.edgeFades.leading, 0)
        strip.scrollWheel(with: try swipe(dx: -12, phase: .began, at: 1))
        let expected = -(try drawnRect(of: "Row 0", in: strip)).minX / StripLayout.fadeRamp
        XCTAssertGreaterThan(expected, 0)
        XCTAssertLessThan(expected, 1)
        XCTAssertEqual(strip.edgeFades.leading, expected, accuracy: 0.001)
        XCTAssertFalse(strip.isFollowingMotion)
    }

    func testTheMotionFollowerStopsEvenWhenItsWindowIsHidden() async throws {
        for hidesView in [false, true] {
            let rows = makeRows(20), strip = makeStrip(focused)
            strip.show(rows, selection: rows[4].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            strip.window?.orderFront(nil)
            CATransaction.flush()
            strip.show(rows, selection: rows[1].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            XCTAssertTrue(strip.isFollowingMotion)
            if hidesView { strip.isHidden = true } else { strip.window?.orderOut(nil) }
            let deadline = Date().addingTimeInterval(2)
            while strip.isFollowingMotion && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(strip.isFollowingMotion, "The link must release even when AppKit suspends callbacks")
            XCTAssertEqual(strip.edgeFades.leading, 0)
        }
    }

    func testTheMotionFollowerStopsWhenTheStripIsOutsideTheWindow() async throws {
        let rows = makeRows(20), strip = makeStrip(focused)
        strip.show(rows, selection: rows[4].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        strip.window?.orderFront(nil)
        CATransaction.flush()
        strip.show(rows, selection: rows[1].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertTrue(strip.isFollowingMotion)
        strip.setFrameOrigin(NSPoint(x: 10000, y: 10000))
        try await waitUntil { !strip.isFollowingMotion }
    }

    func testTheEndsDoNotFadeWhenTurnedOff() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        strip.show(rows, selection: rows[4].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        try freeze(strip)
        strip.show(rows, selection: rows[10].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertTrue(strip.isFollowingMotion)
        var disabled = focused
        disabled.fadesEnds = false
        strip.show(rows, selection: rows[10].id, details: [:], metrics: disabled, applicationNames: ApplicationNames())
        XCTAssertEqual(strip.edgeFades, StripEdgeFades())
        XCTAssertNil(strip.layer?.mask)
        XCTAssertFalse(strip.isFollowingMotion)
    }

    func testTheMaskReachesWellPastTheCardsAboveAndBelow() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        strip.show(rows, selection: rows[10].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        strip.setFrameSize(NSSize(width: focused.bandWidth + 64, height: strip.bounds.height + 10))
        let mask = try XCTUnwrap(strip.layer?.mask as? CAGradientLayer)
        XCTAssertEqual(mask.frame, strip.bounds.insetBy(dx: 0, dy: -strip.bounds.height))
        XCTAssertEqual(mask.startPoint, NSPoint(x: 0, y: 0.5))
        XCTAssertEqual(mask.endPoint, NSPoint(x: 1, y: 0.5))
        let rects = drawings(in: strip).compactMap { $0.superview }.map { drawnRect(of: $0, in: strip) }
            + [drawnRect(of: try ringView(in: strip), in: strip)]
        for rect in rects {
            XCTAssertLessThanOrEqual(mask.frame.minY, rect.minY - 24)
            XCTAssertGreaterThanOrEqual(mask.frame.maxY, rect.maxY + 24)
        }
        let stops = try XCTUnwrap(StripLayout.fadeStops(focused, fades: strip.edgeFades))
        let colors = try XCTUnwrap(mask.colors as? [CGColor]), locations = try XCTUnwrap(mask.locations)
        XCTAssertEqual(colors.count, 14)
        XCTAssertEqual(locations.count, 14)
        for ((stop, color), location) in zip(zip(stops, colors), locations) {
            XCTAssertEqual(color.alpha, stop.opacity, accuracy: 0.0001)
            XCTAssertEqual(location.doubleValue, Double((32 + stop.x) / strip.bounds.width), accuracy: 0.0001)
        }
        XCTAssertNil(strip.sectionLabels.layer?.mask)
        XCTAssertNil(strip.superview?.layer?.mask)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertNotNil(strip.layer?.mask, "Reduce Transparency must not remove the content mask")
    }

    func testReduceMotionUpdatesTheFadeWithoutWaitingForPresentation() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        strip.reducesMotion = { true }
        strip.show(rows, selection: rows[4].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        try freeze(strip)
        strip.show(rows, selection: rows[1].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertEqual(strip.edgeFades, StripEdgeFades(leading: 0, trailing: 1))
        strip.show(rows, selection: rows[18].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        strip.show(rows, selection: rows[19].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertEqual(strip.edgeFades, StripEdgeFades(leading: 1, trailing: 0))
        XCTAssertFalse(strip.isFollowingMotion)
        XCTAssertTrue(motionLayers(in: strip).allSatisfy { $0.animationKeys()?.isEmpty != false })
    }

    // These exercise model-first additive retargeting: replacing a spring, sampling presentation for its offset,
    // or dropping either the push or scale compensation makes a previously drawn frame jump.
    func testEverythingTheStripMovesSharesOneSpring() throws {
        let strip = makeStrip(focused), rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        strip.window?.orderFront(nil)
        CATransaction.flush()
        for index in [4, 2] {
            strip.show(rows, selection: rows[index].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        }
        let layers = motionLayers(in: strip)
        XCTAssertGreaterThan(layers.filter { $0.animationKeys()?.isEmpty == false }.count, 6)
        for layer in layers {
            for key in layer.animationKeys() ?? [] {
                let spring = try XCTUnwrap(layer.animation(forKey: key) as? CASpringAnimation, key)
                XCTAssertEqual(spring.mass, 1)
                XCTAssertEqual(spring.stiffness, 322.27, accuracy: 0.01)
                XCTAssertEqual(spring.damping, 30.88, accuracy: 0.01)
                XCTAssertEqual(spring.initialVelocity, 0)
                XCTAssertTrue(spring.isAdditive)
                XCTAssertEqual(spring.duration, spring.settlingDuration, accuracy: 0.001)
                if spring.keyPath == "transform" {
                    XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(spring.toValue as? NSValue).caTransform3DValue))
                }
            }
        }
    }

    func testAClickSlidesTheRingFromWhereItWasDrawn() throws {
        for (start, end) in [(0, 2), (10, 12)] {
            let strip = makeStrip(focused), rows = makeRows(40)
            strip.show(rows, selection: rows[start].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            try freeze(strip)
            let oldCard = try drawnRect(of: "Row \(start)", in: strip)
            let nextCard = try drawnRect(of: "Row \(end)", in: strip)
            let ring = try ringView(in: strip), oldRing = drawnRect(of: ring, in: strip)
            strip.onSelect = { [unowned strip, focused = self.focused] id in
                strip.show(rows, selection: id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            }
            strip.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: nextCard.midX, y: nextCard.midY), in: strip))
            CATransaction.flush()
            assertRect(drawnRect(of: ring, in: strip), equals: oldRing)
            assertRect(try drawnRect(of: "Row \(start)", in: strip), equals: oldCard)
            assertRect(try drawnRect(of: "Row \(end)", in: strip), equals: nextCard)
            XCTAssertEqual(ring.frame.midX, start == 0 ? 636 : 688, accuracy: 0.5)
            if start == 10 { XCTAssertEqual(try filmOffset(of: strip), 484, accuracy: 0.5) }
        }
    }

    func testRapidStepsRetargetFromWhereTheStripIsDrawn() throws {
        for sequence in [[21, 22, 23], [21, 20]] {
            let strip = makeStrip(focused), rows = makeRows(40)
            strip.show(rows, selection: rows[20].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            try freeze(strip)
            let clock = try XCTUnwrap(strip.superview?.layer)
            let ring = try ringView(in: strip)
            var lastDrawn = try drawnRect(of: "Row 20", in: strip)
            for (step, index) in sequence.enumerated() {
                clock.timeOffset += 0.03
                CATransaction.flush()
                let before = try (18...23).map { try drawnRect(of: "Row \($0)", in: strip) }
                let ringBefore = drawnRect(of: ring, in: strip)
                let carried = try drawnRect(of: "Row 20", in: strip)
                if step > 0 {
                    XCTAssertGreaterThan(abs(carried.midX - lastDrawn.midX), 0.5, "The frozen clock must actually advance the spring")
                    XCTAssertLessThan(abs(carried.midX - lastDrawn.midX), 242, "A 30 ms step must remain bounded")
                }
                strip.show(rows, selection: rows[index].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
                CATransaction.flush()
                for (row, rect) in zip(18...23, before) { assertRect(try drawnRect(of: "Row \(row)", in: strip), equals: rect) }
                assertRect(drawnRect(of: ring, in: strip), equals: ringBefore)
                XCTAssertEqual(ringBefore.midX, 688, accuracy: 0.5)
                XCTAssertGreaterThan(try filmOffset(of: strip), -242)
                XCTAssertLessThan(try filmOffset(of: strip), 726)
                lastDrawn = try drawnRect(of: "Row 20", in: strip)
            }
        }
    }

    func testLeavingTheEnlargedDividerSlotKeepsFramesAndIconsStill() throws {
        for (index, fingers) in [(3, false), (2, false), (3, true), (2, true)] {
            let strip = makeStrip(focused), rows = makeWing(frequent: 3, recent: 20)
            strip.haptics = RecordingHaptics()
            strip.show(rows, selection: nil, details: [:], metrics: focused, applicationNames: ApplicationNames())
            try freeze(strip)
            let titles = drawings(in: strip).compactMap { title(of: $0) }
            let before = try titles.map { try drawnRect(of: $0, in: strip) }
            let line = try drawnDividerMidX(in: strip)
            let labels = try strip.sectionLabels.subviews.map { try drawnMinX(of: $0) }
            if fingers {
                strip.onCommand = { [unowned strip, focused = self.focused] _ in
                    strip.show(rows, selection: rows[index].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
                }
                strip.scrollWheel(with: try swipe(dx: index == 3 ? -30 : 30, phase: .began, at: 1))
            } else {
                strip.show(rows, selection: rows[index].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            }
            CATransaction.flush()
            for (title, rect) in zip(titles, before) { assertRect(try drawnRect(of: title, in: strip), equals: rect) }
            XCTAssertEqual(try drawnDividerMidX(in: strip), line, accuracy: 0.5)
            for (label, x) in zip(strip.sectionLabels.subviews, labels) { XCTAssertEqual(try drawnMinX(of: label), x, accuracy: 0.5) }
            let ring = drawnRect(of: try ringView(in: strip), in: strip)
            let selected = try drawnRect(of: index == 3 ? "Row 0" : "Freq 2", in: strip)
            XCTAssertEqual(ring.midX, selected.midX, accuracy: 0.5)
            XCTAssertEqual(ring.width, 240, accuracy: 0.5)
            XCTAssertEqual(ring.height, 262, accuracy: 0.5)
        }
    }

    func testLayerUpdatePreservesAnInFlightScaleSpring() throws {
        let strip = makeStrip(focused), rows = makeRows(40)
        strip.show(rows, selection: rows[20].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        try freeze(strip)
        strip.show(rows, selection: rows[21].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        CATransaction.flush()
        strip.superview?.layer?.timeOffset += 0.03
        CATransaction.flush()
        let host = try XCTUnwrap(drawings(in: strip).first { title(of: $0) == "Row 21" }?.superview)
        let layer = try XCTUnwrap(host.layer)
        let key = try XCTUnwrap(layer.animationKeys()?.first { (layer.animation(forKey: $0) as? CASpringAnimation)?.keyPath == "transform" })
        let animation = try XCTUnwrap(layer.animation(forKey: key))
        let before = drawnRect(of: host, in: strip)
        // Reproduce AppKit's model synchronization immediately before its updateLayer callback.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        host.updateLayer()
        CATransaction.commit()
        CATransaction.flush()
        XCTAssertEqual(layer.transform.m11, 1.12, accuracy: 0.0001)
        XCTAssertEqual(layer.animation(forKey: key)?.beginTime, animation.beginTime)
        XCTAssertEqual(layer.animation(forKey: key)?.duration, animation.duration)
        assertRect(drawnRect(of: host, in: strip), equals: before)
    }

    func testReduceMotionClearsAlreadyRunningCardAndRingSprings() throws {
        let strip = makeStrip(focused), rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        try freeze(strip)
        strip.show(rows, selection: rows[2].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        CATransaction.flush()
        XCTAssertTrue(motionLayers(in: strip).contains { $0.animationKeys()?.isEmpty == false })
        // An icon kept visible during a sweep must also settle immediately when motion is disabled.
        strip.show(rows, selection: rows[8].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        let frequent = try sectionLabel("QuickAccessFrequentLabel", of: strip)
        XCTAssertFalse(frequent.isHidden)
        strip.reducesMotion = { true }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        CATransaction.flush()
        for layer in motionLayers(in: strip) { XCTAssertEqual(layer.animationKeys() ?? [], []) }
        XCTAssertTrue(frequent.isHidden)
        XCTAssertEqual(try drawnRect(of: "Row 5", in: strip).width, 255.36, accuracy: 0.5)
        let ring = try ringView(in: strip)
        assertRect(drawnRect(of: ring, in: strip), equals: strip.convert(ring.frame, from: ring.superview))
    }

    func testAStepUnderTheFingersAtTheDockNeverJumps() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        strip.haptics = RecordingHaptics()
        var selected = 0
        strip.onCommand = { [unowned strip, focused = self.focused] command in
            guard case .move(let step) = command else { return }
            selected += step
            strip.show(rows, selection: rows[selected].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        }
        strip.show(rows, selection: rows[0].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        try freeze(strip)
        var previous: CGFloat = 20
        for event in 1...18 {
            strip.scrollWheel(with: try swipe(dx: -5, phase: event == 1 ? .began : .changed, at: 1 + Double(event) / 20))
            CATransaction.flush()
            let x = try drawnRect(of: "Row 0", in: strip).minX
            XCTAssertLessThanOrEqual(x, previous + 0.5)
            XCTAssertLessThanOrEqual(previous - x, 242 / 6 + 1)
            // At event 14 the fractional position passes the end of the dock, before the next whole selection.
            if event <= 13 { XCTAssertEqual(x, 20, accuracy: 0.5) }
            previous = x
        }
        XCTAssertEqual(selected, 3)
    }

    func testAFrameThatShowsAnotherRowLeavesItsSpringsBehind() throws {
        let strip = makeStrip(focused), rows = makeRows(40)
        strip.show(rows, selection: rows[20].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        try freeze(strip)
        strip.show(rows, selection: rows[21].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        CATransaction.flush()
        for title in ["Row 20", "Row 21"] {
            let host = try XCTUnwrap(drawings(in: strip).first { self.title(of: $0) == title }?.superview?.layer)
            let paths = Set((host.animationKeys() ?? []).compactMap { (host.animation(forKey: $0) as? CAPropertyAnimation)?.keyPath })
            XCTAssertTrue(paths.contains("position.x"))
            XCTAssertTrue(paths.contains("transform"))
        }
        // A new query reuses the same hosts for entirely different rows while their old springs are still running.
        let oldHosts = Set(drawings(in: strip).compactMap { $0.superview }.map(ObjectIdentifier.init))
        let replacement = makeRows(40, from: 100)
        strip.show(replacement, selection: replacement[20].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        CATransaction.flush()
        let hosts = drawings(in: strip).compactMap { $0.superview }
        XCTAssertTrue(hosts.contains { oldHosts.contains(ObjectIdentifier($0)) })
        for host in hosts { XCTAssertEqual(host.layer?.animationKeys() ?? [], []) }
    }

    func testTheCardsAndRingReachTheirModelAfterTheSpringSettles() async throws {
        let strip = makeStrip(focused), rows = makeRows(40)
        strip.show(rows, selection: rows[10].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        strip.window?.orderFront(nil)
        CATransaction.flush()
        strip.show(rows, selection: rows[12].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        try await waitUntil { self.motionLayers(in: strip).allSatisfy { $0.animationKeys()?.isEmpty != false } }
        CATransaction.flush()
        let ring = drawnRect(of: try ringView(in: strip), in: strip)
        XCTAssertEqual(ring.midX, 688, accuracy: 0.5)
        try assertBackingAlignedRing(ringView(in: strip), in: strip,
                                    theoreticalFrame: NSRect(x: 554.32, y: 2, width: 267.36, height: 292))
        XCTAssertEqual(try drawnRect(of: "Row 12", in: strip).width, 255.36, accuracy: 0.5)
        XCTAssertEqual(try drawnRect(of: "Row 10", in: strip).width, 228, accuracy: 0.5)
        XCTAssertEqual(try drawnRect(of: "Row 10", in: strip).minX, 72, accuracy: 0.5)
    }

    func testASelectionUnderPushedFingersKeepsTheRingWhereItWasDrawn() throws {
        let strip = makeStrip(focused), rows = makeRows(40)
        strip.show(rows, selection: rows[10].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        strip.haptics = RecordingHaptics()
        strip.scrollWheel(with: try swipe(dx: -12, phase: .began, at: 1))
        try freeze(strip)
        let ring = try ringView(in: strip), before = drawnRect(of: ring, in: strip)
        strip.show(rows, selection: rows[12].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        CATransaction.flush()
        assertRect(drawnRect(of: ring, in: strip), equals: before)
    }

    func testAFingerStepDoesNotJumpTheRingBackToTheMiddle() throws {
        let strip = makeStrip(focused), rows = makeRows(40)
        strip.haptics = RecordingHaptics()
        strip.show(rows, selection: rows[20].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        strip.onCommand = { [unowned strip, focused = self.focused] _ in
            strip.show(rows, selection: rows[21].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        }
        try freeze(strip)
        for event in 1...5 {
            strip.scrollWheel(with: try swipe(dx: -5, phase: event == 1 ? .began : .changed, at: 1 + Double(event) / 20))
        }
        CATransaction.flush()
        let ring = try ringView(in: strip), before = drawnRect(of: ring, in: strip)
        strip.scrollWheel(with: try swipe(dx: -5, phase: .changed, at: 1.3))
        CATransaction.flush()
        assertRect(drawnRect(of: ring, in: strip), equals: before)
    }

    private func freeze(_ strip: QuickAccessStripView) throws {
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        strip.window?.orderFront(nil)
        CATransaction.flush()
        content.layer?.speed = 0
    }

    private func motionLayers(in strip: QuickAccessStripView) -> [CALayer] {
        ([strip.subviews.first].compactMap { $0 } + (strip.subviews.first?.subviews ?? []) + strip.sectionLabels.subviews)
            .compactMap(\.layer)
    }

    private func filmOffset(of strip: QuickAccessStripView) throws -> CGFloat {
        let layer = try XCTUnwrap(strip.subviews.first?.layer)
        return (layer.presentation()?.position.x ?? layer.position.x) - layer.position.x
    }

    private func assertRect(_ actual: NSRect, equals expected: NSRect, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: 0.5, file: file, line: line)
    }

    func testTheSelectedCardIsEnlargedAndItsNeighboursStepAside() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        strip.show(rows, selection: rows[5].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        let drawn = try drawnRect(of: "Row 5", in: strip)
        XCTAssertEqual(drawn.midX, 688, accuracy: 0.5)
        XCTAssertEqual(drawn.width, 255.36, accuracy: 0.5)
        XCTAssertEqual(drawn.height, 280, accuracy: 0.5)
        XCTAssertEqual(try rect(titled: "Row 4", in: strip).maxX, 542, accuracy: 0.5)
        XCTAssertEqual(try rect(titled: "Row 3", in: strip).maxX, 300, accuracy: 0.5)
        XCTAssertEqual(try rect(titled: "Row 6", in: strip).minX, 834, accuracy: 0.5)
        for title in ["Row 3", "Row 4", "Row 6"] { XCTAssertEqual(try drawnRect(of: title, in: strip).size, focused.frameSize) }
        let ring = try ringView(in: strip), ringRect = drawnRect(of: ring, in: strip)
        XCTAssertEqual(ringRect.midX, 688, accuracy: 0.5)
        XCTAssertEqual(ringRect.midY, drawn.midY, accuracy: 0.5)
        try assertBackingAlignedRing(ring, in: strip,
                                    theoreticalFrame: NSRect(x: 554.32, y: 2, width: 267.36, height: 292))
        XCTAssertEqual(ring.layer?.borderWidth, 3)
        XCTAssertEqual(try XCTUnwrap(ring.layer).cornerRadius, 28.4, accuracy: 0.01)
        XCTAssertEqual(ring.layer?.cornerCurve, .continuous)
        strip.setFrameSize(strip.frame.size)
        XCTAssertEqual(try drawnRect(of: "Row 5", in: strip).width, 255.36, accuracy: 0.5)
        let host = try XCTUnwrap(drawings(in: strip).first { $0.rootView.isSelected }?.superview)
        let screen = try XCTUnwrap(strip.window).convertToScreen(strip.convert(drawn, to: nil))
        XCTAssertEqual(host.accessibilityFrame(), screen)
    }

    func testTheEnlargedEndCardRestsAtTheDock() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        for index in [0, 1, 2, 19] {
            strip.show(rows, selection: rows[index].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            if index == 19 { XCTAssertEqual(try drawnRect(of: "Row 19", in: strip).maxX, 1356, accuracy: 0.5) }
            else { XCTAssertEqual(try drawnRect(of: "Row 0", in: strip).minX, 20, accuracy: 0.5) }
            if index == 0 { XCTAssertEqual(drawnRect(of: try ringView(in: strip), in: strip).minX, 14, accuracy: 0.5) }
        }
    }

    func testFingerCarriedPlacementKeepsTheActualSelectedEndOverhang() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        strip.haptics = RecordingHaptics()
        strip.show(rows, selection: rows[1].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        // A third of a step back has floor(position) == 0, but Row 1 is still selected.
        strip.scrollWheel(with: try swipe(dx: 10, phase: .began, at: 1))
        XCTAssertEqual(try drawnRect(of: "Row 0", in: strip).minX, 20, accuracy: 0.5)
        XCTAssertEqual(try drawnRect(of: "Row 1", in: strip).width, 255.36, accuracy: 0.5)
    }

    func testTheRingNeverTouchesANeighbour() throws {
        for size in CardSize.allCases {
            for scale in [1.0, 1.01, 1.07, 1.12, 1.24, 1.25] {
                let m = StripLayout.metrics(for: size, visibleWidth: 1440, style: StripStyle(selectedScale: scale))
                let strip = makeStrip(m), rows = makeRows(20)
                for contrast in [false, true] {
                    strip.increasesContrast = { contrast }
                    for index in [0, 1, 10] {
                        strip.show(rows, selection: rows[index].id, details: [:], metrics: m, applicationNames: ApplicationNames())
                        let ring = drawnRect(of: try ringView(in: strip), in: strip)
                        let pixels = strip.convertToBacking(ring)
                        for edge in [pixels.minX, pixels.maxX, pixels.minY, pixels.maxY] {
                            XCTAssertEqual(edge, edge.rounded(), accuracy: 1e-9)
                        }
                        let clearance: CGFloat = contrast ? 1 : 2
                        if index > 0 { XCTAssertGreaterThanOrEqual(ring.minX - (try drawnRect(of: "Row \(index - 1)", in: strip)).maxX, clearance - 1e-9) }
                        XCTAssertGreaterThanOrEqual((try drawnRect(of: "Row \(index + 1)", in: strip)).minX - ring.maxX, clearance - 1e-9)
                    }
                }
            }
        }
    }

    func testTheRingIsTheStripsOwnAndTakesNoClicks() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        for index in [0, 10] {
            strip.show(rows, selection: rows[index].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
            let ring = try ringView(in: strip)
            XCTAssertTrue(ring.superview === strip.subviews.first)
            XCTAssertTrue(ring.superview?.subviews.last === ring)
            XCTAssertNil(ring.hitTest(NSPoint(x: ring.frame.midX, y: ring.frame.midY)))
            XCTAssertFalse(ring.isAccessibilityElement())
            XCTAssertFalse((strip.accessibilityChildren() as? [NSView] ?? []).contains { $0 === ring })
        }
        strip.increasesContrast = { true }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        let ring = try ringView(in: strip)
        XCTAssertEqual(ring.layer?.borderWidth, 4)
        try assertBackingAlignedRing(ring, in: strip,
                                    theoreticalFrame: NSRect(x: 553.32, y: 1, width: 269.36, height: 294))
        XCTAssertEqual(try XCTUnwrap(ring.layer).cornerRadius, 29.4, accuracy: 0.01)
        strip.increasesContrast = { false }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        XCTAssertEqual(ring.layer?.borderWidth, 3)
        strip.show(rows, selection: nil, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertTrue(ring.isHidden)
        strip.show([], selection: nil, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertTrue(ring.isHidden)
    }

    func testTheEnlargedCardTakesClicksOnItsWholeDrawnFace() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        strip.show(rows, selection: rows[5].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        var selected: QuickAccessRow.ID?
        strip.onSelect = { selected = $0 }
        let card = try rect(titled: "Row 5", in: strip)
        strip.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: card.minX - 5, y: card.midY), in: strip))
        XCTAssertEqual(selected, rows[5].id)
        selected = nil
        strip.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 550, y: card.midY), in: strip))
        XCTAssertNil(selected)
    }

    func testTheMenuAnchorsBesideTheEnlargedCard() throws {
        let strip = makeStrip(focused), rows = makeRows(20)
        strip.show(rows, selection: rows[5].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertEqual(strip.selectionAnchorFrame, try drawnRect(of: "Row 5", in: strip))
        strip.show(rows, selection: nil, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertEqual(strip.selectionAnchorFrame?.size, focused.frameSize)
        XCTAssertEqual(try XCTUnwrap(strip.selectionAnchorFrame).minX, 20, accuracy: 0.5)
    }

    func testTheDividerStepsAsideWithTheCardsOfItsSide() throws {
        let strip = makeStrip(focused), rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertEqual(try dividerRect(in: strip).midX, 511, accuracy: 0.5)
        XCTAssertEqual(try rect(titled: "Freq 2", in: strip).maxX, 466, accuracy: 0.5)
        XCTAssertEqual(try sectionLabel("QuickAccessFrequentLabel", of: strip).frame.maxX, 503, accuracy: 0.5)
        XCTAssertEqual(try sectionLabel("QuickAccessRecentLabel", of: strip).frame.minX, 519, accuracy: 0.5)
        strip.show(rows, selection: rows[2].id, details: [:], metrics: focused, applicationNames: ApplicationNames())
        XCTAssertEqual(try dividerRect(in: strip).midX, 813, accuracy: 0.5)
    }

    func testTheFocusedRingKeepsItsUnroundedLayoutGeometry() {
        let card = NSRect(x: 574, y: 23, width: 228, height: 250)
        XCTAssertEqual(StripLayout.scaled(card, by: 1.12).width, 255.36, accuracy: 1e-9)
        for (reach, width, height) in [(CGFloat(6), CGFloat(267.36), CGFloat(292)), (7, 269.36, 294)] {
            let ring = StripLayout.ringFrame(around: card, scale: 1.12, reach: reach)
            XCTAssertEqual(ring.midX, 688, accuracy: 1e-9)
            XCTAssertEqual(ring.midY, 148, accuracy: 1e-9)
            XCTAssertEqual(ring.width, width, accuracy: 1e-9)
            XCTAssertEqual(ring.height, height, accuracy: 1e-9)
        }
    }

    /// The hand-calculated film-local rectangle is snapped one backing edge at a time, not by rounding its size.
    /// Compare the actual drawn rectangle in the same coordinates, so both 1x and 2x windows keep sharp edges.
    private func assertBackingAlignedRing(_ ring: NSView, in strip: NSView, theoreticalFrame: NSRect,
                                         file: StaticString = #filePath, line: UInt = #line) throws {
        let film = try XCTUnwrap(ring.superview, file: file, line: line)
        let theoretical = strip.convertToBacking(strip.convert(theoreticalFrame, from: film))
        let aligned = NSRect(x: theoretical.minX.rounded(), y: theoretical.minY.rounded(),
                             width: theoretical.maxX.rounded() - theoretical.minX.rounded(),
                             height: theoretical.maxY.rounded() - theoretical.minY.rounded())
        let expected = strip.convertFromBacking(aligned)
        let actual = drawnRect(of: ring, in: strip)
        let pixels = strip.convertToBacking(actual)
        for (actualEdge, expectedEdge) in zip([actual.minX, actual.minY, actual.maxX, actual.maxY],
                                              [expected.minX, expected.minY, expected.maxX, expected.maxY]) {
            XCTAssertEqual(actualEdge, expectedEdge, accuracy: 1e-9, file: file, line: line)
        }
        for (actualEdge, theoreticalEdge) in zip([pixels.minX, pixels.minY, pixels.maxX, pixels.maxY],
                                                 [theoretical.minX, theoretical.minY, theoretical.maxX, theoretical.maxY]) {
            XCTAssertEqual(actualEdge, actualEdge.rounded(), accuracy: 1e-9, file: file, line: line)
            XCTAssertLessThanOrEqual(abs(actualEdge - theoreticalEdge), 0.5 + 1e-9, file: file, line: line)
        }
    }

    private func ringView(in strip: NSView) throws -> NSView {
        try XCTUnwrap(strip.subviews.first?.subviews.first { $0.accessibilityIdentifier() == "QuickAccessSelectionRing" })
    }

    private func drawnRect(of title: String, in strip: NSView) throws -> NSRect {
        let host = try XCTUnwrap(drawings(in: strip).first { self.title(of: $0) == title }?.superview)
        return drawnRect(of: host, in: strip)
    }

    private func drawnRect(of view: NSView, in strip: NSView) -> NSRect {
        guard let layer = view.layer, let film = view.superview else { return .zero }
        let shift = (film.layer?.presentation()?.position.x ?? film.layer?.position.x ?? 0) - (film.layer?.position.x ?? 0)
        return strip.convert((layer.presentation() ?? layer).frame.offsetBy(dx: shift, dy: 0), from: film)
    }

    func testSelectedFrameIsCentredInTheBand() throws {
        let strip = makeStrip()
        let rows = makeRows(20)

        strip.show(rows, selection: rows[5].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        let selected = try XCTUnwrap(drawings(in: strip).first { $0.rootView.isSelected })
        XCTAssertEqual(title(of: selected), "Row 5")
        XCTAssertEqual(drawings(in: strip).filter { $0.rootView.isSelected }.count, 1)
        let frame = rect(of: selected, in: strip)
        XCTAssertEqual(frame.midX, centre, accuracy: 0.5)
        XCTAssertEqual(frame.midY, strip.bounds.midY, accuracy: 0.5)
        XCTAssertEqual(frame.size, metrics.frameSize)
        // Newer clips to the left and older ones to the right, a frame and a gap apart.
        XCTAssertEqual(try midX(of: "Row 4", in: strip), centre - metrics.step, accuracy: 0.5)
        XCTAssertEqual(try midX(of: "Row 6", in: strip), centre + metrics.step, accuracy: 0.5)
        XCTAssertEqual(try midX(of: "Row 9", in: strip), centre + 4 * metrics.step, accuracy: 0.5)

        // A narrow screen keeps the card size, and the frames are drawn for it.
        let narrow = StripLayout.metrics(for: .large, visibleWidth: 1024)
        let narrowStrip = makeStrip(narrow)
        narrowStrip.show(rows, selection: rows[5].id, details: [:], metrics: narrow,
                         applicationNames: ApplicationNames())
        XCTAssertFalse(drawings(in: narrowStrip).isEmpty)
        XCTAssertTrue(drawings(in: narrowStrip).allSatisfy { $0.rootView.metrics == narrow })
        XCTAssertEqual(try midX(of: "Row 5", in: narrowStrip), narrow.bandWidth / 2, accuracy: 0.5)
        XCTAssertEqual(try rect(titled: "Row 5", in: narrowStrip).size, narrow.frameSize)
    }

    func testEveryFrameTakesItsCardSizesCorners() throws {
        let rows = makeRows(20)
        for size in CardSize.allCases {
            let sized = StripLayout.metrics(for: size, visibleWidth: 1440)
            let strip = makeStrip(sized)
            strip.show(rows, selection: rows[5].id, details: [:], metrics: sized, applicationNames: ApplicationNames())

            // Each frame is drawn with the card size's corners, and so is the wash its host lays over it on hover.
            let frames = drawings(in: strip)
            XCTAssertFalse(frames.isEmpty)
            for drawing in frames {
                XCTAssertEqual(drawing.rootView.metrics.cornerRadius, sized.cornerRadius, "\(size)")
                let wash = try XCTUnwrap(drawing.superview?.subviews.first { $0 !== drawing }, "\(size)")
                XCTAssertEqual(wash.layer?.cornerRadius, sized.cornerRadius, "\(size)")
            }
        }
    }

    func testTheFilmRestsAtItsEndsAndTheSelectionWalksAlongIt() throws {
        let strip = makeStrip()
        let rows = makeRows(20)

        // The newest clip rests at the left dock with the older ones to its right. Short of the middle the ring
        // walks along the film, which stays where it is.
        for index in 0...3 {
            strip.show(rows, selection: rows[index].id, details: [:], metrics: metrics,
                       applicationNames: ApplicationNames())
            XCTAssertEqual(selectedTitle(in: strip), "Row \(index)")
            XCTAssertEqual(try midX(of: "Row 0", in: strip), dock, accuracy: 0.5)
            XCTAssertEqual(try midX(of: "Row \(index)", in: strip), dock + CGFloat(index) * metrics.step, accuracy: 0.5)
        }
        // One step more would take the ring past the middle, so the film moves instead.
        strip.show(rows, selection: rows[4].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(try midX(of: "Row 4", in: strip), centre, accuracy: 0.5)

        // The oldest clip rests at the right dock once it is known to be the oldest.
        strip.show(rows, selection: rows[19].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(try rect(titled: "Row 19", in: strip).maxX, metrics.bandWidth - metrics.dockInset, accuracy: 0.5)
        // While more may follow, the film keeps the last clip there is in the middle.
        strip.show(rows, selection: rows[19].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   oldestIsLoaded: false)
        XCTAssertEqual(try midX(of: "Row 19", in: strip), centre, accuracy: 0.5)
    }

    func testLostSelectionLeavesTheDockEmpty() throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // The selected clip disappears, and the state selects nothing in its place.
        let remaining = rows.filter { $0.ref != rows[2].ref }
        strip.show(remaining, selection: nil, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        let frames = drawings(in: strip)
        XCTAssertFalse(frames.isEmpty)
        XCTAssertFalse(frames.contains { $0.rootView.isSelected })
        XCTAssertTrue(frames.allSatisfy { rect(of: $0, in: strip).minX > dock + metrics.frameSize.width / 2 },
                      "Nothing covers the dock")
        // Every frame stands to the right of the empty dock, the newest next to it.
        XCTAssertEqual(try midX(of: "Row 0", in: strip), dock + metrics.step, accuracy: 0.5)
        XCTAssertEqual(try midX(of: "Row 1", in: strip), dock + 2 * metrics.step, accuracy: 0.5)
        XCTAssertEqual(try midX(of: "Row 3", in: strip), dock + 3 * metrics.step, accuracy: 0.5)
        XCTAssertEqual(strip.accessibilitySelectedChildren()?.count ?? 0, 0)
    }

    func testOnlyFramesOnScreenAndASpareAtEachEndExist() throws {
        let strip = makeStrip()
        let rows = makeRows(200)
        var reports: [(refs: [ContentRef], lastOnScreen: Int)] = []
        strip.onVisibleRefsChanged = { reports.append(($0, $1)) }

        strip.show(rows, selection: rows[100].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // Nine frames reach into the band, and one more on each side keeps a step from showing a gap.
        XCTAssertLessThanOrEqual(drawings(in: strip).count, 11)
        XCTAssertEqual(Set(drawings(in: strip).compactMap(title(of:))), Set((95...105).map { "Row \($0)" }))
        // Details are asked for only the rows with a frame, the selected clip's first. The last row on
        // screen is the one that decides when to load more.
        let report = try XCTUnwrap(reports.last)
        XCTAssertEqual(Set(report.refs), Set(rows[95...105].map(\.ref)))
        XCTAssertEqual(report.refs.count, 11)
        XCTAssertEqual(report.refs.first, rows[100].ref)
        XCTAssertEqual(report.lastOnScreen, 104)

        // One step later every frame is still in use: the one that left now draws the one that arrived.
        let before = Set(drawings(in: strip).map(ObjectIdentifier.init))
        strip.show(rows, selection: rows[101].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(Set(drawings(in: strip).map(ObjectIdentifier.init)), before)
        XCTAssertEqual(Set(drawings(in: strip).compactMap(title(of:))), Set((96...106).map { "Row \($0)" }))

        // At the newest end the film rests at the dock, with frames on the older side only.
        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(Set(drawings(in: strip).compactMap(title(of:))), Set((0...8).map { "Row \($0)" }))
        XCTAssertEqual(Set(try XCTUnwrap(reports.last).refs), Set(rows[0...8].map(\.ref)))
        XCTAssertEqual(reports.last?.lastOnScreen, 7)

        strip.show(rows, selection: rows[199].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(Set(drawings(in: strip).compactMap(title(of:))), Set((191...199).map { "Row \($0)" }))
        XCTAssertEqual(reports.last?.lastOnScreen, 199)

        // Shown again unchanged, the rows are asked for again while their details are missing, as when
        // the panel opens again over the same clips.
        let asked = reports.count
        strip.show(rows, selection: rows[199].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(reports.count, asked + 1)
        // Once every framed row has its details, an unchanged strip asks for nothing more.
        let details = Dictionary(uniqueKeysWithValues: rows[191...199].map { ($0.ref, ClipDetail()) })
        for _ in 1...2 {
            strip.show(rows, selection: rows[199].id, details: details, metrics: metrics,
                       applicationNames: ApplicationNames())
        }
        XCTAssertEqual(reports.count, asked + 1)
    }

    func testLoadingMoreKeepsTheSelectedFrameCentred() throws {
        let strip = makeStrip()
        let page = makeRows(60)
        // Another page may follow this one, so near its end the film keeps the selected clip in the middle.
        strip.show(page, selection: page[57].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   oldestIsLoaded: false)
        let before = try rect(titled: "Row 57", in: strip)
        let neighbour = try rect(titled: "Row 59", in: strip)
        XCTAssertEqual(before.midX, centre, accuracy: 0.5)

        let pages = page + makeRows(60, from: 60)
        strip.show(pages, selection: page[57].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   oldestIsLoaded: false)

        XCTAssertEqual(try rect(titled: "Row 57", in: strip), before)
        XCTAssertEqual(drawings(in: strip).first { $0.rootView.isSelected }.flatMap(title(of:)), "Row 57")
        XCTAssertEqual(try rect(titled: "Row 59", in: strip), neighbour)
        // The rows that arrived take their places on the older side, as if they had always been there.
        XCTAssertEqual(try midX(of: "Row 60", in: strip), centre + 3 * metrics.step, accuracy: 0.5)
        XCTAssertEqual(try midX(of: "Row 62", in: strip), centre + 5 * metrics.step, accuracy: 0.5)

        // Once no more can follow, the last clip is the oldest, and the film stops with it at the right dock.
        strip.show(pages, selection: pages[118].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        XCTAssertEqual(try rect(titled: "Row 119", in: strip).maxX, metrics.bandWidth - metrics.dockInset,
                       accuracy: 0.5)
    }

    func testClickAsksTheStateAndMovesOnlyWhenItAgrees() throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        var asked: [QuickAccessRow.ID] = []
        strip.onSelect = { asked.append($0) }
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let target = try rect(titled: "Row 4", in: strip)
        let point = NSPoint(x: target.midX, y: target.midY)
        // The click reaches the strip, not the drawing inside the frame.
        XCTAssertTrue(strip.hitTest(strip.convert(point, to: strip.superview)) === strip)
        // Hovering asks for nothing.
        strip.mouseMoved(with: try mouse(.mouseMoved, at: point, in: strip))
        XCTAssertEqual(asked, [])
        XCTAssertEqual(selectedTitle(in: strip), "Row 2")

        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, in: strip))

        XCTAssertEqual(asked, [rows[4].id])
        XCTAssertTrue(strip.window?.firstResponder === strip)
        // Until the state agrees, the ring stays where the state put it, on the third clip from the dock.
        XCTAssertEqual(selectedTitle(in: strip), "Row 2")
        XCTAssertEqual(try midX(of: "Row 2", in: strip), dock + 2 * metrics.step, accuracy: 0.5)
        XCTAssertEqual(try midX(of: "Row 4", in: strip), dock + 4 * metrics.step, accuracy: 0.5)

        // The state refused and shows its own selection again: nothing moves.
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(selectedTitle(in: strip), "Row 2")
        XCTAssertEqual(try midX(of: "Row 2", in: strip), dock + 2 * metrics.step, accuracy: 0.5)

        // The state agreed: the clicked clip lies past the middle, so the film brings it there with the ring.
        strip.show(rows, selection: rows[4].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(selectedTitle(in: strip), "Row 4")
        XCTAssertEqual(try midX(of: "Row 4", in: strip), centre, accuracy: 0.5)

        // A click between two frames asks for nothing.
        let gap = NSPoint(x: centre + (metrics.frameSize.width + metrics.gap) / 2, y: target.midY)
        strip.mouseDown(with: try mouse(.leftMouseDown, at: gap, in: strip))
        XCTAssertEqual(asked, [rows[4].id])
    }

    func testHoverQueueActionIsAQuietTrailingIconAlignedToTheFooter() throws {
        let strip = makeStrip(focused)
        let rows = makeRows(5)
        var enqueued: [QuickAccessRow.ID] = []
        strip.onEnqueue = { enqueued.append($0) }
        strip.show(rows, selection: rows[2].id, details: [:], metrics: focused,
                   applicationNames: ApplicationNames())
        let drawing = try XCTUnwrap(drawings(in: strip).first { title(of: $0) == "Row 2" })
        let host = try XCTUnwrap(drawing.superview)
        let button = try XCTUnwrap(host.subviews.compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "QuickAccessCardAddToQueue"
        })
        XCTAssertTrue(button.isHidden)

        let point = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        strip.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: try XCTUnwrap(strip.window).windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0)))

        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.title, "")
        XCTAssertEqual(button.imagePosition, .imageOnly)
        XCTAssertEqual(button.frame.size, NSSize(width: 28, height: focused.footerHeight))
        XCTAssertEqual(button.frame.maxX, host.bounds.maxX - 4, accuracy: 0.5)
        XCTAssertEqual(button.frame.minY, 0, accuracy: 0.5)
        XCTAssertEqual(button.accessibilityLabel(), WorkflowText.value("Add to Paste Queue", "加入粘贴队列"))
        XCTAssertEqual(button.toolTip, WorkflowText.value("Add to Paste Queue", "加入粘贴队列"))

        button.performClick(nil)
        XCTAssertEqual(enqueued, [rows[2].id])
    }

    func testADoubleClickKeepsTheFirstClicksCardStillAndActsOnceTheButtonIsUp() throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        var asked: [QuickAccessRow.ID] = []
        var activated: [Activation] = []
        var commands: [QuickAccessCommand] = []
        strip.onSelect = {
            asked.append($0)
            strip.show(rows, selection: $0, details: [:], metrics: self.metrics,
                       applicationNames: ApplicationNames())
        }
        strip.onActivate = { activated.append(Activation(row: $0, plainText: $1)) }
        strip.onCommand = { commands.append($0) }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.window?.orderFront(nil)
        CATransaction.flush()

        // A double click on a neighbour. Its first click leaves the card still while the system decides whether this
        // is a double click, so the second press lands on the same visible card.
        let target = try rect(titled: "Row 7", in: strip)
        let point = NSPoint(x: target.midX, y: target.midY)
        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, in: strip))
        XCTAssertEqual(asked, [rows[7].id])
        XCTAssertEqual(try drawnRect(of: "Row 7", in: strip), target)
        // This path deliberately adds no ring spring. AppKit can retain the previous presentation layer until the
        // next display frame, so the synchronous invariant is the new model geometry, not that stale presentation.
        XCTAssertEqual(rect(of: try ringView(in: strip), in: strip).midX, point.x, accuracy: 0.5)
        XCTAssertTrue(strip.hitTest(strip.convert(point, to: strip.superview)) === strip)
        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, clickCount: 2, in: strip))
        // Nothing acts while the button is down: hiding the panel now would leave the release to the app beneath.
        XCTAssertEqual(activated, [])
        XCTAssertEqual(try drawnRect(of: "Row 7", in: strip), target)
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, clickCount: 2, in: strip))

        XCTAssertEqual(asked, [rows[7].id])
        XCTAssertEqual(activated, [Activation(row: rows[7].id, plainText: false)])
        XCTAssertEqual(commands, [])
    }

    func testANewClickDuringTheIntervalKeepsTheOriginalLayoutAndDoubleClicksItsOwnCard() throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        var asked: [QuickAccessRow.ID] = []
        var activated: [Activation] = []
        strip.onSelect = {
            asked.append($0)
            strip.show(rows, selection: $0, details: [:], metrics: self.metrics,
                       applicationNames: ApplicationNames())
        }
        strip.onActivate = { activated.append(Activation(row: $0, plainText: $1)) }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        strip.window?.orderFront(nil)
        CATransaction.flush()
        let first = try rect(titled: "Row 7", in: strip)
        let second = try rect(titled: "Row 8", in: strip)
        let firstPoint = NSPoint(x: first.midX, y: first.midY)
        let secondPoint = NSPoint(x: second.midX, y: second.midY)

        strip.mouseDown(with: try mouse(.leftMouseDown, at: firstPoint, timestamp: 1, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: firstPoint, timestamp: 1, in: strip))
        strip.mouseDown(with: try mouse(.leftMouseDown, at: secondPoint, timestamp: 1.1, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: secondPoint, timestamp: 1.1, in: strip))

        XCTAssertEqual(asked, [rows[7].id, rows[8].id])
        XCTAssertEqual(try drawnRect(of: "Row 7", in: strip), first)
        XCTAssertEqual(try drawnRect(of: "Row 8", in: strip), second)
        strip.mouseDown(with: try mouse(.leftMouseDown, at: secondPoint, clickCount: 2, timestamp: 1.2, in: strip))
        XCTAssertEqual(try drawnRect(of: "Row 8", in: strip), second)
        strip.mouseUp(with: try mouse(.leftMouseUp, at: secondPoint, clickCount: 2, timestamp: 1.2, in: strip))

        XCTAssertEqual(activated, [Activation(row: rows[8].id, plainText: false)])
    }

    func testASingleClickSelectsAndRecentresAfterTheDoubleClickInterval() async throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        var asked: [QuickAccessRow.ID] = []
        var anchorMoves = 0
        strip.onSelectionAnchorMoved = { anchorMoves += 1 }
        strip.onSelect = {
            asked.append($0)
            strip.show(rows, selection: $0, details: [:], metrics: self.metrics,
                       applicationNames: ApplicationNames())
        }
        strip.onActivate = { _, _ in }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.window?.orderFront(nil)
        CATransaction.flush()
        let target = try rect(titled: "Row 7", in: strip)
        let point = NSPoint(x: target.midX, y: target.midY)

        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, in: strip))

        XCTAssertEqual(asked, [rows[7].id])
        XCTAssertEqual(try drawnRect(of: "Row 7", in: strip).midX, point.x, accuracy: 0.5)
        try await Task.sleep(for: .milliseconds(Int(NSEvent.doubleClickInterval * 1_000) + 800))
        XCTAssertEqual(asked, [rows[7].id])
        XCTAssertEqual(try drawnRect(of: "Row 7", in: strip).midX, centre, accuracy: 0.5)
        XCTAssertEqual(anchorMoves, 1, "The panel is told to move the selected card's glow with it")
    }

    func testReducedMotionAlsoHoldsTheFirstClicksCardUntilTheDoubleClickInterval() async throws {
        let strip = makeStrip()
        strip.reducesMotion = { true }
        let rows = makeRows(20)
        var asked: [QuickAccessRow.ID] = []
        strip.onSelect = {
            asked.append($0)
            strip.show(rows, selection: $0, details: [:], metrics: self.metrics,
                       applicationNames: ApplicationNames())
        }
        strip.onActivate = { _, _ in }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        let target = try rect(titled: "Row 7", in: strip)
        let point = NSPoint(x: target.midX, y: target.midY)

        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, in: strip))

        XCTAssertEqual(asked, [rows[7].id])
        XCTAssertEqual(try drawnRect(of: "Row 7", in: strip), target)
        XCTAssertEqual(rect(of: try ringView(in: strip), in: strip).midX, point.x, accuracy: 0.5)
        try await Task.sleep(for: .milliseconds(Int(NSEvent.doubleClickInterval * 1_000) + 100))
        XCTAssertEqual(try drawnRect(of: "Row 7", in: strip).midX, centre, accuracy: 0.5)
    }

    func testAnotherSelectionCancelsThePointerHoldWithoutAStaleTimerPullingItBack() async throws {
        let strip = makeStrip()
        strip.reducesMotion = { true }
        let rows = makeRows(20)
        var asked: [QuickAccessRow.ID] = []
        strip.onSelect = {
            asked.append($0)
            strip.show(rows, selection: $0, details: [:], metrics: self.metrics,
                       applicationNames: ApplicationNames())
        }
        strip.onActivate = { _, _ in }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        let target = try rect(titled: "Row 7", in: strip)
        let point = NSPoint(x: target.midX, y: target.midY)

        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, in: strip))
        strip.show(rows, selection: rows[8].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())

        XCTAssertEqual(asked, [rows[7].id])
        XCTAssertEqual(selectedTitle(in: strip), "Row 8")
        XCTAssertEqual(try drawnRect(of: "Row 8", in: strip).midX, centre, accuracy: 0.5)
        try await Task.sleep(for: .milliseconds(Int(NSEvent.doubleClickInterval * 1_000) + 100))
        XCTAssertEqual(selectedTitle(in: strip), "Row 8")
        XCTAssertEqual(try drawnRect(of: "Row 8", in: strip).midX, centre, accuracy: 0.5)
    }

    func testClosingTheStripCancelsAPendingSingleClick() async throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        var asked: [QuickAccessRow.ID] = []
        strip.onSelect = { asked.append($0) }
        strip.onActivate = { _, _ in }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.window?.orderFront(nil)
        CATransaction.flush()
        let target = try rect(titled: "Row 7", in: strip)
        let point = NSPoint(x: target.midX, y: target.midY)

        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, in: strip))
        XCTAssertEqual(asked, [rows[7].id])
        strip.cancelPendingPointerMotion()
        try await Task.sleep(for: .milliseconds(Int(NSEvent.doubleClickInterval * 1_000) + 150))

        XCTAssertEqual(asked, [rows[7].id])
    }

    func testClosingAfterTheSecondPressCancelsItsPendingActivation() throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        var activated: [Activation] = []
        strip.onSelect = {
            strip.show(rows, selection: $0, details: [:], metrics: self.metrics,
                       applicationNames: ApplicationNames())
        }
        strip.onActivate = { activated.append(Activation(row: $0, plainText: $1)) }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        let target = try rect(titled: "Row 7", in: strip)
        let point = NSPoint(x: target.midX, y: target.midY)

        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, in: strip))
        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, clickCount: 2, in: strip))
        strip.cancelPendingPointerMotion()
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, clickCount: 2, in: strip))

        XCTAssertEqual(activated, [])
    }

    func testContextMenuUsesTheHeldCardBeforeReducedMotionRecentresIt() throws {
        let strip = makeStrip()
        strip.reducesMotion = { true }
        let rows = makeRows(20)
        var menus: [QuickAccessRow.ID] = []
        strip.onSelect = {
            strip.show(rows, selection: $0, details: [:], metrics: self.metrics,
                       applicationNames: ApplicationNames())
        }
        strip.onActivate = { _, _ in }
        strip.onContextMenu = { menus.append($0); return nil }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        let target = try rect(titled: "Row 7", in: strip)
        let point = NSPoint(x: target.midX, y: target.midY)

        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, in: strip))
        _ = strip.menu(for: try mouse(.rightMouseDown, at: point, in: strip))

        XCTAssertEqual(menus, [rows[7].id])
        XCTAssertEqual(try drawnRect(of: "Row 7", in: strip).midX, centre, accuracy: 0.5)
    }

    func testAKeyAfterTheFirstClickUsesTheNewSelectionAndReleasesTheHeldFilm() throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        var asked: [QuickAccessRow.ID] = []
        var commands: [QuickAccessCommand] = []
        strip.onSelect = {
            asked.append($0)
            strip.show(rows, selection: $0, details: [:], metrics: self.metrics,
                       applicationNames: ApplicationNames())
        }
        strip.onActivate = { _, _ in }
        strip.onCommand = { commands.append($0) }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.window?.orderFront(nil)
        CATransaction.flush()
        let target = try rect(titled: "Row 7", in: strip)
        let point = NSPoint(x: target.midX, y: target.midY)

        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: point, in: strip))
        strip.keyDown(with: try key(kVK_Return, "\r"))

        XCTAssertEqual(asked, [rows[7].id])
        XCTAssertEqual(commands, [.primary])
    }

    func testAShiftDoubleClickActsAsShiftReturnAndATripleClickActsOnce() throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        var activated: [Activation] = []
        strip.onActivate = { activated.append(Activation(row: $0, plainText: $1)) }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let middle = NSPoint(x: centre, y: try rect(titled: "Row 6", in: strip).midY)

        for count in 1...3 {
            let modifiers: NSEvent.ModifierFlags = count == 1 ? [] : .shift
            strip.mouseDown(with: try mouse(.leftMouseDown, at: middle, clickCount: count, modifiers: modifiers,
                                            in: strip))
            strip.mouseUp(with: try mouse(.leftMouseUp, at: middle, clickCount: count, modifiers: modifiers,
                                          in: strip))
        }

        XCTAssertEqual(activated, [Activation(row: rows[6].id, plainText: true)])
    }

    func testADoubleClickWhoseFirstClickWentElsewhereDoesNothing() throws {
        let strip = makeStrip()
        let rows = makeRows(20)
        var asked: [QuickAccessRow.ID] = []
        var activated: [Activation] = []
        strip.onSelect = { asked.append($0) }
        strip.onActivate = { activated.append(Activation(row: $0, plainText: $1)) }
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let middle = NSPoint(x: centre, y: try rect(titled: "Row 6", in: strip).midY)

        // The first click of the run closed the preview, so only the second reaches the strip.
        strip.mouseDown(with: try mouse(.leftMouseDown, at: middle, clickCount: 2, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: middle, clickCount: 2, in: strip))
        // A click on the strip long before the run began is not its first click either.
        strip.mouseDown(with: try mouse(.leftMouseDown, at: middle, timestamp: 100, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: middle, timestamp: 100, in: strip))
        let late = 100 + NSEvent.doubleClickInterval + 1
        strip.mouseDown(with: try mouse(.leftMouseDown, at: middle, clickCount: 2, timestamp: late, in: strip))
        strip.mouseUp(with: try mouse(.leftMouseUp, at: middle, clickCount: 2, timestamp: late, in: strip))

        // Each of those clicks is the strip's first, so it only selects the clip under the pointer.
        XCTAssertEqual(activated, [])
        XCTAssertEqual(asked, Array(repeating: rows[6].id, count: 3))
    }

    private struct Activation: Equatable {
        let row: QuickAccessRow.ID
        let plainText: Bool
    }

    func testScrollMovesTicksAndRespectsTheSwitch() throws {
        let strip = makeStrip()
        let haptics = RecordingHaptics()
        strip.haptics = haptics
        var commands: [QuickAccessCommand] = []
        strip.onCommand = { commands.append($0) }
        let rows = makeRows(10)
        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // A swipe toward older clips, the fingers moving left: a clip for every 30 pt, with a tick as each is
        // selected.
        strip.scrollWheel(with: try swipe(dx: -20, phase: .began, at: 1.0))
        XCTAssertEqual(commands, [])
        XCTAssertEqual(haptics.ticks, 0)
        strip.scrollWheel(with: try swipe(dx: -20, phase: .changed, at: 1.1))
        XCTAssertEqual(commands, [.move(1)])
        XCTAssertEqual(haptics.ticks, 1)
        // The panel shows the move it accepted; a fast push passes two clips with one tick.
        strip.show(rows, selection: rows[1].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: -60, phase: .changed, at: 1.2))
        XCTAssertEqual(commands, [.move(1), .move(2)])
        XCTAssertEqual(haptics.ticks, 2)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.3))

        // Coasting after the fingers lift moves nothing and plays nothing.
        strip.scrollWheel(with: try coast(dx: -90, at: 1.4))
        XCTAssertEqual(commands, [.move(1), .move(2)])
        XCTAssertEqual(haptics.ticks, 2)
        // A mouse wheel turned down moves one clip older a notch; its own click is the feedback.
        strip.scrollWheel(with: try wheel(dy: -1, at: 1.5))
        XCTAssertEqual(commands, [.move(1), .move(2), .move(1)])
        XCTAssertEqual(haptics.ticks, 2)

        // With the switch off a swipe moves the same, without a tick: the fingers moving right go newer.
        strip.ticksEnabled = false
        strip.show(rows, selection: rows[4].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: 40, phase: .began, at: 2.0))
        XCTAssertEqual(commands.last, .move(-1))
        XCTAssertEqual(haptics.ticks, 2)
    }

    func testKeyboardMovesNeverTick() throws {
        let strip = makeStrip()
        let haptics = RecordingHaptics()
        strip.haptics = haptics
        var commands: [QuickAccessCommand] = []
        strip.onCommand = { commands.append($0) }
        let rows = makeRows(5)
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // Right is older and left newer.
        strip.keyDown(with: try key(kVK_RightArrow, "\u{F703}"))
        strip.show(rows, selection: rows[3].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.keyDown(with: try key(kVK_RightArrow, "\u{F703}", isARepeat: true))
        strip.show(rows, selection: rows[4].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.keyDown(with: try key(kVK_LeftArrow, "\u{F702}"))

        XCTAssertEqual(commands, [.move(1), .move(1), .move(-1)])
        XCTAssertEqual(haptics.ticks, 0)
    }

    func testHeldSpaceReturnAndEscapeActOnceWhileArrowsRepeat() throws {
        let strip = makeStrip()
        let parent = try XCTUnwrap(strip.superview as? KeyRecordingView)
        var commands: [QuickAccessCommand] = []
        strip.onCommand = { commands.append($0) }
        let rows = makeRows(5)
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // Held down, each acts on its first press alone. Repeating, Space would toggle the preview at the key
        // repeat rate, Return would copy again, and Escape would peel the panel's layers one after another.
        let held = [(kVK_Space, " "), (kVK_Return, "\r"), (kVK_ANSI_KeypadEnter, "\u{3}"), (kVK_Escape, "\u{1B}")]
        for (code, characters) in held {
            strip.keyDown(with: try key(code, characters))
            strip.keyDown(with: try key(code, characters, isARepeat: true))
            strip.keyDown(with: try key(code, characters, isARepeat: true))
        }
        XCTAssertEqual(commands, [.togglePreview, .primary, .primary, .escape])
        XCTAssertEqual(parent.keys, 0, "The repeats are dropped, not passed on to end in an alert")

        // The arrows keep stepping while held.
        commands = []
        strip.keyDown(with: try key(kVK_RightArrow, "\u{F703}"))
        strip.keyDown(with: try key(kVK_RightArrow, "\u{F703}", isARepeat: true))
        strip.keyDown(with: try key(kVK_RightArrow, "\u{F703}", isARepeat: true))
        XCTAssertEqual(commands, [.move(1), .move(1), .move(1)])

        // The toolbar's lists drop them the same way, and their cursor keeps moving while an arrow is held.
        let lists = QuickAccessListNavigation()
        var listCommands: [QuickAccessCommand] = []
        lists.onCommand = { listCommands.append($0) }
        for (code, characters) in held {
            lists.keyDown(with: try key(code, characters))
            lists.keyDown(with: try key(code, characters, isARepeat: true))
        }
        lists.keyDown(with: try key(kVK_RightArrow, "\u{F703}"))
        lists.keyDown(with: try key(kVK_RightArrow, "\u{F703}", isARepeat: true))
        XCTAssertEqual(listCommands, [.chooseListAtCursor, .primary, .primary, .escape, .moveListCursor(1),
                                      .moveListCursor(1)])

        // So does the filter button: held, Space opens its menu once.
        let filter = QuickAccessFilterButton()
        var filterCommands: [QuickAccessCommand] = []
        filter.onCommand = { filterCommands.append($0) }
        for (code, characters) in held {
            filter.keyDown(with: try key(code, characters))
            filter.keyDown(with: try key(code, characters, isARepeat: true))
        }
        XCTAssertEqual(filterCommands, [.openFilterMenu, .primary, .primary, .escape])
    }

    func testTypingInTheStripRoutesToTheSearchField() throws {
        let strip = makeStrip()
        var commands: [QuickAccessCommand] = []
        strip.onCommand = { commands.append($0) }
        let rows = makeRows(3)
        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        strip.keyDown(with: try key(kVK_ANSI_A, "a"))
        XCTAssertEqual(commands, [.typeIntoSearch])

        // Capitals, ⌥ characters and a dead key that starts an accent are typing too.
        strip.keyDown(with: try key(kVK_ANSI_A, "A", modifiers: .shift))
        strip.keyDown(with: try key(kVK_ANSI_A, "å", modifiers: .option, ignoringModifiers: "a"))
        strip.keyDown(with: try key(kVK_ANSI_E, "", modifiers: .option, ignoringModifiers: "e"))
        XCTAssertEqual(commands, Array(repeating: .typeIntoSearch, count: 4))

        // Space, Return and Tab keep meanings of their own, and a shortcut is not typing.
        commands = []
        strip.keyDown(with: try key(kVK_Space, " "))
        strip.keyDown(with: try key(kVK_Return, "\r"))
        strip.keyDown(with: try key(kVK_Return, "\r", modifiers: .shift))
        strip.keyDown(with: try key(kVK_Tab, "\t"))
        strip.keyDown(with: try key(kVK_Tab, "\u{19}", modifiers: .shift))
        strip.keyDown(with: try key(kVK_ANSI_A, "a", modifiers: .command))
        strip.keyDown(with: try key(kVK_ANSI_A, "\u{1}", modifiers: .control, ignoringModifiers: "a"))
        XCTAssertEqual(commands, [.togglePreview, .primary, .plainText, .cycleFocus(forward: true),
                                  .cycleFocus(forward: false)])
    }

    func testVoiceOverNamesASnippetByWhereItIsFiled() throws {
        let strip = makeStrip()
        let prompts = CollectionSummary(id: CollectionID(), name: "Prompts", color: "blue", sortOrder: 0)
        let rows = [
            makeRow(facet: .memo, title: "Release checklist", collectionID: prompts.id, isFavorite: true),
            makeRow(facet: .memo, title: "Loose note"),
        ]
        let time = { (row: QuickAccessRow) in QuickAccessRowContent.time(of: row.date, spoken: true) }

        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   collections: [prompts.id: prompts])

        let children = try XCTUnwrap(strip.accessibilityChildren() as? [NSView])
        guard children.count == 2 else { return XCTFail("Expected an element per frame, got \(children.count)") }
        // A memo is a snippet, said with where it is filed and that it is a favorite, before the time and the title.
        XCTAssertEqual(children[0].accessibilityLabel(), "Snippet in Prompts, favorite, \(time(rows[0])): Release checklist")
        XCTAssertEqual(children[1].accessibilityLabel(), "Snippet, \(time(rows[1])): Loose note")
    }

    func testTheRecognitionLineMovesByItselfAndHoldsStillWithReduceMotion() {
        let line = StripProgressLineView(frame: NSRect(x: 0, y: 0, width: 196, height: 2))

        line.configure(track: .white, segment: .systemBlue, moves: true)
        line.layoutSubtreeIfNeeded()
        XCTAssertTrue(line.isMoving, "Core Animation moves it, with no redrawing of the card")

        line.configure(track: .white, segment: .systemBlue, moves: false)
        line.layoutSubtreeIfNeeded()
        XCTAssertFalse(line.isMoving)
        XCTAssertEqual(line.segmentFrame.minX, 0, "Still, it rests at the start")
        XCTAssertEqual(line.segmentFrame.width, 196 * 0.3, accuracy: 0.5)
    }

    func testAnImageCardFoundByTheTextInItSaysSo() throws {
        let strip = makeStrip()
        var found = makeRow(kind: .image, title: "Receipt")
        found.foundInImageText = true
        let rows = [found, makeRow(kind: .image, title: "Poster")]

        let photo = ClipDetail(pixelSize: CGSize(width: 4032, height: 3024))
        strip.show(rows, selection: rows[0].id, details: [rows[0].ref: photo, rows[1].ref: photo], metrics: metrics,
                   applicationNames: ApplicationNames())

        let children = try XCTUnwrap(strip.accessibilityChildren() as? [NSView])
        guard children.count == 2 else { return XCTFail("Expected an element per frame, got \(children.count)") }
        let time = { (row: QuickAccessRow) in QuickAccessRowContent.time(of: row.date, spoken: true) }
        // Said after a comma as the rest of the card is, in lower case.
        XCTAssertEqual(children[0].accessibilityLabel(), "Image, \(time(rows[0])), text in image: Receipt")
        XCTAssertEqual(children[1].accessibilityLabel(), "Image, \(time(rows[1])), 4032 by 3024: Poster")
    }

    func testAnImageCardSaysWhatIsKnownOfItsText() throws {
        let strip = makeStrip()
        let rows = [makeRow(kind: .image, title: "Receipt"), makeRow(kind: .image, title: "Poster"),
                    makeRow(kind: .image, title: "Map"), makeRow(kind: .image, title: "Menu")]
        let marks: [ContentRef: StripTextMark] = [
            rows[0].ref: .hasText, rows[1].ref: .recognizing, rows[2].ref: .waiting,
            rows[3].ref: .failed("Text couldn't be recognized in this image."),
        ]

        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   textMarks: marks)

        let children = try XCTUnwrap(strip.accessibilityChildren() as? [NSView])
        guard children.count == 4 else { return XCTFail("Expected an element per frame, got \(children.count)") }
        let time = { (row: QuickAccessRow) in QuickAccessRowContent.time(of: row.date, spoken: true) }
        XCTAssertEqual(children[0].accessibilityLabel(), "Image, \(time(rows[0])): Receipt, has text")
        XCTAssertEqual(children[1].accessibilityLabel(), "Image, \(time(rows[1])): Poster, recognizing text")
        XCTAssertEqual(children[2].accessibilityLabel(), "Image, \(time(rows[2])): Map, waiting to recognize text")
        // A failure says why.
        XCTAssertEqual(children[3].accessibilityLabel(),
                       "Image, \(time(rows[3])): Menu, text recognition failed: Text couldn't be recognized in this image.")
        // The mark's help tag is the card's help, as VoiceOver reads it on request.
        XCTAssertEqual(children[0].accessibilityHelp(), "Has text. Press ⇧⌘T to show.")
        XCTAssertEqual(children[1].accessibilityHelp(), "Recognizing text…")
        XCTAssertEqual(children[2].accessibilityHelp(), "Waiting to recognize text")
        XCTAssertEqual(children[3].accessibilityHelp(), "Text couldn't be recognized in this image.")
    }

    func testATextCardSaysWhatIsKnownOfItsTranslation() throws {
        let strip = makeStrip()
        let rows = [makeRow(title: "Agenda"), makeRow(title: "Memo"), makeRow(title: "Notes"),
                    makeRow(title: "Draft"), makeRow(title: "Letter")]
        let marks: [ContentRef: StripTranslationMark] = [
            rows[0].ref: .translated(into: "zh-Hans"), rows[1].ref: .translating(into: "fr"), rows[2].ref: .waiting,
            rows[3].ref: .stopped, rows[4].ref: .failed("Translation isn't available on this Mac."),
        ]

        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   translationMarks: marks)

        let children = try XCTUnwrap(strip.accessibilityChildren() as? [NSView])
        guard children.count == 5 else { return XCTFail("Expected an element per frame, got \(children.count)") }
        let time = { (row: QuickAccessRow) in QuickAccessRowContent.time(of: row.date, spoken: true) }
        XCTAssertEqual(children[0].accessibilityLabel(), "Text, \(time(rows[0])): Agenda, translated")
        XCTAssertEqual(children[1].accessibilityLabel(), "Text, \(time(rows[1])): Memo, translating")
        XCTAssertEqual(children[2].accessibilityLabel(), "Text, \(time(rows[2])): Notes, waiting to translate")
        XCTAssertEqual(children[3].accessibilityLabel(), "Text, \(time(rows[3])): Draft, translation stopped")
        XCTAssertEqual(children[4].accessibilityLabel(),
                       "Text, \(time(rows[4])): Letter, translation failed: Translation isn't available on this Mac.")
        XCTAssertEqual(children[0].accessibilityHelp(), "Translated to Chinese (Simplified). Press ⌘T to show.")
        XCTAssertEqual(children[1].accessibilityHelp(), "Translating to French…")
        XCTAssertEqual(children[4].accessibilityHelp(), "Translation isn't available on this Mac.")

        // An image can carry both marks: what is known of its text, then of its translation.
        let image = makeRow(kind: .image, title: "Receipt")
        strip.show([image], selection: image.id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   textMarks: [image.ref: .hasText], translationMarks: [image.ref: .translated(into: "fr")])
        let both = try XCTUnwrap((strip.accessibilityChildren() as? [NSView])?.first)
        XCTAssertEqual(both.accessibilityLabel(), "Image, \(time(image)): Receipt, has text, translated")
        XCTAssertEqual(both.accessibilityHelp(),
                       "Has text. Press ⇧⌘T to show. Translated to French. Press ⌘T to show.")
    }

    func testEachTranslationMarkIsDrawnOnTheCardInItsOwnWay() async throws {
        /// The card as it is drawn, with Reduce Motion so that the line under the header holds still.
        func picture(_ mark: StripTranslationMark?) async throws -> Data {
            let row = makeRow(title: "Agenda")
            let card = StripFrameView(content: StripFrameContent.make(row: row, detail: nil, cardSize: metrics.cardSize,
                                                                      translationMark: mark),
                                      applicationIcon: ApplicationNames().icon(for: nil), metrics: metrics, accent: nil,
                                      isSelected: false)
                .environment(\._accessibilityReduceMotion, true)
            let hosting = NSHostingView(rootView: card)
            hosting.frame = NSRect(origin: .zero, size: metrics.frameSize)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            addTeardownBlock { window.close() }
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            // SwiftUI draws on the next turn of the run loop.
            try await Task.sleep(for: .milliseconds(100))
            hosting.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            window.appearance?.performAsCurrentDrawingAppearance { hosting.cacheDisplay(in: hosting.bounds, to: rep) }
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }

        let marks: [StripTranslationMark?] = [nil, .translating(into: "fr"), .waiting, .translated(into: "fr"), .stopped,
                                              .failed("Translation isn't available on this Mac.")]
        var pictures: [Data] = []
        for mark in marks { pictures.append(try await picture(mark)) }

        // Each mark is drawn, and no two alike: outlined, with the line or without, dashed, solid, or orange.
        XCTAssertEqual(Set(pictures).count, marks.count)
    }

    func testATranslatedMarkOnALightAccentTakesADarkGlyph() {
        func srgb(_ hex: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        // The system's light accents: yellow, orange and green.
        for light in [0xFFCC00, 0xFF9500, 0x28CD41] {
            XCTAssertTrue(StripMarkColors.prefersDarkGlyph(on: srgb(light)), String(light, radix: 16))
        }
        // And its darker ones: blue, purple, pink, red and graphite.
        for dark in [0x007AFF, 0xAF52DE, 0xFF2D55, 0xFF3B30, 0x8E8E93] {
            XCTAssertFalse(StripMarkColors.prefersDarkGlyph(on: srgb(dark)), String(dark, radix: 16))
        }
    }

    func testTheProgressLineRunsAlongACardOnlyWhileItsTextOrTranslationIsMade() throws {
        /// Each line in a card, with how far its top is below the card's top.
        func lines(for mark: StripTextMark?, translation: StripTranslationMark? = nil, reduceMotion: Bool = false,
                   metrics: StripMetrics? = nil) -> [(line: StripProgressLineView, top: CGFloat)] {
            let metrics = metrics ?? self.metrics
            let row = makeRow(kind: .image, title: "Poster", sourceApp: "com.apple.Preview")
            let card = StripFrameView(content: StripFrameContent.make(row: row, detail: nil,
                                                                      cardSize: metrics.cardSize, textMark: mark,
                                                                      translationMark: translation),
                                      applicationIcon: ApplicationNames().icon(for: "com.apple.Preview"),
                                      metrics: metrics, accent: nil, isSelected: false)
                .environment(\._accessibilityReduceMotion, reduceMotion)
            let hosting = NSHostingView(rootView: card)
            hosting.frame = NSRect(origin: .zero, size: metrics.frameSize)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            addTeardownBlock { window.close() }
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            func find(_ view: NSView) -> [StripProgressLineView] {
                ((view as? StripProgressLineView).map { [$0] } ?? []) + view.subviews.flatMap(find)
            }
            return find(hosting).map { line in
                let frame = line.convert(line.bounds, to: hosting)
                return (line, hosting.isFlipped ? frame.minY : hosting.bounds.height - frame.maxY)
            }
        }

        let line = try XCTUnwrap(lines(for: .recognizing).first).line
        XCTAssertEqual(line.frame.width, metrics.frameSize.width, accuracy: 0.5, "Across the whole card")
        XCTAssertEqual(line.frame.height, 2)
        XCTAssertTrue(line.isMoving)
        XCTAssertFalse(try XCTUnwrap(lines(for: .recognizing, reduceMotion: true).first).line.isMoving)
        XCTAssertTrue(lines(for: .waiting).isEmpty, "Waiting has no line")
        XCTAssertTrue(lines(for: .hasText).isEmpty)
        // A translation under way draws the same line, once, beside text that is being recognized too.
        XCTAssertEqual(lines(for: nil, translation: .translating(into: "fr")).count, 1)
        XCTAssertEqual(lines(for: .recognizing, translation: .translating(into: "fr")).count, 1)
        XCTAssertEqual(lines(for: .hasText, translation: .translating(into: nil)).count, 1)
        for still in [StripTranslationMark.waiting, .translated(into: "fr"), .stopped, .failed("Why")] {
            XCTAssertTrue(lines(for: nil, translation: still).isEmpty, "\(still)")
        }
        // Under the header and not in it, where it would cross the time's descenders: a small card's header ends
        // right below them.
        for size in CardSize.allCases {
            let metrics = StripLayout.metrics(for: size, visibleWidth: 1440)
            let top = try XCTUnwrap(lines(for: .recognizing, metrics: metrics).first, "\(size)").top
            XCTAssertEqual(top, metrics.headerHeight, accuracy: 0.5, "Right under a \(size) card's header")
        }
    }

    func testAccessibilityLabelsAndInfoValues() throws {
        let strip = makeStrip()
        let names = ApplicationNames()
        let finder = "com.apple.finder"
        let app = try XCTUnwrap(names.name(for: finder))
        let rows = [
            makeRow(title: "Quarterly numbers draft", sourceApp: finder),
            makeRow(title: "Standup notes", savedAsMemo: true, isPartiallyIndexed: true, isTextUnavailable: true),
            makeRow(kind: .url, title: ""),
            makeRow(kind: .image, title: "Screenshot"),
            makeRow(kind: .url, title: "https://git-scm.com/docs/git-rebase"),
        ]
        let details = [rows[0].ref: ClipDetail(excerpt: "Quarterly numbers draft..", characterCount: 25),
                       rows[3].ref: ClipDetail(pixelSize: CGSize(width: 2880, height: 1800)),
                       rows[4].ref: ClipDetail(excerpt: "https://git-scm.com/docs/git-rebase", characterCount: 35,
                                               linkTitle: "Git - git-rebase Documentation")]

        strip.show(rows, selection: rows[0].id, details: details, metrics: metrics, applicationNames: names)

        XCTAssertEqual(strip.accessibilityRole(), .list)
        XCTAssertEqual(strip.accessibilityLabel(), "Clips")
        XCTAssertEqual(strip.accessibilityIdentifier(), "QuickAccessStrip")
        // One element per frame, left to right as on screen: the selected newest first and the oldest last.
        let children = try XCTUnwrap(strip.accessibilityChildren() as? [NSView])
        guard children.count == 5 else { return XCTFail("Expected an element per frame, got \(children.count)") }
        let (selected, memo, link, image, page) = (children[0], children[1], children[2], children[3], children[4])
        let time = { (row: QuickAccessRow) in QuickAccessRowContent.time(of: row.date, spoken: true) }

        // The kind, the time, where the clip came from and what its footer says, as the card shows them; then what
        // the clip holds.
        XCTAssertEqual(selected.accessibilityLabel(),
                       "Text, \(time(rows[0])), from \(app), 25 characters: Quarterly numbers draft")
        XCTAssertNil(selected.accessibilityValue(), "The footer is read with the label, not a second time")
        XCTAssertTrue(selected.isAccessibilitySelected())
        XCTAssertEqual(strip.accessibilitySelectedChildren() as? [NSView], [selected])
        // Without a known source app the label leaves out where it came from, and without details what the footer
        // would say; the marks follow the title.
        XCTAssertEqual(memo.accessibilityLabel(),
                       "Text, \(time(rows[1])): Standup notes, Saved as Snippet, Partially indexed, Text unavailable")
        XCTAssertNil(memo.accessibilityValue())
        XCTAssertFalse(memo.isAccessibilitySelected())
        XCTAssertEqual(link.accessibilityLabel(), "Link, \(time(rows[2])): Clipboard Item")
        // A picture's size is said in words.
        XCTAssertEqual(image.accessibilityLabel(), "Image, \(time(rows[3])), 2880 by 1800: Screenshot")
        // A link is named by the title its card shows, not by its address.
        XCTAssertEqual(page.accessibilityLabel(), "Link, \(time(rows[4])), git-scm.com: Git - git-rebase Documentation")
        // The text drawn in a frame is read through its label, not a second time.
        XCTAssertEqual(selected.accessibilityChildren()?.count ?? 0, 0)

        // Frames kept beyond the ends of the band are not read: nine are on screen.
        let many = makeRows(20)
        strip.show(many, selection: many[10].id, details: [:], metrics: metrics, applicationNames: names)
        XCTAssertEqual(strip.accessibilityChildren()?.count, 9)
        XCTAssertEqual(drawings(in: strip).count, 11)
    }

    func testTheTwoWingsReadAsTwoGroups() throws {
        let strip = makeStrip()
        let rows = [frequent(makeRow(title: "Freq 0"), uses: 3), frequent(makeRow(title: "Freq 1"), uses: 12)]
            + makeRows(3)

        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // The list reads the frequent clips and the recent ones as two groups, in the order they are shown, left to
        // right: the frequent clips from the least used to the most used, which stands beside the newest clip.
        let groups = try XCTUnwrap(strip.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(groups.map { $0.accessibilityLabel() }, ["Frequent", "Recent"])
        XCTAssertEqual(groups.map { $0.accessibilityRole() }, [.group, .group])
        XCTAssertEqual(groups.map { $0.accessibilityIdentifier() },
                       ["QuickAccessFrequentGroup", "QuickAccessRecentGroup"])
        guard groups.count == 2 else { return XCTFail("Expected a group for each wing, got \(groups.count)") }
        XCTAssertTrue(groups.allSatisfy { $0.isAccessibilityElement() })
        XCTAssertTrue(groups.allSatisfy { ($0.accessibilityParent() as AnyObject?) === strip })
        // A frequent clip says how often it was used in place of its time.
        let frequent = try XCTUnwrap(groups[0].accessibilityChildren() as? [NSView])
        XCTAssertEqual(frequent.map { $0.accessibilityLabel() },
                       ["Text, used 3 times: Freq 0", "Text, used 12 times: Freq 1"])
        XCTAssertTrue(frequent.allSatisfy { ($0.accessibilityParent() as AnyObject?) === groups[0] })
        let recent = try XCTUnwrap(groups[1].accessibilityChildren() as? [NSView])
        XCTAssertEqual(recent.compactMap { $0.accessibilityLabel()?.components(separatedBy: ": ").last },
                       ["Row 0", "Row 1", "Row 2"])
        XCTAssertTrue(recent.allSatisfy { ($0.accessibilityParent() as AnyObject?) === groups[1] })
        // The list's selection is still the selected clip's frame.
        XCTAssertEqual(strip.accessibilitySelectedChildren() as? [NSView], [recent[0]])
        // Each group covers its frames: in the strip's coordinates, and on the screen where the strip is.
        for (group, members) in [(groups[0], frequent), (groups[1], recent)] {
            let covered = members.map { strip.convert($0.bounds, from: $0) }.reduce(NSRect.null) { $0.union($1) }
            XCTAssertEqual(group.accessibilityFrameInParentSpace(), covered, group.accessibilityLabel() ?? "")
            XCTAssertEqual(group.accessibilityFrame(), NSAccessibility.screenRect(fromView: strip, rect: covered),
                           group.accessibilityLabel() ?? "")
        }
        // The two groups are made once: another selection is read through the same two.
        strip.show(rows, selection: rows[1].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let again = try XCTUnwrap(strip.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertTrue(again.elementsEqual(groups, by: ===))
        // With the most used clip selected, the list's selection is its frame, the last in the "Frequent" group.
        let selected = try XCTUnwrap(strip.accessibilitySelectedChildren() as? [NSView])
        XCTAssertEqual(selected.map { $0.accessibilityLabel() }, ["Text, used 12 times: Freq 1"])
        XCTAssertTrue(selected.first === (groups[0].accessibilityChildren()?.last as? NSView))
        XCTAssertTrue((selected.first?.accessibilityParent() as AnyObject?) === groups[0])

        // Without frequent rows the frames are the list's own children again, and the list is their parent.
        let plain = makeRows(3)
        strip.show(plain, selection: plain[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let frames = try XCTUnwrap(strip.accessibilityChildren() as? [NSView])
        XCTAssertEqual(frames.compactMap { $0.accessibilityLabel()?.components(separatedBy: ": ").last },
                       ["Row 0", "Row 1", "Row 2"])
        XCTAssertTrue(frames.allSatisfy { ($0.accessibilityParent() as AnyObject?) === strip })
        // The groups let go of the frames they held.
        XCTAssertEqual(groups.map { $0.accessibilityChildren()?.count ?? 0 }, [0, 0])
    }

    func testEachGroupHoldsItsWingsFramesOnScreenAsTheFilmMoves() throws {
        let strip = makeStrip(medium)
        let rows = makeWing(frequent: 3, recent: 20)
        // Row 0 in the middle: Freq 0 ends where the band begins, so Freq 1 and Freq 2 are read with Row 0 … Row 3.
        strip.show(rows, selection: rows[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        let groups = try XCTUnwrap(strip.accessibilityChildren() as? [NSAccessibilityElement])
        guard groups.count == 2 else { return XCTFail("Expected a group for each wing, got \(groups.count)") }
        XCTAssertEqual(groups.map(titles(in:)), [["Freq 1", "Freq 2"], ["Row 0", "Row 1", "Row 2", "Row 3"]])
        // The fingers carry the film four tenths of a step toward older clips, 96.8 left. Read again, each group covers
        // its frames where the strip now has them: "Recent" starts at Row 0, 574 before the push.
        strip.haptics = RecordingHaptics()
        strip.scrollWheel(with: try swipe(dx: -12, phase: .began, at: 1.0))
        // Each group follows the push as it happens, before the list is read again.
        XCTAssertEqual(groups[1].accessibilityFrameInParentSpace().minX, 574 - 96.8, accuracy: 0.5)
        XCTAssertTrue(try XCTUnwrap(strip.accessibilityChildren() as? [NSAccessibilityElement])
            .elementsEqual(groups, by: ===))
        for group in groups {
            let members = try XCTUnwrap(group.accessibilityChildren() as? [NSView])
            let covered = members.map { strip.convert($0.bounds, from: $0) }.reduce(NSRect.null) { $0.union($1) }
            XCTAssertEqual(group.accessibilityFrameInParentSpace(), covered, group.accessibilityLabel() ?? "")
        }
        XCTAssertEqual(groups[1].accessibilityFrameInParentSpace().minX, 574 - 96.8, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))

        // Row 10 in the middle: the frequent wing has gone off the left end. Each group already holds what is on screen
        // before the list is read again, the frames that showed frequent clips now in "Recent", and the list reads
        // "Recent" alone.
        strip.show(rows, selection: rows[13].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertEqual(groups.map(titles(in:)), [[], (7...13).map { "Row \($0)" }])
        let recent = try XCTUnwrap(groups[1].accessibilityChildren() as? [NSView])
        XCTAssertTrue(recent.allSatisfy { ($0.accessibilityParent() as AnyObject?) === groups[1] })
        XCTAssertTrue(try XCTUnwrap(strip.accessibilityChildren() as? [NSAccessibilityElement])
            .elementsEqual([groups[1]], by: ===))

        // Twenty frequent clips with the least used selected, at the wing's left end: the recent clips are off the
        // right end, and the list reads "Frequent" alone.
        let wide = makeWing(frequent: 20, recent: 20)
        strip.show(wide, selection: wide[0].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertEqual(groups.map(titles(in:)), [(0...5).map { "Freq \($0)" }, []])
        let frequent = try XCTUnwrap(groups[0].accessibilityChildren() as? [NSView])
        XCTAssertTrue(frequent.allSatisfy { ($0.accessibilityParent() as AnyObject?) === groups[0] })
        XCTAssertTrue(try XCTUnwrap(strip.accessibilityChildren() as? [NSAccessibilityElement])
            .elementsEqual([groups[0]], by: ===))
    }

    func testEachFrameCarriesItsCardsAccentFromTheFirstShow() throws {
        let strip = makeStrip()
        let names = ApplicationNames()
        // An app that is not installed shows the system's generic app icon, which is grey, so it gives no accent.
        // Nothing is known of the app before its first frame.
        let app = "test.keeptide.not-installed.\(UUID().uuidString)"
        XCTAssertNil(HeaderTint.cachedTint(forIconOf: app))
        let prompts = CollectionID()
        var filed = makeRow(title: "Filed snippet", sourceApp: app)
        filed.collectionIDs = [prompts]
        let rows = [makeRow(title: "From an unknown app", sourceApp: app), makeRow(title: "From no app"), filed]

        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: names,
                   collectionColors: [prompts: "yellow"])

        // The first frame already has its accent, worked out from the icon it shows, with no first pass to replace.
        let unknown = try XCTUnwrap(drawings(in: strip).first { title(of: $0) == "From an unknown app" })
        XCTAssertTrue(unknown.rootView.applicationIcon === names.icon(for: app))
        XCTAssertEqual(HeaderTint.cachedTint(forIconOf: app), .neutral(dark: true))
        XCTAssertNil(unknown.rootView.accent)
        // A clip without a source app has no icon of its own to take a colour from.
        let none = try XCTUnwrap(drawings(in: strip).first { title(of: $0) == "From no app" })
        XCTAssertTrue(none.rootView.applicationIcon === names.icon(for: nil))
        XCTAssertNil(none.rootView.accent)
        // A snippet in a collection takes the collection's colour, whatever its app's icon gives.
        let snippet = try XCTUnwrap(drawings(in: strip).first { title(of: $0) == "Filed snippet" })
        XCTAssertEqual(snippet.rootView.accent, .collection("yellow"))
    }

    // MARK: Beyond the named cases

    func testTheStripFollowsTheFingersAndStretchesAtTheEnds() throws {
        let strip = makeStrip()
        strip.haptics = RecordingHaptics()
        var commands: [QuickAccessCommand] = []
        strip.onCommand = { commands.append($0) }
        let rows = makeRows(20)
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // Fingers moving left a third of the way to the next older clip carry the film a third of a step left.
        strip.scrollWheel(with: try swipe(dx: -10, phase: .began, at: 1.0))
        XCTAssertEqual(try midX(of: "Row 6", in: strip), centre - metrics.step / 3, accuracy: 0.5)
        // Lifting them settles back on the selected clip.
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
        XCTAssertEqual(try midX(of: "Row 6", in: strip), centre, accuracy: 0.5)
        // So does a panel that stops being key under the fingers, since their lift never reaches it, and the
        // swipe it cut short is forgotten: fingers touching down again later move nothing.
        strip.scrollWheel(with: try swipe(dx: -10, phase: .began, at: 1.2))
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: strip.window)
        XCTAssertEqual(try midX(of: "Row 6", in: strip), centre, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .mayBegin, at: 1.3))
        XCTAssertEqual(try midX(of: "Row 6", in: strip), centre, accuracy: 0.5)

        // Near the newest end the fingers carry the selection along a docked film, which stays where it is.
        strip.show(rows, selection: rows[1].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: -10, phase: .began, at: 1.5))
        XCTAssertEqual(try midX(of: "Row 1", in: strip), dock + metrics.step, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.6))

        // At the oldest clip, resting at the right dock, a push stretches the end, 0.3 pt for every point pushed,
        // and pulls the film left.
        strip.show(rows, selection: rows[19].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let oldest = metrics.bandWidth - metrics.dockInset - metrics.frameSize.width / 2
        XCTAssertEqual(try midX(of: "Row 19", in: strip), oldest, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: -40, phase: .began, at: 2.0))
        XCTAssertEqual(try midX(of: "Row 19", in: strip), oldest - 12, accuracy: 0.5)
        // Fingers resting change nothing, so the stretch holds instead of snapping back mid-gesture.
        strip.scrollWheel(with: try swipe(dx: 0, phase: .mayBegin, at: 2.05))
        XCTAssertEqual(try midX(of: "Row 19", in: strip), oldest - 12, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 2.1))
        XCTAssertEqual(try midX(of: "Row 19", in: strip), oldest, accuracy: 0.5)
        // At the newest clip the stretch goes the other way.
        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: 40, phase: .began, at: 2.5))
        XCTAssertEqual(try midX(of: "Row 0", in: strip), dock + 12, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 2.6))
        XCTAssertEqual(commands, [])

        // With the selection gone nothing is newer than the empty dock, and every clip is older. Fingers short of
        // the newest clip leave the film where it is.
        strip.show(rows, selection: nil, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: 40, phase: .began, at: 3.0))
        XCTAssertEqual(try midX(of: "Row 0", in: strip), dock + metrics.step + 12, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 3.1))
        strip.scrollWheel(with: try swipe(dx: -10, phase: .began, at: 3.5))
        XCTAssertEqual(try midX(of: "Row 0", in: strip), dock + metrics.step, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 3.6))
        XCTAssertEqual(commands, [])
        strip.scrollWheel(with: try swipe(dx: -100, phase: .began, at: 4.0))
        XCTAssertEqual(commands, [.move(3)])
    }

    func testASwipeFromTheDockIntoTheMiddleNeverJumps() throws {
        let strip = makeStrip()
        strip.haptics = RecordingHaptics()
        let rows = makeRows(20)
        var selected = 0
        // The panel shows each step in the same turn as the swipe that asked for it.
        strip.onCommand = { [unowned strip, metrics = self.metrics] command in
            guard case .move(let offset) = command else { return }
            selected += offset
            strip.show(rows, selection: rows[selected].id, details: [:], metrics: metrics,
                       applicationNames: ApplicationNames())
        }
        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // Fingers moving left a sixth of a clip at a time, from the newest clip to the eighth. After each event,
        // where index 0's frame lies, going by the selected one.
        var origins: [CGFloat] = []
        for event in 1...42 {
            strip.scrollWheel(with: try swipe(dx: -5, phase: event == 1 ? .began : .changed, at: 1 + Double(event) / 20))
            origins.append(try rect(titled: "Row \(selected)", in: strip).minX - CGFloat(selected) * metrics.step)
        }
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 4))

        XCTAssertEqual(selected, 7)
        // The film rests at the dock until the selection reaches the middle, then follows the fingers: it only ever
        // moves left, and never further in one event than the fingers carried the selection, a sixth of a step.
        XCTAssertEqual(origins.first ?? 0, metrics.dockInset, accuracy: 0.5)
        XCTAssertEqual(origins.last ?? 0, centre - metrics.frameSize.width / 2 - 7 * metrics.step, accuracy: 0.5)
        for (before, after) in zip(origins, origins.dropFirst()) {
            XCTAssertLessThanOrEqual(after, before + 0.5)
            XCTAssertLessThanOrEqual(before - after, metrics.step / 6 + 1)
        }
    }

    func testAClipChosenElsewhereStartsTheFingersAfresh() throws {
        let strip = makeStrip()
        strip.haptics = RecordingHaptics()
        let rows = makeRows(20)

        // The fingers push half a clip toward newer from the second clip, and then a key selects the newest. An
        // event of resting fingers does not carry that push over: the newest clip stays at the dock.
        strip.show(rows, selection: rows[1].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: 15, phase: .began, at: 1.0))
        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: 0, phase: .mayBegin, at: 1.1))
        XCTAssertEqual(try midX(of: "Row 0", in: strip), dock, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.2))

        // In the middle as well: half a clip pushed toward older is not played back against the clip a key chose.
        strip.show(rows, selection: rows[6].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: -15, phase: .began, at: 2.0))
        XCTAssertEqual(try midX(of: "Row 6", in: strip), centre - metrics.step / 2, accuracy: 0.5)
        strip.show(rows, selection: rows[7].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: 0, phase: .mayBegin, at: 2.1))
        XCTAssertEqual(try midX(of: "Row 7", in: strip), centre, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 2.2))
    }

    func testARealSelectionIsNeverTakenForTheEmptyDock() throws {
        let strip = makeStrip()
        strip.haptics = RecordingHaptics()
        let rows = makeRows(20)
        // The panel may show another clip than a step asked for. This one always shows the newest.
        strip.onCommand = { [unowned strip, metrics = self.metrics] command in
            guard case .move = command else { return }
            strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics,
                       applicationNames: ApplicationNames())
        }
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // A clip and a half toward newer from the third clip: the step lands on the newest clip, and the half
        // left over has nowhere to go. The newest clip stays at the dock, not taken for a vanished selection.
        strip.scrollWheel(with: try swipe(dx: 45, phase: .began, at: 1.0))
        XCTAssertEqual(try midX(of: "Row 0", in: strip), dock, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
    }

    func testLeavingTheEmptyDockUnderTheFingersSlides() throws {
        let strip = makeStrip()
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Frames slide only where they can be seen.
        strip.window?.orderFront(nil)
        strip.haptics = RecordingHaptics()
        var selected: [QuickAccessRow.ID] = []
        strip.onSelect = { selected.append($0) }
        let rows = makeRows(20)
        // The panel shows each step in the same turn as the swipe that asked for it.
        strip.onCommand = { [unowned strip, metrics = self.metrics] command in
            guard case .move = command else { return }
            strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics,
                       applicationNames: ApplicationNames())
        }
        // With the selection gone, the newest clip stands a step to the right of the empty dock.
        strip.show(rows, selection: nil, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let before = try rect(titled: "Row 0", in: strip)
        let point = NSPoint(x: before.midX, y: before.midY)

        // Time stands still from here, so the slide the step starts stays at its beginning.
        content.layer?.speed = 0
        // A clip's worth of swipe selects the newest clip, and the empty slot goes. The film slides across that
        // step rather than jumping, so the newest clip is still drawn where it stood, under the pointer.
        strip.scrollWheel(with: try swipe(dx: -30, phase: .began, at: 1.0))
        CATransaction.flush()
        XCTAssertEqual(try midX(of: "Row 0", in: strip), dock, accuracy: 0.5)
        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        XCTAssertEqual(selected, [rows[0].id])
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
    }

    func testAClampUnderRestingFingersSlides() throws {
        let strip = makeStrip()
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Frames slide only where they can be seen.
        strip.window?.orderFront(nil)
        strip.haptics = RecordingHaptics()
        let rows = makeRows(20)
        // Another page may follow the last clip there is, so the film keeps it in the middle.
        strip.show(rows, selection: rows[19].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   oldestIsLoaded: false)
        // The fingers carry the selection a third of a step toward newer clips, and the film with it, and rest there.
        strip.scrollWheel(with: try swipe(dx: 10, phase: .began, at: 1.0))
        CATransaction.flush()
        let carried = try drawnMidX(of: "Row 19", in: strip)
        XCTAssertEqual(carried, centre + metrics.step / 3, accuracy: 0.5)

        // Time stands still from here, so the slide stays at its beginning.
        content.layer?.speed = 0
        // The last page brings nothing more: the last clip is the oldest, and the film comes to rest with it at the
        // right dock, where the fingers carry the selection along the film instead. The film slides there under the
        // resting fingers rather than jumping, so the clip is still drawn where they carried it.
        strip.show(rows, selection: rows[19].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        CATransaction.flush()
        XCTAssertEqual(try rect(titled: "Row 19", in: strip).maxX, metrics.bandWidth - metrics.dockInset, accuracy: 0.5)
        XCTAssertEqual(try drawnMidX(of: "Row 19", in: strip), carried, accuracy: 0.5)
        // Their push was measured again from the film's new place, so their next event moves nothing.
        strip.scrollWheel(with: try swipe(dx: 0, phase: .mayBegin, at: 1.1))
        CATransaction.flush()
        XCTAssertEqual(try drawnMidX(of: "Row 19", in: strip), carried, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.2))
    }

    func testAScanFinishingUnderTheFingersSlides() throws {
        let strip = makeStrip()
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Frames slide only where they can be seen.
        strip.window?.orderFront(nil)
        strip.haptics = RecordingHaptics()
        let rows = makeRows(3)
        // A scan still under way has found two clips. More may follow, so the two rest at the left dock.
        strip.show(Array(rows[...1]), selection: rows[0].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames(), oldestIsLoaded: false)
        // The fingers push past the newest clip, stretching the end, and rest there.
        strip.scrollWheel(with: try swipe(dx: 40, phase: .began, at: 1.0))
        CATransaction.flush()
        let stretched = try drawnMidX(of: "Row 0", in: strip)
        XCTAssertEqual(stretched, dock + 12, accuracy: 0.5)

        // Time stands still from here, so the slide stays at its beginning.
        content.layer?.speed = 0
        // The scan ends with a third clip, and the three, all there is, are centred as a group. The film slides there
        // under the resting fingers rather than jumping, and keeps their stretch.
        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        CATransaction.flush()
        let group = 3 * metrics.step - metrics.gap
        XCTAssertEqual(try rect(titled: "Row 0", in: strip).minX, (metrics.bandWidth - group) / 2 + 12, accuracy: 0.5)
        XCTAssertEqual(try drawnMidX(of: "Row 0", in: strip), stretched, accuracy: 0.5)
        // The stretch was kept for the film's new place, so the fingers' next event moves nothing.
        strip.scrollWheel(with: try swipe(dx: 0, phase: .mayBegin, at: 1.1))
        CATransaction.flush()
        XCTAssertEqual(try drawnMidX(of: "Row 0", in: strip), stretched, accuracy: 0.5)
        // As they lift, the film's own place is its resting one at once, and the stretch springs back from where it is
        // drawn: still there while time stands still.
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.2))
        CATransaction.flush()
        XCTAssertEqual(try XCTUnwrap(strip.subviews.first).frame.minX, 0, accuracy: 0.5)
        XCTAssertEqual(try drawnMidX(of: "Row 0", in: strip), stretched, accuracy: 0.5)
    }

    func testAClipArrivingUnderTheFingersSlides() throws {
        let strip = makeStrip()
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Frames slide only where they can be seen.
        strip.window?.orderFront(nil)
        strip.haptics = RecordingHaptics()
        let rows = makeRows(20)
        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        // The fingers push past the newest clip, stretching the end, and rest there.
        strip.scrollWheel(with: try swipe(dx: 40, phase: .began, at: 1.0))
        CATransaction.flush()
        let stretched = try drawnMidX(of: "Row 0", in: strip)
        XCTAssertEqual(stretched, dock + 12, accuracy: 0.5)

        // Time stands still from here, so the slide stays at its beginning.
        content.layer?.speed = 0
        // A newer clip arrives at the dock, and the selected clip's place moves a step along the film. The change
        // starts the fingers afresh, so their stretch goes with it; the film slides from where the clip was drawn
        // rather than jumping.
        strip.show([makeRow(title: "Row new")] + rows, selection: rows[0].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        CATransaction.flush()
        XCTAssertEqual(try midX(of: "Row 0", in: strip), dock + metrics.step, accuracy: 0.5)
        XCTAssertEqual(try drawnMidX(of: "Row 0", in: strip), stretched, accuracy: 0.5)
        // The fingers' next event, still resting, moves nothing.
        strip.scrollWheel(with: try swipe(dx: 0, phase: .mayBegin, at: 1.1))
        CATransaction.flush()
        XCTAssertEqual(try drawnMidX(of: "Row 0", in: strip), stretched, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.2))
    }

    func testAClipArrivingBeforeACentredSelectionMovesNothing() throws {
        let strip = makeStrip()
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Frames slide only where they can be seen.
        strip.window?.orderFront(nil)
        let rows = makeRows(20)
        strip.show(rows, selection: rows[8].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // Time stands still from here, so a slide would stay at its beginning.
        content.layer?.speed = 0
        // A new clip arrives before all the others, and the selected one becomes the tenth. Every clip on screen
        // keeps its place, so nothing slides: the selected clip rests and is drawn in the middle.
        strip.show([makeRow(title: "Row new")] + rows, selection: rows[8].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        CATransaction.flush()
        XCTAssertEqual(try midX(of: "Row 8", in: strip), centre, accuracy: 0.5)
        XCTAssertEqual(try drawnMidX(of: "Row 8", in: strip), centre, accuracy: 0.5)
    }

    func testAClipArrivingBeforeADockedSelectionSlidesItAlong() throws {
        let strip = makeStrip()
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Frames slide only where they can be seen.
        strip.window?.orderFront(nil)
        let rows = makeRows(20)
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let before = try midX(of: "Row 2", in: strip)

        // Time stands still from here, so the slide stays at its beginning.
        content.layer?.speed = 0
        // A new clip arrives at the dock, and along the docked film the selected clip's place moves a step right.
        // It slides there from where it was rather than jumping: it is still drawn where it stood.
        strip.show([makeRow(title: "Row new")] + rows, selection: rows[2].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        CATransaction.flush()
        XCTAssertEqual(try midX(of: "Row 2", in: strip), before + metrics.step, accuracy: 0.5)
        XCTAssertEqual(try drawnMidX(of: "Row 2", in: strip), before, accuracy: 0.5)
    }

    func testAWheelTurnedRightMovesOneClipOlder() throws {
        let strip = makeStrip()
        var commands: [QuickAccessCommand] = []
        strip.onCommand = { commands.append($0) }
        let rows = makeRows(5)
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // A notch to the right shows content further right, which is older; one to the left comes back.
        strip.scrollWheel(with: try wheel(dx: -1, at: 1.0))
        XCTAssertEqual(commands, [.move(1)])
        strip.scrollWheel(with: try wheel(dx: 1, at: 1.1))
        XCTAssertEqual(commands, [.move(1), .move(-1)])
    }

    func testASlideKeepsTheFramesItPassesUntilItSettles() async throws {
        let strip = makeStrip()
        strip.haptics = RecordingHaptics()
        // Frames slide only where they can be seen.
        strip.window?.orderFront(nil)
        var reports: [[ContentRef]] = []
        strip.onVisibleRefsChanged = { refs, _ in reports.append(refs) }
        let rows = makeRows(40)
        strip.show(rows, selection: rows[20].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // The frame four steps older is selected and slides from where it was drawn to the middle.
        strip.show(rows, selection: rows[24].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        XCTAssertEqual(try midX(of: "Row 24", in: strip), centre, accuracy: 0.5)
        // The frames it passes on the newer side stay while they slide out past the end.
        XCTAssertEqual(Set(drawings(in: strip).compactMap(title(of:))), Set((15...29).map { "Row \($0)" }))
        // Only the rows framed where the film now rests are asked for their details.
        XCTAssertEqual(Set(try XCTUnwrap(reports.last)), Set(rows[19...29].map(\.ref)))
        // Once the slide has settled only the frames on screen and the spares are left.
        let settled = Set((19...29).map { "Row \($0)" })
        try await waitUntil { Set(self.drawings(in: strip).compactMap(self.title(of:))) == settled }

        // A step the fingers take follows them instead of sliding, so nothing is kept. The panel shows the step in the
        // same turn as the swipe that asked for it.
        var selected = 24
        strip.onCommand = { [unowned strip, metrics = self.metrics] command in
            guard case .move(let offset) = command else { return }
            selected += offset
            strip.show(rows, selection: rows[selected].id, details: [:], metrics: metrics,
                       applicationNames: ApplicationNames())
        }
        strip.scrollWheel(with: try swipe(dx: -30, phase: .began, at: 1.0))
        XCTAssertEqual(selected, 25)
        XCTAssertEqual(Set(drawings(in: strip).compactMap(title(of:))), Set((20...30).map { "Row \($0)" }))
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
    }

    func testInMidSlideThePointerFindsTheFrameWhereItIsDrawn() throws {
        let strip = makeStrip()
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Frames slide only where they can be seen.
        strip.window?.orderFront(nil)
        var selected: [QuickAccessRow.ID] = []
        var menus: [QuickAccessRow.ID] = []
        strip.onSelect = { selected.append($0) }
        strip.onContextMenu = { menus.append($0); return nil }
        let rows = makeRows(40)
        strip.show(rows, selection: rows[20].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let before = try rect(titled: "Row 19", in: strip)
        let point = NSPoint(x: before.midX, y: before.midY)

        // Time stands still from here, so the slide the next selection starts stays at its beginning, with
        // every frame still drawn where it was.
        content.layer?.speed = 0
        strip.show(rows, selection: rows[24].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        CATransaction.flush()
        // By the places the frames are sliding to, another clip already lies under the pointer.
        XCTAssertEqual(try midX(of: "Row 23", in: strip), point.x, accuracy: 0.5)
        // ⌘K opens its actions beside the selected clip where it comes to rest, not where it is drawn: the menu does
        // not follow the film, so it would cover the clip once the slide settles.
        XCTAssertEqual(try XCTUnwrap(strip.selectionAnchorFrame).midX, try midX(of: "Row 24", in: strip), accuracy: 0.5)

        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        _ = strip.menu(for: try mouse(.rightMouseDown, at: point, in: strip))

        XCTAssertEqual(selected, [rows[19].id])
        XCTAssertEqual(menus, [rows[19].id])

        // A new selection before the first slide has moved takes over from where the frames are drawn: the
        // springs add up, so the same clip stays under the pointer.
        strip.show(rows, selection: rows[25].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        CATransaction.flush()
        strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: strip))
        XCTAssertEqual(selected, [rows[19].id, rows[19].id])
    }

    func testStackedSlidesKeepTheSweepFramed() throws {
        let rows = makeRows(40)
        // Selects each clip in turn after the first, 30 ms apart, in a strip on screen whose time stands still once the
        // first is shown. No slide has got anywhere when the next one starts, as when steps come faster than the
        // springs move, such as from a flicked wheel; the 30 ms waits do not move them on. Every clip drawn in the band
        // must have its frame. Returns how far the springs, added up, draw the film from its place.
        func select(_ first: Int, then others: [Int]) throws -> CGFloat {
            let strip = makeStrip()
            let content = try XCTUnwrap(strip.superview)
            content.wantsLayer = true
            strip.window?.orderFront(nil)
            strip.show(rows, selection: rows[first].id, details: [:], metrics: metrics,
                       applicationNames: ApplicationNames())
            content.layer?.speed = 0
            for index in others {
                strip.show(rows, selection: rows[index].id, details: [:], metrics: metrics,
                           applicationNames: ApplicationNames())
                CATransaction.flush()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
            }
            let film = try XCTUnwrap(strip.subviews.first?.layer)
            let offset = try XCTUnwrap(film.presentation()).position.x - film.position.x
            let framed = Set(drawings(in: strip).compactMap(title(of:)))
            let last = try XCTUnwrap(others.last)
            let selected = try rect(titled: "Row \(last)", in: strip)
            let band = strip.bounds.insetBy(dx: (strip.bounds.width - metrics.bandWidth) / 2, dy: 0)
            for index in rows.indices {
                let drawn = selected.offsetBy(dx: CGFloat(index - last) * metrics.step + offset, dy: 0)
                guard drawn.intersects(band) else { continue }
                XCTAssertTrue(framed.contains("Row \(index)"), "Row \(index) is drawn in the band without a frame")
            }
            return offset
        }

        // Three steps toward older clips in the middle of the film: the film is still drawn where it was before the
        // first, three steps from its place.
        XCTAssertEqual(try select(20, then: [21, 22, 23]), 3 * metrics.step, accuracy: 0.5)
        // Three steps toward newer clips into the dock. The last walks the selection along the docked film and moves
        // nothing itself, while the springs before it still draw the film where it was at the sixth clip.
        let sixth = centre - metrics.frameSize.width / 2 - 5 * metrics.step
        XCTAssertEqual(try select(5, then: [4, 3, 2]), sixth - metrics.dockInset, accuracy: 0.5)
    }

    func testAnotherListsRowsTakeThePlaceWithoutSliding() throws {
        let strip = makeStrip()
        strip.haptics = RecordingHaptics()
        // On screen, where the frames would otherwise slide.
        strip.window?.orderFront(nil)
        let film = try XCTUnwrap(strip.subviews.first?.layer)
        let rows = makeRows(20)
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(film.animationKeys() ?? [], [])
        // Another list holds the selected clip at another place: its rows replace these where they stand, as the
        // panel fades them in.
        let other = [makeRow(title: "Row new")] + rows
        strip.show(other, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   slides: false)
        XCTAssertEqual(film.animationKeys() ?? [], [])
        XCTAssertEqual(try midX(of: "Row 2", in: strip), dock + 3 * metrics.step, accuracy: 0.5)
        // The same change within one list slides.
        strip.show([makeRow(title: "Row newer")] + other, selection: rows[2].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        XCTAssertFalse((film.animationKeys() ?? []).isEmpty)
    }

    func testReduceMotionStopsEverySlide() throws {
        let strip = makeStrip()
        strip.reducesMotion = { true }
        strip.haptics = RecordingHaptics()
        // On screen, where the frames would otherwise slide.
        strip.window?.orderFront(nil)
        let film = try XCTUnwrap(strip.subviews.first?.layer)
        let rows = makeRows(20)
        strip.show(rows, selection: rows[18].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   oldestIsLoaded: false)

        // A step goes straight to its place.
        strip.show(rows, selection: rows[19].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   oldestIsLoaded: false)
        XCTAssertEqual(film.animationKeys() ?? [], [], "A step")
        XCTAssertEqual(try midX(of: "Row 19", in: strip), centre, accuracy: 0.5)
        // So does the film when the last clip turns out to be the oldest and it comes to rest at the right dock.
        strip.show(rows, selection: rows[19].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(film.animationKeys() ?? [], [], "A clamp")
        XCTAssertEqual(try rect(titled: "Row 19", in: strip).maxX, metrics.bandWidth - metrics.dockInset, accuracy: 0.5)
        // And under the fingers. While another page may follow the last clip, they stretch its end; the page brings
        // nothing, so the film comes to rest at the right dock beneath them, and they lift. Neither the change of rest
        // nor the stretch going back slides.
        strip.show(rows, selection: rows[19].id, details: [:], metrics: metrics, applicationNames: ApplicationNames(),
                   oldestIsLoaded: false)
        strip.scrollWheel(with: try swipe(dx: -40, phase: .began, at: 1.0))
        strip.show(rows, selection: rows[19].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
        XCTAssertEqual(film.animationKeys() ?? [], [], "Under the fingers")
        XCTAssertEqual(try rect(titled: "Row 19", in: strip).maxX, metrics.bandWidth - metrics.dockInset, accuracy: 0.5)
        // And a selected clip at the dock whose place moves along the film as a newer clip arrives before it.
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let arrived = [makeRow(title: "Row new")] + rows
        strip.show(arrived, selection: rows[2].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        XCTAssertEqual(film.animationKeys() ?? [], [], "An arrival")
        XCTAssertEqual(try midX(of: "Row 2", in: strip), dock + 3 * metrics.step, accuracy: 0.5)

        // Without Reduce Motion the next arrival slides.
        strip.reducesMotion = { false }
        strip.show([makeRow(title: "Row newer")] + arrived, selection: rows[2].id, details: [:], metrics: metrics,
                   applicationNames: ApplicationNames())
        XCTAssertFalse((film.animationKeys() ?? []).isEmpty)
    }

    func testKeysFollowThePanelAndTheRestAreDroppedSilently() throws {
        let strip = makeStrip()
        let parent = try XCTUnwrap(strip.superview as? KeyRecordingView)
        var commands: [QuickAccessCommand] = []
        strip.onCommand = { commands.append($0) }
        let rows = makeRows(3)
        strip.show(rows, selection: rows[1].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        // Up goes back to the search field, whatever the query holds.
        strip.keyDown(with: try key(kVK_UpArrow, "\u{F700}"))
        strip.queryIsEmpty = false
        strip.keyDown(with: try key(kVK_UpArrow, "\u{F700}"))
        strip.keyDown(with: try key(kVK_Escape, "\u{1B}"))
        XCTAssertEqual(commands, [.focusSearchField, .focusSearchField, .escape])

        // Down, Delete and shortcuts mean nothing here: no command, and not passed on to end in an alert.
        strip.keyDown(with: try key(kVK_DownArrow, "\u{F701}"))
        strip.keyDown(with: try key(kVK_Delete, "\u{7F}"))
        strip.keyDown(with: try key(kVK_ANSI_C, "c", modifiers: .command))
        XCTAssertEqual(commands, [.focusSearchField, .focusSearchField, .escape])
        XCTAssertEqual(parent.keys, 0)
    }

    func testContextMenuIsForTheFrameUnderThePointer() throws {
        let strip = makeStrip()
        let rows = makeRows(4)
        let menu = NSMenu(title: "Actions")
        var asked: [QuickAccessRow.ID] = []
        var selected: [QuickAccessRow.ID] = []
        strip.onContextMenu = { asked.append($0); return menu }
        strip.onSelect = { selected.append($0) }
        strip.show(rows, selection: rows[0].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        let target = try rect(titled: "Row 2", in: strip)

        let shown = strip.menu(for: try mouse(.rightMouseDown, at: NSPoint(x: target.midX, y: target.midY), in: strip))

        XCTAssertTrue(shown === menu)
        XCTAssertEqual(asked, [rows[2].id])
        XCTAssertEqual(selected, [])
        // Between two frames there is nothing to act on.
        let gap = NSPoint(x: target.maxX + metrics.gap / 2, y: target.midY)
        XCTAssertNil(strip.menu(for: try mouse(.rightMouseDown, at: gap, in: strip)))
        XCTAssertEqual(asked, [rows[2].id])
    }

    func testAClipInBothWingsGetsAFrameInEach() throws {
        let strip = makeStrip()
        let shared = makeRow(title: "Shared")
        let rows = [frequent(shared, uses: 3), makeRow(title: "Row 1"), shared]
        var asked: [QuickAccessRow.ID] = []
        var menus: [QuickAccessRow.ID] = []
        var reports: [(refs: [ContentRef], lastOnScreen: Int)] = []
        strip.onSelect = { asked.append($0) }
        strip.onContextMenu = { menus.append($0); return nil }
        strip.onVisibleRefsChanged = { reports.append(($0, $1)) }
        strip.show(rows, selection: rows[1].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())

        let copies = drawings(in: strip).filter { title(of: $0) == "Shared" }
            .sorted { rect(of: $0, in: strip).minX < rect(of: $1, in: strip).minX }
        XCTAssertEqual(copies.count, 2)
        guard copies.count == 2 else { return }
        let centres = copies.map { NSPoint(x: rect(of: $0, in: strip).midX, y: rect(of: $0, in: strip).midY) }
        // The clip's details are asked for once, the selected clip's first.
        XCTAssertEqual(try XCTUnwrap(reports.last).refs, [rows[1].ref, shared.ref])

        // A click or a right-click on either copy asks for that copy.
        strip.mouseDown(with: try mouse(.leftMouseDown, at: centres[0], in: strip))
        XCTAssertEqual(asked.last, rows[0].id)
        strip.mouseDown(with: try mouse(.leftMouseDown, at: centres[1], in: strip))
        XCTAssertEqual(asked.last, rows[2].id)
        _ = strip.menu(for: try mouse(.rightMouseDown, at: centres[0], in: strip))
        _ = strip.menu(for: try mouse(.rightMouseDown, at: centres[1], in: strip))
        XCTAssertEqual(menus, [rows[0].id, rows[2].id])
        // The pointer washes the copy under it alone.
        let washed = { (drawing: NSView) in drawing.superview?.subviews.first { $0 !== drawing }?.isHidden == false }
        strip.mouseMoved(with: try mouse(.mouseMoved, at: centres[0], in: strip))
        XCTAssertEqual(copies.map(washed), [true, false])

        // Only the selected copy is ringed, ⌘K's menu goes beside it, and the clip's details are still asked for once.
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(drawings(in: strip).filter { $0.rootView.isSelected }.map { rect(of: $0, in: strip) },
                       [rect(of: copies[1], in: strip)])
        XCTAssertEqual(try XCTUnwrap(strip.selectionAnchorFrame).midX, rect(of: copies[1], in: strip).midX,
                       accuracy: 0.5)
        let report = try XCTUnwrap(reports.last)
        XCTAssertEqual(Set(report.refs).count, report.refs.count)
        XCTAssertEqual(report.refs, [shared.ref, rows[1].ref])
    }

    // MARK: The frequent wing

    func testTheWingSitsLeftOfTheDividerWithTheNewestClipInTheMiddle() throws {
        let strip = makeStrip(medium)
        let rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())

        // The newest clip, selected, is in the middle, and the three most used stand to its left past a gap a third of
        // a card wider than the others. The divider's line is in the middle of that gap, as tall as the cards and
        // level with them.
        XCTAssertEqual(try midX(of: "Row 0", in: strip), 688, accuracy: 0.5)
        XCTAssertEqual(try rect(titled: "Row 0", in: strip).minX - rect(titled: "Freq 2", in: strip).maxX, 90,
                       accuracy: 0.5)
        XCTAssertFalse(try dividerView(in: strip).isHidden)
        let divider = try dividerRect(in: strip)
        XCTAssertEqual(divider.midX, 529, accuracy: 0.5)
        XCTAssertEqual(divider.width, 1)
        XCTAssertEqual(divider.height, 250)
        XCTAssertEqual(divider.minY, try rect(titled: "Row 0", in: strip).minY, accuracy: 0.5)
        // ⌘K's menu goes beside the selected clip.
        XCTAssertEqual(strip.selectionAnchorFrame, try rect(titled: "Row 0", in: strip))

        // Without frequent rows the strip is as it was: the newest docked at the dock inset, and no divider.
        let plain = makeRows(20)
        strip.show(plain, selection: plain[0].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertEqual(try rect(titled: "Row 0", in: strip).minX, medium.dockInset, accuracy: 0.5)
        XCTAssertTrue(try dividerView(in: strip).isHidden)
    }

    func testWithTheSelectionGoneTheMenuAnchorsAtTheSlotBesideTheDivider() throws {
        let strip = makeStrip(medium)
        let rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: nil, details: [:], metrics: medium, applicationNames: ApplicationNames())

        // The empty slot stands in the middle, where the newest clip rests as the strip opens: past the divider, with
        // the most used clip to its left and the newest a step to its right. ⌘K's menu goes there.
        let anchor = try XCTUnwrap(strip.selectionAnchorFrame)
        let mostUsed = try rect(titled: "Freq 2", in: strip)
        let newest = try rect(titled: "Row 0", in: strip)
        XCTAssertEqual(anchor.midX, 688, accuracy: 0.5)
        XCTAssertEqual(anchor.minX - mostUsed.maxX, medium.gap + medium.dividerExtra, accuracy: 0.5)
        XCTAssertEqual(newest.minX - anchor.maxX, medium.gap, accuracy: 0.5)
        XCTAssertEqual(anchor.size, medium.frameSize)
        XCTAssertEqual(anchor.minY, newest.minY, accuracy: 0.5)
        // Nothing covers the slot, and the divider stays where it stands as the strip opens.
        XCTAssertFalse(drawings(in: strip).contains {
            rect(of: $0, in: strip).intersects(anchor.insetBy(dx: 1, dy: 1))
        })
        XCTAssertFalse(try dividerView(in: strip).isHidden)
        XCTAssertEqual(try dividerRect(in: strip).midX, 529, accuracy: 0.5)
    }

    func testLeavingTheSlotBesideTheDividerKeepsEveryFrameWhereItIsDrawn() throws {
        // A strip on screen with the selection gone, the slot in the middle, and time standing still once a row is
        // chosen, so the slide stays at its beginning. Returns where the frames and the divider are drawn as the slot
        // goes, and before.
        func leave(to index: Int) throws -> (strip: QuickAccessStripView, rows: [QuickAccessRow],
                                             before: [String: CGFloat], drawn: [String: CGFloat], lineBefore: CGFloat,
                                             line: CGFloat) {
            let strip = makeStrip(medium)
            let content = try XCTUnwrap(strip.superview)
            content.wantsLayer = true
            strip.window?.orderFront(nil)
            let rows = makeWing(frequent: 3, recent: 20)
            strip.show(rows, selection: nil, details: [:], metrics: medium, applicationNames: ApplicationNames())
            CATransaction.flush()
            let titles = ["Freq 1", "Freq 2", "Row 0", "Row 1", "Row 2"]
            let before = try Dictionary(uniqueKeysWithValues: titles.map { ($0, try drawnMidX(of: $0, in: strip)) })
            let lineBefore = try drawnDividerMidX(in: strip)
            content.layer?.speed = 0
            strip.show(rows, selection: rows[index].id, details: [:], metrics: medium,
                       applicationNames: ApplicationNames())
            CATransaction.flush()
            let drawn = try Dictionary(uniqueKeysWithValues: titles.map { ($0, try drawnMidX(of: $0, in: strip)) })
            return (strip, rows, before, drawn, lineBefore, try drawnDividerMidX(in: strip))
        }

        // → chooses the newest clip, which comes to rest in the slot's place, the recent clips after it a step left.
        // The frequent clips and the divider rest where they were. Every frame starts out where it was drawn, whichever
        // side of the slot it is on, and so does the divider.
        let right = try leave(to: 3)
        XCTAssertEqual(try midX(of: "Row 0", in: right.strip), 688, accuracy: 0.5)
        XCTAssertEqual(try midX(of: "Freq 2", in: right.strip), try XCTUnwrap(right.before["Freq 2"]), accuracy: 0.5)
        for (title, place) in right.before {
            XCTAssertEqual(try XCTUnwrap(right.drawn[title]), place, accuracy: 0.5, "→: \(title)")
        }
        XCTAssertEqual(right.line, right.lineBefore, accuracy: 0.5, "→: the divider")
        // The pointer finds a frequent clip where it is drawn, while the slide has not begun.
        var asked: [QuickAccessRow.ID] = []
        right.strip.onSelect = { asked.append($0) }
        let point = NSPoint(x: try XCTUnwrap(right.before["Freq 1"]),
                            y: try rect(titled: "Freq 1", in: right.strip).midY)
        right.strip.mouseDown(with: try mouse(.leftMouseDown, at: point, in: right.strip))
        XCTAssertEqual(asked, [right.rows[1].id])

        // ← chooses the most used clip. Three frequent clips are too few to bring it to the middle, so the film comes to
        // rest at the left dock, 248 right of where it lay, and the recent clips only 6, since the slot goes from
        // between them. Again nothing jumps.
        let left = try leave(to: 2)
        XCTAssertEqual(try rect(titled: "Freq 0", in: left.strip).minX, medium.dockInset, accuracy: 0.5)
        XCTAssertEqual(try midX(of: "Freq 2", in: left.strip) - (try XCTUnwrap(left.before["Freq 2"])), 248,
                       accuracy: 0.5)
        XCTAssertEqual(try midX(of: "Row 0", in: left.strip) - (try XCTUnwrap(left.before["Row 0"])), 6,
                       accuracy: 0.5)
        for (title, place) in left.before {
            XCTAssertEqual(try XCTUnwrap(left.drawn[title]), place, accuracy: 0.5, "←: \(title)")
        }
        XCTAssertEqual(left.line, left.lineBefore, accuracy: 0.5, "←: the divider")
    }

    func testANewListShownFromTheSlotSpringsNoFrameOnItsOwn() throws {
        // A new query, a type filter or Escape lists new rows and selects the first of them in the same turn, while the
        // selection is gone and its slot stands between the wings. The slot belongs to the rows it opened in, so this
        // closes none: no frame springs on its own, nor does the divider, whatever the film does.
        let rows = makeWing(frequent: 3, recent: 20)
        let cases: [(name: String, rows: [QuickAccessRow], selected: Int)] = [
            // A query: its results alone, the first of them a clip framed before.
            ("query", [rows[4]] + Array(rows[5...]) + [rows[3]], 0),
            // A type filter: the same wing, and fewer recent rows after it, the first of them framed before.
            ("filter", Array(rows[0..<3]) + [rows[5], rows[6], rows[8]] + Array(rows[10...]), 3),
        ]
        for (name, next, selected) in cases {
            let strip = makeStrip(medium)
            let content = try XCTUnwrap(strip.superview)
            content.wantsLayer = true
            strip.window?.orderFront(nil)
            strip.show(rows, selection: nil, details: [:], metrics: medium, applicationNames: ApplicationNames())
            CATransaction.flush()
            // Time stands still from here, so any spring stays at its beginning.
            content.layer?.speed = 0
            strip.show(next, selection: next[selected].id, details: [:], metrics: medium,
                       applicationNames: ApplicationNames())
            CATransaction.flush()
            let sprung = drawings(in: strip).filter { $0.superview?.layer?.animationKeys()?.isEmpty == false }
            XCTAssertEqual(sprung.compactMap(title(of:)), [], name)
            XCTAssertEqual(try XCTUnwrap(dividerView(in: strip).layer).animationKeys() ?? [], [], name)
        }
    }

    func testLeavingTheSlotAgainstTheOldestEndKeepsTheIconsWithTheDivider() throws {
        // Four frequent clips and two recent ones: the film rests against its oldest end with the slot and without it,
        // so → leaves the newest clip where it stands and the film does not slide. The slot closes as the wing and the
        // divider step right instead, each springing from where it was drawn, and the icons beside the divider spring
        // with it.
        let strip = makeStrip(medium)
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        strip.window?.orderFront(nil)
        let frequentLabel = try sectionLabel("QuickAccessFrequentLabel", of: strip)
        let recentLabel = try sectionLabel("QuickAccessRecentLabel", of: strip)
        let rows = makeWing(frequent: 4, recent: 2)
        strip.show(rows, selection: nil, details: [:], metrics: medium, applicationNames: ApplicationNames())
        CATransaction.flush()
        let newest = try midX(of: "Row 0", in: strip)
        XCTAssertEqual(try dividerRect(in: strip).midX, 599, accuracy: 0.5)

        // Time stands still from here, so the springs stay at their beginning.
        content.layer?.speed = 0
        strip.show(rows, selection: rows[4].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        CATransaction.flush()
        // The newest clip rests where it stood. The divider's place is a step right, at 841, but it is still drawn at
        // 599, and each icon is drawn 8 from the line where the line is drawn.
        XCTAssertEqual(try midX(of: "Row 0", in: strip), newest, accuracy: 0.5)
        XCTAssertEqual(try dividerRect(in: strip).midX, 841, accuracy: 0.5)
        let line = try drawnDividerMidX(in: strip)
        XCTAssertEqual(line, 599, accuracy: 0.5)
        XCTAssertFalse(frequentLabel.isHidden)
        XCTAssertFalse(recentLabel.isHidden)
        XCTAssertEqual(try drawnMinX(of: frequentLabel) + frequentLabel.frame.width, line - 8, accuracy: 0.5)
        XCTAssertEqual(try drawnMinX(of: recentLabel), line + 8, accuracy: 0.5)
    }

    func testFromTheSlotBesideTheDividerTheFingersStepIntoEitherWing() throws {
        // With the selection gone the fingers can carry it either way from the slot: toward newer clips into the
        // frequent wing, as well as toward older ones.
        for (dx, step) in [(30, -1), (-30, 1)] as [(Int32, Int)] {
            let strip = makeStrip(medium)
            strip.haptics = RecordingHaptics()
            var asked: [QuickAccessCommand] = []
            strip.onCommand = { asked.append($0) }
            let rows = makeWing(frequent: 3, recent: 20)
            strip.show(rows, selection: nil, details: [:], metrics: medium, applicationNames: ApplicationNames())
            strip.scrollWheel(with: try swipe(dx: dx, phase: .began, at: 1.0))
            strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
            XCTAssertEqual(asked, [.move(step)], "\(dx)")
        }
    }

    func testSectionLabelsFollowTheDividerAndStickAtTheEnds() throws {
        let strip = makeStrip(medium)
        strip.haptics = RecordingHaptics()
        let frequentLabel = try sectionLabel("QuickAccessFrequentLabel", of: strip)
        let recentLabel = try sectionLabel("QuickAccessRecentLabel", of: strip)
        let rows = makeWing(frequent: 3, recent: 20)

        // Row 0 selected: "Frequent" ends 8 short of the divider at 529 and "Recent" starts 8 past it, both below the
        // cards.
        strip.show(rows, selection: rows[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertFalse(frequentLabel.isHidden)
        XCTAssertFalse(recentLabel.isHidden)
        XCTAssertEqual(frequentLabel.frame.maxX, 521, accuracy: 0.5)
        XCTAssertEqual(recentLabel.frame.minX, 537, accuracy: 0.5)
        XCTAssertGreaterThan(frequentLabel.frame.width, 0)
        // The fingers carry them as they carry the film: four tenths of a step toward older clips moves both 96.8 left,
        // and lifting brings them back.
        strip.scrollWheel(with: try swipe(dx: -12, phase: .began, at: 1.0))
        XCTAssertEqual(frequentLabel.frame.maxX, 521 - 96.8, accuracy: 0.5)
        XCTAssertEqual(recentLabel.frame.minX, 537 - 96.8, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
        XCTAssertEqual(recentLabel.frame.minX, 537, accuracy: 0.5)

        // Row 2 selected: the divider rests at 45, left of the right edge "Frequent" has where it stops, 42 in from the
        // left end. The divider has passed it, so it goes, and stays out of the band's rounded corner; "Recent" stands
        // 8 past the divider.
        strip.show(rows, selection: rows[5].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertTrue(frequentLabel.isHidden)
        XCTAssertFalse(recentLabel.isHidden)
        XCTAssertEqual(recentLabel.frame.minX, 53, accuracy: 0.5)
        // The mirror at the right end (six frequent clips, Freq 3 selected): the divider rests 45 short of the right
        // end, and "Recent" goes.
        let six = makeWing(frequent: 6, recent: 20)
        strip.show(six, selection: six[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertTrue(recentLabel.isHidden)
        XCTAssertFalse(frequentLabel.isHidden)
        XCTAssertEqual(frequentLabel.frame.maxX, medium.bandWidth - 45 - 8, accuracy: 0.5)

        // Row 10 selected: the divider has gone off the left end, so "Recent" rests 42 in from the left end, clear of
        // the band's rounded corner, and "Frequent" goes.
        strip.show(rows, selection: rows[13].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertEqual(recentLabel.frame.minX, StripLayout.sectionLabelPinInset, accuracy: 0.5)
        XCTAssertFalse(recentLabel.isHidden)
        XCTAssertTrue(frequentLabel.isHidden)

        // 20 frequent + 20 recent, Freq 0 selected: the divider is off the right end, so "Frequent" ends 42 in from the
        // right end and "Recent" goes.
        let wide = makeWing(frequent: 20, recent: 20)
        strip.show(wide, selection: wide[0].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertEqual(frequentLabel.frame.maxX, medium.bandWidth - StripLayout.sectionLabelPinInset, accuracy: 0.5)
        XCTAssertFalse(frequentLabel.isHidden)
        XCTAssertTrue(recentLabel.isHidden)

        // Search results (no frequent rows): no labels, no divider.
        let results = makeRows(20)
        strip.show(results, selection: results[0].id, details: [:], metrics: medium,
                   applicationNames: ApplicationNames())
        XCTAssertTrue(frequentLabel.isHidden)
        XCTAssertTrue(recentLabel.isHidden)
        XCTAssertTrue(try dividerView(in: strip).isHidden)
    }

    func testAPinnedLabelStaysPutWhileTheFilmSlides() throws {
        let rows = makeWing(frequent: 3, recent: 20)
        let select = { (strip: QuickAccessStripView, index: Int) in
            strip.show(rows, selection: rows[index].id, details: [:], metrics: self.medium,
                       applicationNames: ApplicationNames())
        }

        // On screen, where the film slides. Row 0 → Row 1: the film slides, and both labels slide with it.
        let strip = makeStrip(medium)
        strip.window?.orderFront(nil)
        let frequent = try XCTUnwrap(sectionLabel("QuickAccessFrequentLabel", of: strip).layer)
        let recent = try XCTUnwrap(sectionLabel("QuickAccessRecentLabel", of: strip).layer)
        select(strip, 3)
        select(strip, 4)
        XCTAssertFalse(frequent.animationKeys()?.isEmpty ?? true)
        XCTAssertFalse(recent.animationKeys()?.isEmpty ?? true)

        // Row 10 → Row 11 (fresh strip): the film slides; "Recent", resting at the left end, does not, and "Frequent",
        // hidden before the slide, stays hidden through it.
        let pinned = makeStrip(medium)
        pinned.window?.orderFront(nil)
        let pinnedLabel = try sectionLabel("QuickAccessRecentLabel", of: pinned)
        select(pinned, 13)
        select(pinned, 14)
        XCTAssertFalse(try XCTUnwrap(pinned.subviews.first?.layer).animationKeys()?.isEmpty ?? true)
        XCTAssertEqual(try XCTUnwrap(pinnedLabel.layer).animationKeys() ?? [], [])
        XCTAssertEqual(pinnedLabel.frame.minX, StripLayout.sectionLabelPinInset, accuracy: 0.5)
        XCTAssertTrue(try sectionLabel("QuickAccessFrequentLabel", of: pinned).isHidden)
        // The same at the right end (fresh strip, 20 frequent clips, Freq 5 → Freq 6): the film slides; "Frequent",
        // resting at the right end, does not, and "Recent", hidden before the slide, stays hidden through it.
        let wide = makeWing(frequent: 20, recent: 20)
        let right = makeStrip(medium)
        right.window?.orderFront(nil)
        let rightLabel = try sectionLabel("QuickAccessFrequentLabel", of: right)
        for index in [5, 6] {
            right.show(wide, selection: wide[index].id, details: [:], metrics: medium,
                       applicationNames: ApplicationNames())
        }
        XCTAssertFalse(try XCTUnwrap(right.subviews.first?.layer).animationKeys()?.isEmpty ?? true)
        XCTAssertEqual(try XCTUnwrap(rightLabel.layer).animationKeys() ?? [], [])
        XCTAssertEqual(rightLabel.frame.maxX, medium.bandWidth - StripLayout.sectionLabelPinInset, accuracy: 0.5)
        XCTAssertTrue(try sectionLabel("QuickAccessRecentLabel", of: right).isHidden)
        // A step from Row 3 to Row 2 brings the divider back into the band, and the label leaves the end, sliding.
        // (Row 3 is too far from Row 11 to slide to, so nothing moves on the way there.)
        select(pinned, 6)
        XCTAssertEqual(try XCTUnwrap(pinnedLabel.layer).animationKeys() ?? [], [])
        select(pinned, 5)
        XCTAssertFalse(try XCTUnwrap(pinnedLabel.layer).animationKeys()?.isEmpty ?? true)

        // With Reduce Motion (fresh strip, Row 0 → Row 1) nothing slides.
        let still = makeStrip(medium)
        still.reducesMotion = { true }
        still.window?.orderFront(nil)
        let stillFrequent = try XCTUnwrap(sectionLabel("QuickAccessFrequentLabel", of: still).layer)
        let stillRecent = try XCTUnwrap(sectionLabel("QuickAccessRecentLabel", of: still).layer)
        select(still, 3)
        select(still, 4)
        XCTAssertEqual(stillFrequent.animationKeys() ?? [], [])
        XCTAssertEqual(stillRecent.animationKeys() ?? [], [])
        // Without it, the next step slides them.
        still.reducesMotion = { false }
        select(still, 5)
        XCTAssertFalse(stillFrequent.animationKeys()?.isEmpty ?? true)
        XCTAssertFalse(stillRecent.animationKeys()?.isEmpty ?? true)
    }

    func testALabelLeavingTheDockSlidesFromWhereItIsDrawn() throws {
        let strip = makeStrip(medium)
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Labels slide only where they can be seen.
        strip.window?.orderFront(nil)
        let frequentLabel = try sectionLabel("QuickAccessFrequentLabel", of: strip)
        let recentLabel = try sectionLabel("QuickAccessRecentLabel", of: strip)
        let rows = makeWing(frequent: 3, recent: 20)
        // Row 3 in the middle: the divider is at -197, off the left end, so "Recent" rests 42 in from the left end.
        strip.show(rows, selection: rows[6].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertEqual(recentLabel.frame.minX, StripLayout.sectionLabelPinInset, accuracy: 0.5)
        XCTAssertTrue(frequentLabel.isHidden)

        // Time stands still from here, so the slide stays at its beginning.
        content.layer?.speed = 0
        // Row 1: the film slides two steps right, which brings the divider back into the band at 287.
        strip.show(rows, selection: rows[4].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        CATransaction.flush()
        // "Recent" is bound for 295 but still drawn where it rested: it slides from where it is drawn, not with the
        // film.
        XCTAssertEqual(recentLabel.frame.minX, 295, accuracy: 0.5)
        XCTAssertEqual(try drawnMinX(of: recentLabel), StripLayout.sectionLabelPinInset, accuracy: 0.5)
        // "Frequent" comes in with the film, 8 short of the divider where it is drawn: two steps left of its place.
        let drawnDivider = try drawnDividerMidX(in: strip)
        XCTAssertEqual(drawnDivider, 287 - 2 * medium.step, accuracy: 0.5)
        XCTAssertFalse(frequentLabel.isHidden)
        XCTAssertEqual(try drawnMinX(of: frequentLabel) + frequentLabel.frame.width, drawnDivider - 8, accuracy: 0.5)
    }

    func testTheLabelsSpringBackWithTheFilmWhenTheFingersLift() throws {
        let strip = makeStrip(medium)
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Labels slide only where they can be seen.
        strip.window?.orderFront(nil)
        strip.haptics = RecordingHaptics()
        let recentLabel = try sectionLabel("QuickAccessRecentLabel", of: strip)
        let rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        // The fingers carry the film four tenths of a step toward older clips, and the label with it.
        strip.scrollWheel(with: try swipe(dx: -12, phase: .began, at: 1.0))
        XCTAssertEqual(recentLabel.frame.minX, 537 - 96.8, accuracy: 0.5)

        // Time stands still from here, so the spring back stays at its beginning.
        content.layer?.speed = 0
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
        CATransaction.flush()
        // The label's place is beside the resting divider again, but it is still drawn where the fingers left it.
        XCTAssertEqual(recentLabel.frame.minX, 537, accuracy: 0.5)
        XCTAssertEqual(try drawnMinX(of: recentLabel), 537 - 96.8, accuracy: 0.5)
    }

    func testAClipChosenUnderPushedFingersSlidesTheLabelsFromWhereTheyAreDrawn() throws {
        let strip = makeStrip(medium)
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Labels slide only where they can be seen.
        strip.window?.orderFront(nil)
        strip.haptics = RecordingHaptics()
        let recentLabel = try sectionLabel("QuickAccessRecentLabel", of: strip)
        let rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        // The fingers carry the film four tenths of a step toward older clips, and rest there.
        strip.scrollWheel(with: try swipe(dx: -12, phase: .began, at: 1.0))
        let pushed = recentLabel.frame.minX
        XCTAssertEqual(pushed, 537 - 96.8, accuracy: 0.5)

        // Time stands still from here, so the slide stays at its beginning.
        content.layer?.speed = 0
        // A key chooses Row 1, which starts the fingers afresh. The film slides from where they left it, and the label
        // from where it is drawn, not from where the film rested before they pushed it.
        strip.show(rows, selection: rows[4].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        CATransaction.flush()
        XCTAssertEqual(recentLabel.frame.minX, 295, accuracy: 0.5)
        XCTAssertEqual(try drawnMinX(of: recentLabel), pushed, accuracy: 0.5)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
    }

    func testAStepTheFingersCompleteAsTheyLiftKeepsTheLabelsWithTheFilm() throws {
        // The fingers carry the film six tenths of a step and lift, which completes the step: the panel shows it in the
        // same turn, while their push is still on the film, and the push then springs back. Returns the label's place
        // and where it is drawn as they lift, with time standing still, and where it was drawn before.
        func lift(frequent: Int, from start: Int, dx: Int32, label identifier: String) throws
            -> (place: NSRect, drawn: CGFloat, before: CGFloat, hidden: Bool) {
            let strip = makeStrip(medium)
            let content = try XCTUnwrap(strip.superview)
            content.wantsLayer = true
            // Labels slide only where they can be seen.
            strip.window?.orderFront(nil)
            strip.haptics = RecordingHaptics()
            let label = try sectionLabel(identifier, of: strip)
            let rows = makeWing(frequent: frequent, recent: 20)
            var selected = start
            strip.onCommand = { [unowned strip, medium = self.medium] command in
                guard case .move(let offset) = command else { return }
                selected += offset
                strip.show(rows, selection: rows[selected].id, details: [:], metrics: medium,
                           applicationNames: ApplicationNames())
            }
            strip.show(rows, selection: rows[start].id, details: [:], metrics: medium,
                       applicationNames: ApplicationNames())
            strip.scrollWheel(with: try swipe(dx: dx, phase: .began, at: 1.0))
            let before = try drawnMinX(of: label)
            // Time stands still from here, so the slide stays at its beginning.
            content.layer?.speed = 0
            strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
            CATransaction.flush()
            XCTAssertEqual(selected, start + (dx < 0 ? 1 : -1))
            return (label.frame, try drawnMinX(of: label), before, label.isHidden)
        }

        // Row 1 in the middle, the divider at 287, and a push toward older clips: the step to Row 2 rests the divider
        // at 45, past where "Frequent" stops. While the film slides the label stays beside the divider, bound for 8
        // short of it, and is still drawn where it was: no jump of a step.
        let frequent = try lift(frequent: 3, from: 4, dx: -18, label: "QuickAccessFrequentLabel")
        XCTAssertFalse(frequent.hidden)
        XCTAssertEqual(frequent.place.maxX, 37, accuracy: 0.5)
        XCTAssertEqual(frequent.drawn, frequent.before, accuracy: 0.5)
        // The mirror at the right end: Freq 4 of six in the middle, the divider at 1089, and a push toward newer clips:
        // the step to Freq 3 rests the divider at 1331, past where "Recent" stops, and while the film slides "Recent"
        // is bound for 1339, still drawn where it was.
        let recent = try lift(frequent: 6, from: 4, dx: 18, label: "QuickAccessRecentLabel")
        XCTAssertFalse(recent.hidden)
        XCTAssertEqual(recent.place.minX, 1339, accuracy: 0.5)
        XCTAssertEqual(recent.drawn, recent.before, accuracy: 0.5)
    }

    func testALabelLeavingWithTheFilmGoesOnlyOnceTheSlideSettles() async throws {
        // A key chooses the clip at `end` on a strip on screen, with time standing still from then on, so the slide
        // stays at its beginning. Returns the label and where it was drawn before.
        func press(frequent: Int, from start: Int, to end: Int, label identifier: String) throws
            -> (label: NSView, before: CGFloat) {
            let strip = makeStrip(medium)
            let content = try XCTUnwrap(strip.superview)
            content.wantsLayer = true
            strip.window?.orderFront(nil)
            let label = try sectionLabel(identifier, of: strip)
            let rows = makeWing(frequent: frequent, recent: 20)
            strip.show(rows, selection: rows[start].id, details: [:], metrics: medium,
                       applicationNames: ApplicationNames())
            XCTAssertFalse(label.isHidden, identifier)
            let before = try drawnMinX(of: label)
            content.layer?.speed = 0
            strip.show(rows, selection: rows[end].id, details: [:], metrics: medium,
                       applicationNames: ApplicationNames())
            CATransaction.flush()
            return (label, before)
        }

        // Row 1 → Row 2 takes the divider from 287 to 45, past where "Frequent" stops, 42 in from the left end, so it
        // has no place there. While the film is still drawn where it was, the label stays with it, bound for 8 short of
        // the divider.
        let frequent = try press(frequent: 3, from: 4, to: 5, label: "QuickAccessFrequentLabel")
        XCTAssertFalse(frequent.label.isHidden)
        XCTAssertEqual(frequent.label.frame.maxX, 45 - 8, accuracy: 0.5)
        XCTAssertEqual(try drawnMinX(of: frequent.label), frequent.before, accuracy: 0.5)
        // The mirror at the right end: Freq 4 → Freq 3 of six takes the divider from 1089 to 1331, past where "Recent"
        // stops, and "Recent" stays with the film, bound for 8 past the divider.
        let recent = try press(frequent: 6, from: 4, to: 3, label: "QuickAccessRecentLabel")
        XCTAssertFalse(recent.label.isHidden)
        XCTAssertEqual(recent.label.frame.minX, 1331 + 8, accuracy: 0.5)
        XCTAssertEqual(try drawnMinX(of: recent.label), recent.before, accuracy: 0.5)
        // Once the slides have settled, both go.
        try await waitUntil { frequent.label.isHidden && recent.label.isHidden }
    }

    func testALabelKeptThroughASpringBackGoesOnceItSettles() async throws {
        let large = StripLayout.metrics(for: .large, visibleWidth: 1440)
        let strip = makeStrip(large)
        let content = try XCTUnwrap(strip.superview)
        content.wantsLayer = true
        // Labels slide only where they can be seen.
        strip.window?.orderFront(nil)
        strip.haptics = RecordingHaptics()
        let frequentLabel = try sectionLabel("QuickAccessFrequentLabel", of: strip)
        let rows = makeWing(frequent: 3, recent: 20)
        // Large cards with Row 2 in the middle: the divider rests at -5.5, off the left end, so "Frequent" is hidden.
        strip.show(rows, selection: rows[5].id, details: [:], metrics: large, applicationNames: ApplicationNames())
        XCTAssertTrue(frequentLabel.isHidden)
        // The fingers carry the film just short of half a step toward newer clips, which brings the divider and the
        // label in.
        strip.scrollWheel(with: try swipe(dx: 14, phase: .began, at: 1.0))
        XCTAssertFalse(frequentLabel.isHidden)
        let before = try drawnMinX(of: frequentLabel)

        // Time stands still from here, so the spring back stays at its beginning.
        content.layer?.speed = 0
        // They lift short of half a step: the film springs back, and the label stays with it, still drawn where it was.
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
        CATransaction.flush()
        XCTAssertFalse(frequentLabel.isHidden)
        XCTAssertEqual(try drawnMinX(of: frequentLabel), before, accuracy: 0.5)
        // Once the spring back has settled, it goes.
        try await waitUntil { frequentLabel.isHidden }
    }

    func testTheSectionIconsSitBelowTheCardsAndStayWhenTheBandResizesTheirView() throws {
        // With the frequent wing and the standard enlargement there are 34 pt below the cards. The selected card
        // enlarged reaches 7 pt into them, the ring around it 7 pt more with Increase Contrast, and each icon is
        // centred in the 20 pt left between the ring and the band's bottom edge: a 14 pt icon starts 3 above that
        // edge and ends 3 short of the ring. QuickAccessBandTests measures the ink the icons draw.
        let wing = StripLayout.metrics(for: .medium, visibleWidth: 1440, showsFrequentClips: true)
        let strip = makeStrip(wing)
        let rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: wing, applicationNames: ApplicationNames())
        let cardBottom = strip.convert(try rect(titled: "Row 0", in: strip), to: nil).minY
        let bandBottom = strip.sectionLabels.convert(strip.sectionLabels.bounds, to: nil).minY
        XCTAssertEqual(cardBottom - bandBottom, 34, accuracy: 0.01)
        var places: [String: CGFloat] = [:]
        for identifier in ["QuickAccessFrequentLabel", "QuickAccessRecentLabel"] {
            let icon = try sectionLabel(identifier, of: strip)
            XCTAssertFalse(icon.isHidden, identifier)
            let frame = icon.convert(icon.bounds, to: nil)
            // Centred to the pixel: as far above the band's bottom edge as short of the ring.
            XCTAssertEqual(frame.minY - bandBottom, (20 - frame.height) / 2, accuracy: 0.5, identifier)
            XCTAssertLessThanOrEqual(frame.maxY, cardBottom - 7 - 7, identifier)
            places[identifier] = frame.minY - bandBottom
        }

        // The band gives the icons' view the room below the cards, 34 pt with the frequent wing turned on and 25
        // without, and may do so after the strip has placed them. Its bottom stays at the band's bottom edge, and so
        // do the icons' places.
        for height in [25, 34] as [CGFloat] {
            strip.sectionLabels.setFrameSize(NSSize(width: wing.bandWidth, height: height))
            for identifier in ["QuickAccessFrequentLabel", "QuickAccessRecentLabel"] {
                let icon = try sectionLabel(identifier, of: strip)
                XCTAssertEqual(icon.convert(icon.bounds, to: nil).minY - bandBottom, try XCTUnwrap(places[identifier]),
                               accuracy: 0.01, "\(identifier) in \(height) pt")
            }
        }
    }

    func testAPushTowardNewerClipsFindsAFrameForEveryClipItBringsIn() throws {
        let strip = makeStrip(medium)
        strip.haptics = RecordingHaptics()
        let rows = makeWing(frequent: 3, recent: 20)
        // Row 10 in the middle: recent clips reach the band's left end, each a third of a card further right than it
        // would stand without the wing, and Row 7 is the one the end cuts.
        strip.show(rows, selection: rows[13].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertEqual(try rect(titled: "Row 7", in: strip).minX, -152, accuracy: 0.5)

        // The fingers carry the selection most of the way to the next newer clip, and the film with it. Row 6 comes
        // into the band, and it has its frame.
        strip.scrollWheel(with: try swipe(dx: 29, phase: .began, at: 1.0))
        let arriving = try rect(titled: "Row 6", in: strip)
        XCTAssertEqual(arriving.minX, -394 + medium.step * 29 / 30, accuracy: 0.5)
        XCTAssertGreaterThan(arriving.maxX, 0)
        strip.scrollWheel(with: try swipe(dx: 0, phase: .ended, at: 1.1))
    }

    func testIncreaseContrastWidensTheDivider() throws {
        let strip = makeStrip(medium)
        strip.increasesContrast = { true }
        let rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        XCTAssertEqual(try dividerRect(in: strip).width, 2)
        XCTAssertEqual(try dividerRect(in: strip).midX, 529, accuracy: 0.5)

        // The setting can change while the panel is open: the divider takes the new width when the system says so.
        strip.increasesContrast = { false }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                   object: NSWorkspace.shared)
        XCTAssertEqual(try dividerRect(in: strip).width, 1)
        XCTAssertEqual(try dividerRect(in: strip).midX, 529, accuracy: 0.5)
    }

    func testTheDividerTakesTheCardsSeparatorColour() throws {
        let strip = makeStrip(medium)
        let rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        let divider = try dividerView(in: strip)

        // White at 7 percent in dark mode and black at 7 percent in light, as the line over each card's footer. AppKit
        // makes the high-contrast appearances only from the system setting, never by name, so the signed build has to
        // show that Increase Contrast leaves this colour as it is.
        for (name, white) in [(NSAppearance.Name.darkAqua, 1), (.aqua, 0)] as [(NSAppearance.Name, CGFloat)] {
            var drawn: NSColor?
            try XCTUnwrap(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                divider.updateLayer()
                drawn = divider.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) }?.usingColorSpace(.sRGB)
            }
            let colour = try XCTUnwrap(drawn, name.rawValue)
            XCTAssertEqual(colour.redComponent, white, accuracy: 0.01, name.rawValue)
            XCTAssertEqual(colour.greenComponent, white, accuracy: 0.01, name.rawValue)
            XCTAssertEqual(colour.blueComponent, white, accuracy: 0.01, name.rawValue)
            XCTAssertEqual(colour.alphaComponent, 0.07, accuracy: 0.001, name.rawValue)
        }
    }

    func testTheDividerAndTheLabelsTakeNoClicksNoKeysAndAreNotRead() throws {
        let strip = makeStrip(medium)
        let rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        let labels = strip.sectionLabels
        let recent = try sectionLabel("QuickAccessRecentLabel", of: strip)
        let divider = try dividerView(in: strip)

        // A click on a label goes through to whatever lies beneath.
        XCTAssertNil(labels.hitTest(labels.convert(NSPoint(x: recent.frame.midX, y: recent.frame.midY),
                                                   to: labels.superview)))
        // Neither takes the keys.
        XCTAssertFalse(recent.acceptsFirstResponder)
        XCTAssertFalse(divider.acceptsFirstResponder)
        // VoiceOver reads the frames alone, in the wings' two groups; the labels have nothing for it.
        XCTAssertEqual(labels.accessibilityChildren()?.count ?? 0, 0)
        let groups = try XCTUnwrap(strip.accessibilityChildren() as? [NSAccessibilityElement])
        let read = groups.flatMap { $0.accessibilityChildren() as? [NSView] ?? [] }
        XCTAssertEqual(read.count, 6)
        XCTAssertFalse(read.contains(divider))
    }

    func testEachSectionIconNamesItsWingInItsHelpTagAndAccessibilityLabel() throws {
        // No word is drawn beside an icon; the pointer resting on it shows the wing's name, and the icon's
        // accessibility label is the same word.
        let strip = makeStrip(medium)
        let rows = makeWing(frequent: 3, recent: 20)
        strip.show(rows, selection: rows[3].id, details: [:], metrics: medium, applicationNames: ApplicationNames())
        for (identifier, word) in [("QuickAccessFrequentLabel", "Frequent"), ("QuickAccessRecentLabel", "Recent")] {
            let icon = try sectionLabel(identifier, of: strip)
            XCTAssertFalse(icon.isHidden, identifier)
            XCTAssertEqual(icon.toolTip, word, identifier)
            XCTAssertEqual(icon.accessibilityLabel(), word, identifier)
        }
    }

    func testPreviewDimsTheFramesBesideTheSelectedOne() throws {
        let strip = makeStrip()
        let rows = makeRows(5)
        strip.show(rows, selection: rows[2].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(opacities(in: strip), ["Row 0": 1, "Row 1": 1, "Row 2": 1, "Row 3": 1, "Row 4": 1])

        // While the preview is open the clips beside the selected one step back to half strength.
        strip.dimsSideFrames = true
        XCTAssertEqual(opacities(in: strip), ["Row 0": 0.5, "Row 1": 0.5, "Row 2": 1, "Row 3": 0.5, "Row 4": 0.5])
        // The clip selected next comes forward, and the one selected before steps back.
        strip.show(rows, selection: rows[3].id, details: [:], metrics: metrics, applicationNames: ApplicationNames())
        XCTAssertEqual(opacities(in: strip), ["Row 0": 0.5, "Row 1": 0.5, "Row 2": 0.5, "Row 3": 1, "Row 4": 0.5])

        strip.dimsSideFrames = false
        XCTAssertEqual(opacities(in: strip), ["Row 0": 1, "Row 1": 1, "Row 2": 1, "Row 3": 1, "Row 4": 1])
    }

    func testApplicationIconsAreCachedWithAGenericFallback() {
        let names = ApplicationNames()
        let generic = names.icon(for: nil)

        XCTAssertTrue(names.icon(for: "com.keeptide.tests.no-such-app") === generic)
        let finder = names.icon(for: "com.apple.finder")
        XCTAssertFalse(finder === generic)
        XCTAssertTrue(names.icon(for: "com.apple.finder") === finder)
    }

    // MARK: Helpers

    /// `focused` with the selected card not enlarged: a band 1376 wide, frames 228 by 250 and 242 apart, a dock inset
    /// of 20. The cases that use it were worked out before the selected card was enlarged.
    private var medium: StripMetrics {
        StripMetrics(cardSize: .medium, bandWidth: 1376, frameSize: CGSize(width: 228, height: 250), gap: 14,
                     cornerRadius: 20, dockInset: 20, headerHeight: 56, footerHeight: 30, iconSize: 40, toolbarGap: 20,
                     bottomPadding: 22, fadesEnds: true)
    }

    /// A strip one band wide in a window that is never shown, so frames go straight to their places, with its section
    /// icons below the cards as the band places them. A test that shows the window sees the frames slide, whatever
    /// Reduce Motion is set to on the Mac that runs it; the divider is as wide as without Increase Contrast either way.
    /// As in the band, the strip reaches as far above and below the cards as the enlarged selected card does, and 8 pt
    /// more for its ring.
    private func makeStrip(_ metrics: StripMetrics? = nil) -> QuickAccessStripView {
        let metrics = metrics ?? self.metrics
        let size = NSSize(width: metrics.bandWidth, height: 300)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = KeyRecordingView(frame: NSRect(origin: .zero, size: size))
        let strip = QuickAccessStripView(frame: NSRect(x: 0, y: 100, width: metrics.bandWidth,
                                                       height: metrics.frameSize.height
                                                           + 2 * (metrics.selectionGrowth + 8)))
        strip.reducesMotion = { false }
        strip.increasesContrast = { false }
        content.addSubview(strip)
        // The icons' view starts at the cards' bottom, half the room the strip keeps around them above its own bottom,
        // and reaches down as far as the band's bottom edge.
        let cardBottom = strip.frame.minY + (strip.frame.height - metrics.frameSize.height) / 2
        strip.sectionLabels.frame = NSRect(x: 0, y: cardBottom - metrics.bottomPadding, width: metrics.bandWidth,
                                           height: metrics.bottomPadding)
        content.addSubview(strip.sectionLabels)
        window.contentView = content
        addTeardownBlock { window.close() }
        return strip
    }

    /// `frequent` rows of the frequent wing, titled "Freq 0" on from the left, then `recent` rows titled "Row 0" on. As
    /// the state lists the wing, the least used comes first and the most used stands last, beside the newest clip.
    private func makeWing(frequent: Int, recent: Int) -> [QuickAccessRow] {
        (0..<frequent).map { self.frequent(makeRow(title: "Freq \($0)"), uses: Int64(2 + $0)) } + makeRows(recent)
    }

    /// The line between the wings, found by its identifier.
    private func dividerView(in strip: QuickAccessStripView) throws -> NSView {
        func find(_ view: NSView) -> NSView? {
            view.accessibilityIdentifier() == "QuickAccessDivider" ? view : view.subviews.lazy.compactMap(find).first
        }
        return try XCTUnwrap(find(strip), "QuickAccessDivider")
    }

    /// The divider's line in the strip's coordinates.
    private func dividerRect(in strip: QuickAccessStripView) throws -> NSRect {
        let divider = try dividerView(in: strip)
        return strip.convert(divider.bounds, from: divider)
    }

    /// The middle of the divider's line where it is drawn at this moment, in the strip's coordinates, running springs
    /// included: the film's and any of its own.
    private func drawnDividerMidX(in strip: QuickAccessStripView) throws -> CGFloat {
        let divider = try dividerView(in: strip)
        let film = try XCTUnwrap(strip.subviews.first?.layer)
        let line = try XCTUnwrap(divider.layer)
        func shift(_ layer: CALayer) -> CGFloat {
            (layer.presentation()?.position.x ?? layer.position.x) - layer.position.x
        }
        return try dividerRect(in: strip).midX + shift(film) + shift(line)
    }

    /// One of the two section labels, found by its identifier. Its frame is in the band's coordinates.
    private func sectionLabel(_ identifier: String, of strip: QuickAccessStripView) throws -> NSView {
        try XCTUnwrap(strip.sectionLabels.subviews.first { $0.accessibilityIdentifier() == identifier }, identifier)
    }

    /// Where a section label's left edge is drawn at this moment, a running slide included.
    private func drawnMinX(of label: NSView) throws -> CGFloat {
        let layer = try XCTUnwrap(label.layer)
        return label.frame.minX + (layer.presentation()?.position.x ?? layer.position.x) - layer.position.x
    }

    /// The frames drawn in the strip, wherever they sit in its views.
    private func drawings(in view: NSView) -> [NSHostingView<StripFrameView>] {
        view.subviews.flatMap { subview in
            (subview as? NSHostingView<StripFrameView>).map { [$0] } ?? drawings(in: subview)
        }
    }

    /// The titles of the frames a wing's group holds, left to right: what VoiceOver reads after the colon.
    private func titles(in group: NSAccessibilityElement) -> [String] {
        (group.accessibilityChildren() as? [NSView] ?? []).compactMap {
            $0.accessibilityLabel()?.components(separatedBy: ": ").last
        }
    }

    /// The title a frame shows while its details have not arrived.
    private func title(of drawing: NSHostingView<StripFrameView>) -> String? {
        guard case .placeholder(_, let title) = drawing.rootView.content.body else { return nil }
        return title
    }

    private func rect(of drawing: NSView, in strip: NSView) -> NSRect {
        strip.convert(drawing.bounds, from: drawing)
    }

    private func rect(titled title: String, in strip: NSView) throws -> NSRect {
        rect(of: try XCTUnwrap(drawings(in: strip).first { self.title(of: $0) == title }, title), in: strip)
    }

    private func midX(of title: String, in strip: NSView) throws -> CGFloat {
        try rect(titled: title, in: strip).midX
    }

    /// Where the frame with this title is drawn at this moment, a running slide included: the frames move as one in
    /// the strip's film, and one closing the empty slot of a vanished selection may also run a spring of its own.
    private func drawnMidX(of title: String, in strip: NSView) throws -> CGFloat {
        let film = try XCTUnwrap(strip.subviews.first?.layer)
        let drawing = try XCTUnwrap(drawings(in: strip).first { self.title(of: $0) == title }, title)
        let host = try XCTUnwrap(drawing.superview?.layer, title)
        func shift(_ layer: CALayer) -> CGFloat {
            (layer.presentation()?.position.x ?? layer.position.x) - layer.position.x
        }
        return rect(of: drawing, in: strip).midX + shift(film) + shift(host)
    }

    private func selectedTitle(in strip: NSView) -> String? {
        drawings(in: strip).first { $0.rootView.isSelected }.flatMap(title(of:))
    }

    /// How strongly each frame is drawn, by title: the opacity of its drawing and of every view up to the strip.
    private func opacities(in strip: NSView) -> [String: CGFloat] {
        var result: [String: CGFloat] = [:]
        for drawing in drawings(in: strip) {
            var opacity: CGFloat = 1
            var view: NSView? = drawing
            while let current = view, current !== strip {
                opacity *= current.alphaValue
                view = current.superview
            }
            if let title = title(of: drawing) { result[title] = opacity }
        }
        return result
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, clickCount: Int = 1,
                       modifiers: NSEvent.ModifierFlags = [], timestamp: TimeInterval = 0,
                       in strip: NSView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: strip.convert(point, to: nil), modifierFlags: modifiers, timestamp: timestamp,
            windowNumber: strip.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clickCount,
            pressure: type == .leftMouseUp ? 0 : 1
        ))
    }

    private func key(_ code: Int, _ characters: String, modifiers: NSEvent.ModifierFlags = [],
                     ignoringModifiers: String? = nil, isARepeat: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: ignoringModifiers ?? characters,
            isARepeat: isARepeat, keyCode: UInt16(code)
        ))
    }

    /// A trackpad event: whole points, with the gesture's phase.
    private func swipe(dx: Int32, phase: CGScrollPhase, at time: TimeInterval) throws -> NSEvent {
        try scrollEvent(dx: dx, dy: 0, isPrecise: true, phase: Int64(phase.rawValue), momentum: 0, at: time)
    }

    /// The coasting the system sends after the fingers have lifted.
    private func coast(dx: Int32, at time: TimeInterval) throws -> NSEvent {
        // 2 is the momentum phase in which coasting continues.
        try scrollEvent(dx: dx, dy: 0, isPrecise: true, phase: 0, momentum: 2, at: time)
    }

    /// A notch of an ordinary mouse wheel, which has no phase.
    private func wheel(dy: Int32, at time: TimeInterval) throws -> NSEvent {
        try scrollEvent(dx: 0, dy: dy, isPrecise: false, phase: 0, momentum: 0, at: time)
    }

    /// A notch of a mouse wheel turned sideways.
    private func wheel(dx: Int32, at time: TimeInterval) throws -> NSEvent {
        try scrollEvent(dx: dx, dy: 0, isPrecise: false, phase: 0, momentum: 0, at: time)
    }

    private func scrollEvent(dx: Int32, dy: Int32, isPrecise: Bool, phase: Int64, momentum: Int64,
                             at time: TimeInterval) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: isPrecise ? .pixel : .line,
                                          wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0))
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: isPrecise ? 1 : 0)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        event.timestamp = UInt64(time * 1_000_000_000)
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func makeRows(_ count: Int, from start: Int = 0) -> [QuickAccessRow] {
        (start..<start + count).map { makeRow(title: "Row \($0)") }
    }

    /// A copy of `row` listed in the frequent wing, used `uses` times.
    private func frequent(_ row: QuickAccessRow, uses: Int64) -> QuickAccessRow {
        var copy = row
        copy.frequentUses = uses
        return copy
    }

    private func makeRow(kind: ContentKind = .text, facet: ContentFacet = .history, title: String,
                         sourceApp: String? = nil, savedAsMemo: Bool = false, isPartiallyIndexed: Bool = false,
                         isTextUnavailable: Bool = false, collectionID: CollectionID? = nil,
                         isFavorite: Bool = false) -> QuickAccessRow {
        QuickAccessRow(
            ref: ContentRef(itemID: ItemID(), facet: facet, version: ContentVersion(),
                            digest: Data(repeating: 7, count: 32)),
            title: title, snippet: nil, kind: kind, sourceApp: sourceApp, date: Date(timeIntervalSince1970: 1_000),
            savedAsMemo: savedAsMemo, isPartiallyIndexed: isPartiallyIndexed, isTextUnavailable: isTextUnavailable,
            collectionIDs: collectionID.map { [$0] } ?? [], isFavorite: isFavorite
        )
    }
}

@MainActor
private final class RecordingHaptics: HapticPerforming {
    private(set) var ticks = 0
    func tick() { ticks += 1 }
}

/// Counts the keys that reach it, so a test can tell a key the strip passed on from one it dropped.
private final class KeyRecordingView: NSView {
    private(set) var keys = 0
    override func keyDown(with event: NSEvent) { keys += 1 }
}
