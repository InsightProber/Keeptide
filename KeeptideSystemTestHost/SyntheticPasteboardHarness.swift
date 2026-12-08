import AppKit
import Foundation

@MainActor
final class SyntheticPasteboardHarness {
    struct ReceivedPaste: Equatable {
        let text: String
        let modifiers: String
        let semanticModifierFlags: UInt
        let isStrictCommandOnly: Bool
        let windowNumber: Int?
    }

    private struct AppStatus {
        let processIdentifier: pid_t
        let runID: String
        let state: String
        let binding: String
        let queue: [String]
    }

    private struct ReleaseEvidence {
        let processIdentifier: pid_t
        let runID: String
        let windowNumber: Int
    }

    static let pasteboardName = NSPasteboard.Name("io.github.insightprober.Keeptide.SystemTestHost.synthetic")

    private(set) var status = "No synthetic payload written"
    private(set) var receivedTypes: [String] = []
    private(set) var receivedText = ""
    private(set) var receivedPasteCount = 0
    private(set) var receivedPasteText = ""
    private(set) var receivedPasteModifiers = ""
    /// Every actual Command-V the receiver handled, in arrival order. The existing last-paste fields stay available
    /// for focused assertions while end-to-end queue tests can prove that no duplicate delivery occurred.
    private(set) var receivedPastes: [ReceivedPaste] = []

    private let pasteboard: NSPasteboard
    private let configuration: CaptureTestConfiguration?
    let isPhysicalQueueQA: Bool
    private var activeAppRunID: String?
    private var releaseEvidence: ReleaseEvidence?

    init() {
        do {
            if let configuration = try CaptureTestConfiguration.parse(ProcessInfo.processInfo.arguments) {
                self.configuration = configuration
                pasteboard = NSPasteboard(name: .init(configuration.pasteboardName))
            } else {
                self.configuration = nil
                pasteboard = NSPasteboard(name: Self.pasteboardName)
            }
        } catch {
            // A malformed explicit test session must fail, not write to another board.
            fatalError("Invalid synthetic capture session identifier")
        }
        isPhysicalQueueQA = configuration != nil
            && ProcessInfo.processInfo.arguments.contains("--physical-queue-qa")
    }

    /// Makes a missing queue interception visible as `OLD`, and starts a fresh result stream for this explicit run.
    func preparePhysicalQueueQA() {
        guard isPhysicalQueueQA else { return }
        pasteboard.clearContents()
        pasteboard.setString("OLD", forType: .string)
        status = "等待 Keeptide 就绪"
        receivedPasteCount = 0
        receivedPasteText = ""
        receivedPasteModifiers = ""
        receivedPastes = []
        activeAppRunID = nil
        releaseEvidence = nil
        publishPhysicalReceipts()
    }

    /// Keeptide's app-owned readiness record. This host only reads it and never requests permission on its behalf.
    func physicalQueueStatus() -> String {
        guard let configuration else { return "" }
        if receivedPastes.count >= 3 {
            let passed = physicalQueuePassed
            return passed ? "验收通过：实际回执为 A、C、C，且三次均仅含 ⌘"
                : "验收未通过：请查看下方实际文本与修饰键回执"
        }
        if hasValidFirstTwoReceipts {
            if captureReleaseEvidence() {
                return "Keeptide 已确认队列为空并释放 ⌘V；现在第三次短按 ⌘V，验证系统粘贴仍为 C"
            }
            return "已收到 A、C；正在等待 Keeptide 确认队列为空并释放 ⌘V，请勿进行第三次粘贴"
        }
        guard let status = validatedAppStatus(configuration: configuration) else {
            return "未找到本次会话仍在运行的 Keeptide 进程；请勿按键"
        }
        if let activeAppRunID, activeAppRunID != status.runID {
            return "Keeptide 已在本轮中重启；现有回执不可与新进程混用，请重新开始会话"
        }
        switch status.state {
        case "initializing": return "正在等待 Keeptide 建立隔离资料库与 A/C 队列；请勿按键"
        case "ready":
            activeAppRunID = status.runID
            return "已就绪：Keeptide 已针对本测试宿主独占注册 ⌘V；现在可以按键"
        case "needsAccessibility":
            return "Keeptide 尚未获辅助功能权限；请在 Keeptide 提示中打开系统设置，授权后重新启动本次会话"
        case "waitingForBinding":
            if status.binding.hasPrefix("registrationFailed:") {
                return "⌘V 注册失败（\(status.binding)）；请勿按键并记录此状态"
            }
            switch status.binding {
            case "keeptideActive": return "请将此测试宿主窗口切到前台；尚未注册 ⌘V，请勿按键"
            case "targetUnavailable": return "未找到可验证的外部目标窗口；请勿按键"
            case "deliveryUnavailable": return "当前目标不符合测试会话或安全检查；请勿按键"
            case "inputSourceUnavailable": return "当前输入源无法解析 ⌘V；请勿按键"
            default: return "正在等待 Keeptide 对本测试宿主完成 ⌘V 注册；请勿按键"
            }
        default: return "Keeptide 测试队列初始化失败"
        }
    }

    func writeText() {
        pasteboard.clearContents()
        pasteboard.setString("Synthetic Keeptide text", forType: .string)
        status = "Synthetic text written"
    }

    func writeAlternateText() {
        pasteboard.clearContents()
        pasteboard.setString("Synthetic alternate text", forType: .string)
        status = "Synthetic alternate text written"
    }

    /// A text with a synthetic API key in it, in the shape Keeptide reads as one of Anthropic's, for the question asked
    /// before a text that looks like it holds a credential goes to a cloud model. No provider has ever issued it.
    func writeTextWithKey() {
        pasteboard.clearContents()
        pasteboard.setString("Synthetic key sk-ant-synthetic-key-for-ui-tests-only-AbCd", forType: .string)
        status = "Synthetic text with key written"
    }

    func writeRichText() {
        let attributedString = NSAttributedString(
            string: "Synthetic rich text",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 15)]
        )
        let range = NSRange(location: 0, length: attributedString.length)
        guard let data = try? attributedString.data(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        ) else {
            status = "Unable to create synthetic rich text"
            return
        }

        pasteboard.clearContents()
        pasteboard.setData(data, forType: .rtf)
        status = "Synthetic rich text written"
    }

    func writeImage() {
        let image = NSImage(size: NSSize(width: 160, height: 100), flipped: false) { bounds in
            NSColor.systemBlue.setFill()
            bounds.fill()
            return true
        }
        guard let data = image.tiffRepresentation else {
            status = "Unable to create synthetic image"
            return
        }

        pasteboard.clearContents()
        pasteboard.setData(data, forType: .tiff)
        status = "Synthetic image written"
    }

    func writeFileReference() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("keeptide-system-test-host.txt", isDirectory: false)
        do {
            try Data("Synthetic file reference".utf8).write(to: fileURL, options: .atomic)
            pasteboard.clearContents()
            pasteboard.writeObjects([fileURL as NSURL])
            status = "Synthetic file reference written"
        } catch {
            status = "Unable to create synthetic file reference"
        }
    }

    func inspectSyntheticPasteboard() {
        receivedTypes = pasteboard.types?.map(\.rawValue).sorted() ?? []
        receivedText = pasteboard.string(forType: .string) ?? ""
        status = receivedTypes.isEmpty ? "No synthetic payload received" : "Synthetic payload received"
    }

    /// A ⌘V in the paste receiver. It reads this session's named pasteboard, never the general one, and records the
    /// device-independent modifiers the key arrived with. Device-dependent/non-semantic bits are deliberately ignored.
    func receivePaste(modifiers: NSEvent.ModifierFlags, windowNumber: Int? = nil) -> String {
        if receivedPastes.count == 2 { _ = captureReleaseEvidence() }
        let text = pasteboard.string(forType: .string) ?? ""
        receivedPasteCount += 1
        receivedPasteText = text
        let symbols: [(NSEvent.ModifierFlags, String)] = [
            (.capsLock, "⇪"), (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘"),
            (.numericPad, "⌧"), (.help, "help"), (.function, "fn"),
        ]
        let semantic = modifiers.intersection(.deviceIndependentFlagsMask)
        receivedPasteModifiers = symbols.filter { semantic.contains($0.0) }.map(\.1).joined()
        let knownFlags = symbols.reduce(into: NSEvent.ModifierFlags()) { $0.formUnion($1.0) }
        let unknownFlags = semantic.rawValue & ~knownFlags.rawValue
        if unknownFlags != 0 { receivedPasteModifiers += String(format: "+0x%lx", unknownFlags) }
        receivedPastes.append(ReceivedPaste(
            text: text, modifiers: receivedPasteModifiers,
            semanticModifierFlags: semantic.rawValue,
            isStrictCommandOnly: semantic == .command,
            windowNumber: windowNumber
        ))
        publishPhysicalReceipts()
        return text
    }

    private var hasValidFirstTwoReceipts: Bool {
        guard receivedPastes.count == 2, receivedPastes.map(\.text) == ["A", "C"],
              receivedPastes.allSatisfy(\.isStrictCommandOnly),
              let window = receivedPastes.first?.windowNumber else { return false }
        return receivedPastes.allSatisfy { $0.windowNumber == window }
    }

    private var physicalQueuePassed: Bool {
        guard receivedPastes.count == 3, receivedPastes.map(\.text) == ["A", "C", "C"],
              receivedPastes.allSatisfy(\.isStrictCommandOnly),
              let window = receivedPastes.first?.windowNumber,
              receivedPastes.allSatisfy({ $0.windowNumber == window }),
              let releaseEvidence, releaseEvidence.windowNumber == window,
              releaseEvidence.runID == activeAppRunID else { return false }
        return true
    }

    @discardableResult
    private func captureReleaseEvidence() -> Bool {
        guard releaseEvidence == nil, hasValidFirstTwoReceipts, let configuration,
              let status = validatedAppStatus(configuration: configuration),
              status.runID == activeAppRunID,
              status.state == "waitingForBinding", status.binding == "queueEmpty", status.queue.isEmpty,
              let window = receivedPastes.first?.windowNumber else { return releaseEvidence != nil }
        releaseEvidence = ReleaseEvidence(
            processIdentifier: status.processIdentifier, runID: status.runID, windowNumber: window
        )
        publishPhysicalReceipts()
        return true
    }

    private func validatedAppStatus(configuration: CaptureTestConfiguration) -> AppStatus? {
        let board = NSPasteboard(name: .init(configuration.physicalQueueStatusPasteboardName))
        guard let string = board.string(forType: .string),
              let data = string.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let processNumber = object["appProcessIdentifier"] as? NSNumber,
              let launchNumber = object["appLaunchDate"] as? NSNumber,
              let runID = object["appRunID"] as? String, UUID(uuidString: runID) != nil,
              object["appBundleIdentifier"] as? String == "io.github.insightprober.Keeptide",
              let state = object["state"] as? String,
              let binding = object["binding"] as? String,
              let queue = object["queue"] as? [String] else { return nil }
        if state == "ready" {
            guard object["targetBundleID"] as? String == CaptureTestConfiguration.systemTestHostBundleIdentifier,
                  !queue.isEmpty else { return nil }
        }
        let processIdentifier = pid_t(processNumber.int32Value)
        guard processIdentifier > 0,
              let application = NSRunningApplication(processIdentifier: processIdentifier),
              !application.isTerminated,
              application.bundleIdentifier == "io.github.insightprober.Keeptide",
              let launchDate = application.launchDate,
              abs(launchDate.timeIntervalSince1970 - launchNumber.doubleValue) < 0.001 else { return nil }
        return AppStatus(
            processIdentifier: processIdentifier, runID: runID, state: state, binding: binding, queue: queue
        )
    }

    private func publishPhysicalReceipts() {
        guard isPhysicalQueueQA, let configuration else { return }
        let receipts: [[String: Any]] = receivedPastes.map {
            var receipt: [String: Any] = [
                "text": $0.text,
                "modifiers": $0.modifiers,
                "semanticModifierFlags": $0.semanticModifierFlags,
                "strictCommandOnly": $0.isStrictCommandOnly,
            ]
            if let windowNumber = $0.windowNumber {
                receipt["windowNumber"] = windowNumber
            } else {
                receipt["windowNumber"] = NSNull()
            }
            return receipt
        }
        let releaseObject: Any
        if let releaseEvidence {
            releaseObject = [
                "appProcessIdentifier": Int(releaseEvidence.processIdentifier),
                "appRunID": releaseEvidence.runID,
                "windowNumber": releaseEvidence.windowNumber,
            ] as [String: Any]
        } else {
            releaseObject = NSNull()
        }
        let object: [String: Any] = [
            "sessionID": configuration.id.uuidString,
            "initialText": "OLD",
            "expectedText": ["A", "C", "C"],
            "received": receipts,
            "releaseEvidence": releaseObject,
            "passed": physicalQueuePassed,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return }
        let result = NSPasteboard(name: .init(configuration.physicalQueueReceiptPasteboardName))
        result.clearContents()
        result.setString(string, forType: .string)
    }

    func receiveDroppedFiles(_ urls: [URL]) {
        receivedTypes = urls.map { $0.lastPathComponent }.sorted()
        status = urls.isEmpty ? "No file received" : "Synthetic file drop received"
    }
}
