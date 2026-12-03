import Foundation
#if DEBUG
import AppKit
#endif

/// Shared by the debug app and the synthetic host. Malformed explicit IDs never
/// silently select a different pasteboard or a production library.
struct CaptureTestConfiguration: Sendable {
    /// The system test host, the one app a test session pastes into: it reads the session's pasteboard, where any
    /// other app would paste from the general one.
    static let systemTestHostBundleIdentifier = "io.github.insightprober.Keeptide.SystemTestHost"

    let id: UUID
    var pasteboardName: String { "io.github.insightprober.Keeptide.capture-test.\(id.uuidString)" }
    /// Debug-only physical queue QA publishes app readiness separately from the clipboard under test.
    var physicalQueueStatusPasteboardName: String {
        "io.github.insightprober.Keeptide.capture-test.\(id.uuidString).physical-queue-status"
    }
    /// The native host publishes machine-readable physical key receipts here without changing the clipboard under test.
    var physicalQueueReceiptPasteboardName: String {
        "io.github.insightprober.Keeptide.capture-test.\(id.uuidString).physical-queue-receipts"
    }
    var preferencesSuite: String { "KeeptideCaptureTest.\(id.uuidString)" }
    var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("KeeptideCaptureTests", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }
    static func parse(_ arguments: [String]) throws -> Self? {
        let indices = arguments.indices.filter { arguments[$0] == "--capture-test-session" }
        guard !indices.isEmpty else { return nil }
        guard indices.count == 1, let index = indices.first,
              arguments.indices.contains(index + 1), let id = UUID(uuidString: arguments[index + 1]) else {
            throw CocoaError(.coderInvalidValue)
        }
        return Self(id: id)
    }

    #if DEBUG
    private static let physicalQueueQALaunchIdentity = UUID()

    /// Test-only pasteboard lifecycle stays beside the typed session names rather than in the production app shell.
    func releasePhysicalQueueQAPasteboards() {
        NSPasteboard(name: .init(physicalQueueStatusPasteboardName)).releaseGlobally()
        NSPasteboard(name: .init(physicalQueueReceiptPasteboardName)).releaseGlobally()
    }

    /// Publishes only diagnostics for this typed synthetic session, never clipboard content or the general pasteboard.
    func publishPhysicalQueueQAStatus(
        state: String, remainingQueue: [String], authorized: Bool,
        binding: String, targetBundleID: String?
    ) {
        let object: [String: Any] = [
            "sessionID": id.uuidString,
            "appProcessIdentifier": Int(ProcessInfo.processInfo.processIdentifier),
            "appBundleIdentifier": Bundle.main.bundleIdentifier ?? "",
            "appRunID": Self.physicalQueueQALaunchIdentity.uuidString,
            "appLaunchDate": NSRunningApplication.current.launchDate?.timeIntervalSince1970 ?? 0,
            "state": state,
            "queue": remainingQueue,
            "authorized": authorized,
            "binding": binding,
            "targetBundleID": targetBundleID ?? NSNull(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return }
        let board = NSPasteboard(name: .init(physicalQueueStatusPasteboardName))
        board.clearContents()
        board.setString(string, forType: .string)
    }
    #endif
}
