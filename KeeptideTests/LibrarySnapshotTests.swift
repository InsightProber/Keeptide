import ScreenCaptureKit
import AppKit
import XCTest
@testable import Keeptide

/// Renders the library window over a synthetic library for a visual review, as attachments of the test result. Like
/// the quick-access snapshots it runs only when `KEEPTIDE_SNAPSHOT_DIR` is set, passed on from
/// `TEST_RUNNER_KEEPTIDE_SNAPSHOT_DIR`; otherwise it is skipped.
@MainActor
final class LibrarySnapshotTests: XCTestCase {
    func testRenderNamedSnippetAndTemplateEditor() async throws {
        guard ProcessInfo.processInfo.environment["KEEPTIDE_SNAPSHOT_DIR"] != nil else {
            throw XCTSkip("Set TEST_RUNNER_KEEPTIDE_SNAPSHOT_DIR to render native library screens")
        }
        let configuration = CaptureTestConfiguration(id: UUID())
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id, seedSyntheticClips: true, fakeTextRecognition: true)
        addTeardownBlock { @MainActor in
            await session.shutdown()
            try? FileManager.default.removeItem(at: configuration.directory)
            UserDefaults(suiteName: configuration.preferencesSuite)?.removePersistentDomain(forName: configuration.preferencesSuite)
            NSPasteboard(name: .init(configuration.pasteboardName)).releaseGlobally()
        }
        let workspace = try XCTUnwrap(session.libraryWorkspace)
        let library = try XCTUnwrap(session.libraryService)
        let writing = try await CollectionService(controller: library.controller).create(
            CollectionDraft(name: "写作", color: "green")
        )
        let text = try await library.create(MemoDraft(title: "周报开头", body:
            "各位好，下面是本周产品进展与下周计划。\n\n本周完成：\n1. 优化快速访问的卡片浏览体验\n2. 增加图片文字识别与本机翻译\n3. 完成版本发布与安装包校验\n\n下周计划：整理用户反馈，准备下一轮功能开发。",
            collectionIDs: [writing.value.id]))
        _ = try await library.create(MemoDraft(title: "周报开头｜极简版", body: "本周进展汇总如下。"))
        let template = try await library.create(MemoDraft(title: "材料摘要", body:
            "请用 {{语言}} 总结以下材料，保留关键数字，\n并用 {{语言}} 输出三条结论：\n\n{{材料}}",
            kind: .promptTemplate, collectionIDs: [writing.value.id]))
        await workspace.refreshCollections()
        await workspace.setFavorite(of: [text], to: true)
        let controller = LibraryWindowController(session: session, autosaveName: nil, setActivationPolicy: { _ in })
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 1200, height: 570))
        window.makeKeyAndOrderFront(nil)
        controller.commands.requestList(.allSnippets)
        try await SearchTestSupport.waitUntil { workspace.entries.contains { $0.ref == template } }
        for (name, ref) in [("02-named-snippet", text), ("07-template-editor", template)] {
            await workspace.setQuery(ref == text ? "周报开头" : "")
            try await SearchTestSupport.waitUntil { workspace.entries.contains { $0.ref == ref } }
            await workspace.select(ref.itemID)
            try await SearchTestSupport.waitUntil { workspace.editor?.ref == ref }
            if ref == text {
                controller.commands.requestTitleFocus(for: ref)
            }
            try await Task.sleep(for: .milliseconds(550))
            if ref == template, let field = (window.firstResponder as? NSTextView)?.delegate as? NSTextField {
                XCTAssertNotEqual(field.accessibilityIdentifier(), "SnippetTitleEditor",
                                  "A rename request for the previous selection must not follow the new snippet.")
            }
            try await attachWindow(window, name: name)
            if ref == template {
                controller.toggleLibraryInspector(nil)
                try await Task.sleep(for: .milliseconds(550))
                try await attachWindow(window, name: "07-template-inspector")
                controller.toggleLibraryInspector(nil)
            }
        }
        if let clip = session.recent.first(where: { $0.kind == .image })?.history {
            controller.open(clip)
            try await SearchTestSupport.waitUntil { workspace.editor?.ref == clip }
            controller.extractText(nil)
            try await Task.sleep(for: .milliseconds(900))
            try await attachWindow(window, name: "12-ocr-library")
        }
        controller.open(text, showsSnippet: true)
        try await SearchTestSupport.waitUntil { workspace.editor?.ref == text }
        controller.translateItem(nil)
        try await Task.sleep(for: .milliseconds(900))
        try await attachWindow(window, name: "13-translation-library")
    }

    private func attachWindow(_ window: NSWindow, name: String) async throws {
        let png = try await WorkflowWindowSnapshot.png(of: window)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name + ".png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A snippet in two collections is one row in each of them, and one row in All Snippets with both dots.
    func testRenderASnippetInTwoCollections() async throws {
        guard let folder = ProcessInfo.processInfo.environment["KEEPTIDE_SNAPSHOT_DIR"], !folder.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_KEEPTIDE_SNAPSHOT_DIR to render the library")
        }
        let configuration = CaptureTestConfiguration(id: UUID())
        let session = CaptureSession()
        await session.initialize(testSessionID: configuration.id, seedSyntheticClips: true, seedSyntheticSnippets: true)
        addTeardownBlock { @MainActor in
            await session.shutdown()
            try? FileManager.default.removeItem(at: configuration.directory)
            UserDefaults(suiteName: configuration.preferencesSuite)?
                .removePersistentDomain(forName: configuration.preferencesSuite)
            NSPasteboard(name: .init(configuration.pasteboardName)).releaseGlobally()
        }
        let workspace = try XCTUnwrap(session.libraryWorkspace)
        await workspace.refreshCollections()
        let prompts = try XCTUnwrap(workspace.collections.first { $0.value.name == "Prompts" })
        let shell = try XCTUnwrap(workspace.collections.first { $0.value.name == "Shell" })
        await workspace.setScope(.collection(shell.value.id))
        try await SearchTestSupport.waitUntil(timeout: .seconds(10)) {
            workspace.entries.contains { $0.title == "List open ports" }
        }
        let ports = try XCTUnwrap(workspace.entries.first { $0.title == "List open ports" })
        await workspace.add([ports.ref], to: prompts)
        let link = try XCTUnwrap(session.recent.first { $0.kind == .url }?.history)
        let library = try XCTUnwrap(session.libraryService)
        _ = try await library.saveAsMemo(link.itemID, collectionIDs: [prompts.value.id, shell.value.id])
        let loader = FakeLinkLoader()
        let url = "https://example.com/synthetic"
        await loader.answer(url, with: .success(LinkPageMetadata(title: "Project Atlas — Desktop draft",
            image: try LinkTestImages.png(width: 600, height: 285))))
        let previews = LinkPreviewCenter(loader: loader, store: LinkPreviewStore(
            directory: configuration.directory.appendingPathComponent("SyntheticLinkPreviews")),
            isEnabled: { true }, pages: .synthetic)
        session.linkPreviews = previews
        previews.request(url)

        let controller = LibraryWindowController(session: session, autosaveName: nil, setActivationPolicy: { _ in })
        let window = try XCTUnwrap(controller.window)
        addTeardownBlock { @MainActor in window.close() }
        window.setContentSize(NSSize(width: 1_120, height: 620))
        window.makeKeyAndOrderFront(nil)
        let lists: [(String, LibraryScope)] = [
            ("all-snippets", .allSnippets), ("prompts", .collection(prompts.value.id)),
            ("shell", .collection(shell.value.id)),
        ]
        for (name, scope) in lists {
            controller.commands.requestList(scope)
            try await SearchTestSupport.waitUntil(timeout: .seconds(10)) {
                workspace.scope == scope && !workspace.isLoading
                    && workspace.entries.contains { $0.title == "List open ports" }
            }
            // Let the list draw what it now holds.
            try await Task.sleep(for: .milliseconds(800))
            let png = try await WorkflowWindowSnapshot.png(of: window)
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "library-two-collections-\(name).png"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        controller.open(link)
        try await SearchTestSupport.waitUntil {
            workspace.editor?.ref == link && previews.state(of: url).loadedPreview != nil
        }
        window.appearance = NSAppearance(named: .darkAqua)
        try await Task.sleep(for: .milliseconds(450))
        try await attachWindow(window, name: "14-link-in-two-collections")
    }
}

/// The WindowServer composition of the test process's explicitly supplied window. This includes native
/// sidebar materials and toolbars that bitmap caching individual SwiftUI backing views leaves transparent.
@MainActor
enum WorkflowWindowSnapshot {
    static func png(of window: NSWindow) async throws -> Data {
        let pid = ProcessInfo.processInfo.processIdentifier
        let available = try await SCShareableContent.currentProcess
        let ownWindow = try XCTUnwrap(available.windows.first {
            $0.windowID == CGWindowID(window.windowNumber) && $0.owningApplication?.processID == pid
        })
        let filter = SCContentFilter(desktopIndependentWindow: ownWindow)
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.includeChildWindows = false
        configuration.width = Int((filter.contentRect.width * CGFloat(filter.pointPixelScale)).rounded())
        configuration.height = Int((filter.contentRect.height * CGFloat(filter.pointPixelScale)).rounded())
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }
}
