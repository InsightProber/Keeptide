import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private func promptTemplateDiagnostic(for editor: MemoEditorSession?) -> String? {
    guard let editor, editor.kind == .promptTemplate, let body = editor.body else { return nil }
    do {
        _ = try PromptTemplate(source: body)
        return nil
    } catch let diagnostics as PromptTemplateDiagnostics {
        return diagnostics.firstMessage ?? "Fix this prompt template before filling it."
    } catch {
        return "Fix this prompt template before filling it."
    }
}

enum LibrarySidebarPreference: Equatable {
    case automatic, shown, hidden
}

enum LibrarySidebarVisibility: Equatable {
    case visible, hidden
}

enum LibraryLayoutPolicy {
    static func sidebarVisibility(
        width: CGFloat,
        preference: LibrarySidebarPreference,
        current: LibrarySidebarVisibility
    ) -> LibrarySidebarVisibility {
        switch preference {
        case .shown:
            return .visible
        case .hidden:
            return .hidden
        case .automatic:
            if width < 960 { return .hidden }
            if width > 1_040 { return .visible }
            return current
        }
    }

    /// The explicit preference View › Show Sidebar / Hide Sidebar sets: the other of what shows now.
    static func preference(toggling visibility: LibrarySidebarVisibility) -> LibrarySidebarPreference {
        visibility == .visible ? .hidden : .shown
    }
}

struct LibraryView: View {
    @Bindable private var session: CaptureSession
    @Bindable private var commands: LibraryWindowCommands
    @State private var selectedScope: LibraryScope? = .recentClips
    /// The rows selected in every list but Recently Deleted. Exactly one opens in the editor.
    @State private var selectedEntryIDs: Set<ItemID> = []
    @State private var inspectorPresented = false
    @State private var applicationNames = ApplicationNames()
    /// A snippet or clip to select once its list shows: Show Snippet, Show in Recent Clips and quick access's Show in
    /// Library switch lists first.
    @State private var pendingReveal: ContentRef?
    /// The deleted facet selected in Recently Deleted: one at a time, and exactly that facet.
    @State private var selectedDeleted: DeletedFacetIdentity?
    @State private var pendingPermanentDeletion: TrashFacetSnapshot?
    @State private var collectionEditorMode: CollectionEditorMode?
    @State private var collectionPendingDeletion: CollectionSnapshot?
    @State private var sidebarPreference: LibrarySidebarPreference = .automatic
    @State private var sidebarVisibility: LibrarySidebarVisibility = .visible
    @State private var splitVisibility: NavigationSplitViewVisibility = .all
    @State private var bodyFocus = BodyFocusRequestState()
    @State private var availableWidth: CGFloat = 1_120
    @FocusState private var sidebarHasFocus: Bool
    /// The list of items has the keyboard: the text column gives it back as it closes from its own text.
    @FocusState private var listHasFocus: Bool
    @State private var searchPresented = false
    @State private var searchScope: LibrarySearchScope = .allContent
    /// What was made of the open item, beside it in the detail: the text in an image, or a translation.
    @State private var resultColumn: LibraryResultColumn
    /// What the rows say of what was made of their items.
    @State private var resultMarks: LibraryResultMarks
    @State private var templateUse: TemplateUseCoordinator?

    /// `preferences` are quick access's, which Settings edits: recognized text is laid out as they say.
    init(session: CaptureSession, commands: LibraryWindowCommands = LibraryWindowCommands(),
         preferences: QuickAccessPreferences? = nil) {
        _session = Bindable(wrappedValue: session)
        _commands = Bindable(wrappedValue: commands)
        _resultMarks = State(initialValue: LibraryResultMarks(derivedText: { [weak session] in session?.derivedText }))
        _resultColumn = State(initialValue: LibraryResultColumn(services: { [weak session, weak commands] in
            session?.libraryResultColumnServices(preferences: preferences, announce: { commands?.announce($0) })
        }))
    }

    private var libraryLayout: some View {
        GeometryReader { geometry in
            NavigationSplitView(columnVisibility: $splitVisibility) {
                librarySidebar
                .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 260)
            } content: {
                // The system draws the columns' backgrounds, the sidebar's glass and the scroll edges under the toolbar.
                contentColumn
                    .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 420)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .toolbar { contentToolbar }
            } detail: {
                detailColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .inspector(isPresented: $inspectorPresented) {
                        inspector
                            .inspectorColumnWidth(
                                min: availableWidth < 1_000 ? 180 : 220,
                                ideal: availableWidth < 1_000 ? 190 : 250,
                                max: availableWidth < 1_000 ? 210 : 320
                            )
                            .toolbar { inspectorToolbar }
                    }
                    .toolbar { detailToolbar }
            }
            .onAppear {
                availableWidth = geometry.size.width
                updateSidebar(for: geometry.size.width)
            }
            .onChange(of: geometry.size.width) { _, width in
                availableWidth = width
                updateSidebar(for: width)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: splitVisibility) { _, visibility in
            let next: LibrarySidebarVisibility = visibility == .all ? .visible : .hidden
            guard next != sidebarVisibility else { return }
            sidebarVisibility = next
            sidebarPreference = next == .visible ? .shown : .hidden
        }
    }

    private var presentedLibrary: some View {
        libraryLayout
        .sheet(isPresented: exportStatusPresentation) {
            if let coordinator = session.exportCoordinator {
                ExportStatusView(coordinator: coordinator)
            }
        }
        .sheet(item: $collectionEditorMode) { mode in
            CollectionEditorSheet(mode: mode) { name, color in
                guard let workspace = session.libraryWorkspace else { return false }
                switch mode {
                case .create:
                    return await workspace.createCollection(CollectionDraft(name: name, color: color))
                case .edit(let snapshot):
                    return await workspace.editCollection(snapshot, name: name, color: color)
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { templateUse != nil },
            set: {
                if !$0 {
                    templateUse?.cancel()
                    templateUse = nil
                }
            }
        )) {
            if let templateUse {
                PromptTemplateForm(coordinator: templateUse)
            }
        }
        .confirmationDialog(
            collectionPendingDeletion.map { "Delete “\($0.value.name)”?" } ?? "Delete Collection?",
            isPresented: Binding(
                get: { collectionPendingDeletion != nil },
                set: { if !$0 { collectionPendingDeletion = nil } }
            ),
            presenting: collectionPendingDeletion
        ) { collection in
            Button("Delete Collection", role: .destructive) {
                deleteCollection(collection)
            }
            Button("Cancel", role: .cancel) { collectionPendingDeletion = nil }
        } message: { _ in
            Text("Its snippets stay in the library. Snippets that are in no other collection appear in Unfiled.")
        }
        .confirmationDialog(
            pendingPermanentDeletion.map(RecentlyDeletedPresentation.permanentConfirmationTitle)
                ?? "Permanently Delete Item?",
            isPresented: Binding(
                get: { pendingPermanentDeletion != nil },
                set: { if !$0 { pendingPermanentDeletion = nil } }
            ),
            presenting: pendingPermanentDeletion
        ) { row in
            Button("Delete Permanently", role: .destructive) {
                pendingPermanentDeletion = nil
                Task { _ = await session.maintenance?.permanentlyDelete(row.identity) }
            }
            Button("Cancel", role: .cancel) { pendingPermanentDeletion = nil }
        } message: { row in
            Text(RecentlyDeletedPresentation.permanentConfirmationMessage(for: row))
        }
    }

    private var selectionLibrary: some View {
        presentedLibrary
        .onChange(of: selectedScope) { previous, scope in
            // A list cannot be deselected: the one chosen stays, and so do the subtitle and the library's list.
            guard let scope else {
                selectedScope = previous
                return
            }
            guard previous != nil else { return }
            selectedEntryIDs.removeAll()
            selectedDeleted = nil
            updateExportContext()
            session.libraryWorkspace?.updateScope(scope)
            revealPending()
        }
        .onChange(of: selectedEntryIDs) { _, _ in updateExportContext() }
        .onChange(of: session.libraryWorkspace?.entries.map(\.ref) ?? []) { _, _ in
            updateExportContext()
            // The rows say what was kept of their items, read for the items listed as the list changes.
            resultMarks.read(for: session.libraryWorkspace?.entries ?? [])
        }
    }

    /// The sidebar's commands, and what the window and its menus show of the list chosen.
    private var listLibrary: some View {
        selectionLibrary
        // The window's subtitle names the list. SwiftUI's toolbar bridge writes the subtitle from this, when the view
        // joins the window and as its bars change, and the controller writes it as the list changes: both the same.
        .navigationSubtitle(listSubtitle)
        .onChange(of: listSubtitle, initial: true) { _, subtitle in commands.showListTitle(subtitle) }
        .onChange(of: listContext, initial: true) { _, context in
            commands.updateListContext(
                scope: context.scope, sections: context.sections, sidebarIsVisible: context.sidebarIsVisible
            )
        }
        .onChange(of: commands.previousListRequest) { _, _ in moveList(-1) }
        .onChange(of: commands.nextListRequest) { _, _ in moveList(1) }
        .onChange(of: commands.listRequest) { _, request in
            if let request { selectedScope = request.scope }
        }
        .onChange(of: commands.sidebarFocusRequest) { _, _ in sidebarHasFocus = true }
        .onChange(of: commands.searchRequest) { _, _ in searchPresented = true }
        .onChange(of: searchPresented, initial: true) { _, presented in commands.updateSearchPresented(presented) }
        .onChange(of: searchScope) { _, scope in session.libraryWorkspace?.updateSearchScope(scope) }
        .onChange(of: commands.sidebarToggleRequest) { _, _ in toggleSidebar() }
        .onChange(of: commands.newCollectionRequest) { _, _ in
            if session.libraryWorkspace != nil { collectionEditorMode = .create }
        }
        .onChange(of: session.libraryWorkspace.map(ObjectIdentifier.init)) { _, opened in
            // A list chosen while the library was still opening is the one it opens on.
            guard opened != nil, let selectedScope else { return }
            session.libraryWorkspace?.updateScope(selectedScope)
        }
        .onChange(of: session.libraryWorkspace?.scope) { previous, scope in
            // The library changed lists itself: it left a deleted collection, or Unfiled with the last collection, or it
            // went to the list a new snippet or Show in Library shows.
            guard previous != nil, let scope, scope != selectedScope else { return }
            selectedScope = scope
        }
        .onChange(of: session.libraryWorkspace?.revealed) { _, reveal in
            // Show in Library from quick access: the sidebar takes the item's list first, then the list takes its row.
            guard let reveal else { return }
            pendingReveal = reveal.ref
            if selectedScope == reveal.scope { revealPending() } else { selectedScope = reveal.scope }
        }
    }

    private struct ListContext: Equatable {
        let scope: LibraryScope
        let sections: [[LibrarySidebar.ListEntry]]
        let sidebarIsVisible: Bool
    }

    private var listContext: ListContext {
        ListContext(scope: selectedScope ?? .recentClips, sections: listSections,
                    sidebarIsVisible: sidebarVisibility == .visible)
    }

    private var listSections: [[LibrarySidebar.ListEntry]] {
        LibrarySidebar.sections(
            collections: session.libraryWorkspace?.collections.map { ($0.value.id, $0.value.name) } ?? []
        )
    }

    /// The item commands from the menus act on the selection; the menus show what it allows.
    private var itemLibrary: some View {
        listLibrary
        .onChange(of: itemContext, initial: true) { _, context in commands.updateItemContext(context) }
        .onChange(of: commands.favoriteRequest) { _, _ in toggleFavorite() }
        .onChange(of: commands.collectionRequest) { _, request in
            guard let request else { return }
            if request.createsCollection {
                collectionEditorMode = .create
            } else if let id = request.collectionID {
                toggleCollection(id)
            }
        }
        .onChange(of: commands.removeFromCollectionRequest) { _, _ in
            guard let workspace = session.libraryWorkspace, !selectionState.refs.isEmpty else { return }
            Task { await workspace.removeFromCollection(selectionState.refs) }
        }
        .onChange(of: commands.kindRequest) { _, request in
            guard let request else { return }
            session.libraryWorkspace?.editor?.setKind(request.kind)
        }
        .onChange(of: commands.showLinkedRequest) { _, _ in
            if let linked = selectionState.linked { show(linked) }
        }
        .onChange(of: commands.deleteRequest) { _, _ in
            guard let workspace = session.libraryWorkspace else { return }
            moveToRecentlyDeleted(selectedEntries(workspace), workspace: workspace)
        }
        .onChange(of: commands.inspectorToggleRequest) { _, _ in inspectorPresented.toggle() }
        .onChange(of: commands.recoverRequest) { _, _ in
            if let row = selectedDeletedRow { recover(row) }
        }
        .onChange(of: commands.permanentDeleteRequest) { _, _ in
            if let row = selectedDeletedRow { pendingPermanentDeletion = row }
        }
    }

    /// What was made of the open item, beside it: the text in an image, or a translation. Shown from the menus,
    /// copied, saved and stopped from them, closed with Escape and as the detail moves on. What VoiceOver hears of its
    /// jobs, a view of its own follows, so the library doesn't follow every step of a job.
    private var resultColumnLibrary: some View {
        itemLibrary
        .onChange(of: commands.extractTextRequest) { _, _ in extractTextFromSelection() }
        .onChange(of: commands.translationRequest) { _, request in
            if let request { translateSelection(into: request.code) }
        }
        .onChange(of: commands.engineRequest) { _, request in
            // For the item the menu listed the engines for: one selected since doesn't get it.
            guard let request, request.isFor(selectionState) else { return }
            switch request.operation {
            case .extractText: extractTextFromSelection(with: request.choice)
            case .translate: translateSelection(into: nil, with: request.choice)
            }
        }
        .onChange(of: commands.closeResultColumnRequest) { _, _ in resultColumn.close() }
        .onChange(of: commands.stopResultColumnRequest) { _, _ in resultColumn.stop() }
        .onChange(of: commands.copyResultTextRequest) { _, _ in resultColumn.copy() }
        .onChange(of: commands.saveResultTextRequest) { _, _ in Task { await resultColumn.saveAsSnippet() } }
        .onChange(of: detailRef) { _, ref in
            resultColumn.follow(ref, itemText: session.libraryWorkspace?.editor?.body)
        }
        // A column the detail no longer shows beside its item, as when the item can no longer be read, closes.
        .onChange(of: resultColumnIsShown) { _, shown in
            if !shown, resultColumn.ref != nil { resultColumn.close() }
        }
        // The languages are read again each time the window shows, and as the library changes, as a language may be
        // downloaded meanwhile.
        .onChange(of: commands.shownGeneration, initial: true) { _, _ in
            resultColumn.languages.showAgain(in: session.derivedText)
            // Rows listed before the window first showed are read now; those read before aren't read again, as what
            // was made meanwhile shows from the jobs.
            resultMarks.read(for: session.libraryWorkspace?.entries ?? [])
        }
        .onChange(of: session.libraryWorkspace.map(ObjectIdentifier.init)) { _, _ in
            resultColumn.languages.showAgain(in: session.derivedText)
            readResultMarksAgain()
        }
        // Settings cleared every saved result: the rows' marks, the column, and the languages told from an image's
        // text read again.
        .onChange(of: session.derivedText?.clearedResults) { _, _ in
            resultColumn.languages.showAgain(in: session.derivedText)
            readResultMarksAgain()
            resultColumn.savedResultsCleared()
        }
        .onAppear {
            let column = resultColumn
            commands.resultColumnHasText = { [weak column] in column?.text != nil }
            commands.resultColumnName = { [weak column] in column?.resultName ?? "Text" }
            commands.resultColumnQuestion = { [weak column] in column?.menuQuestion }
            commands.answerResultQuestion = { [weak column] in column?.answerQuestion(send: $0) }
            commands.keepResultAnswer = { [weak column] in column?.setKeepsAnswer($0) }
            commands.languageMenuForSelection = { languageMenuForSelection() }
            commands.engineMenuForSelection = { engineMenuForSelection($0) }
        }
        // Those closures hold the view, which holds the commands: let go of them with the view.
        .onDisappear {
            commands.languageMenuForSelection = { nil }
            commands.engineMenuForSelection = { _ in nil }
        }
        .background { LibraryResultColumnAnnouncer(resultColumn: resultColumn) }
    }

    var body: some View {
        resultColumnLibrary
        .onChange(of: commands.newSnippetRequest) { _, _ in
            startNewSnippet(focusGeneration: commands.newSnippetFocusGeneration)
        }
        .onChange(of: commands.saveRequest) { _, _ in saveCurrentEditor() }
        .onChange(of: commands.copyRequest) { _, _ in copyCurrentEditor() }
        .onChange(of: commands.openRequest) { _, request in
            guard let request else { return }
            Task { await session.libraryWorkspace?.open(request) }
        }
        .onChange(of: commands.exportLibraryRequest, initial: true) { _, request in
            if request > 0 { beginExport(selectedOnly: false) }
        }
        .onChange(of: commands.exportSelectedRequest, initial: true) { _, request in
            if request > 0 { beginExport(selectedOnly: true) }
        }
        .onAppear { updateExportContext() }
        .disabled(session.libraryWorkspace?.isClosing == true)
    }

    private var exportStatusPresentation: Binding<Bool> {
        Binding(
            get: { session.exportCoordinator?.presentsStatus == true },
            set: { presented in
                guard !presented else { return }
                guard let coordinator = session.exportCoordinator else { return }
                if case .exporting = coordinator.phase {
                    coordinator.cancel()
                } else {
                    coordinator.dismissResult()
                }
            }
        )
    }

    private func updateExportContext() {
        commands.updateExportContext(
            refs: currentExportRefs(),
            isRecentlyDeleted: selectedScope == .recentlyDeleted
        )
    }

    private func currentExportRefs() -> [ContentRef] {
        guard selectedScope != .recentlyDeleted, let workspace = session.libraryWorkspace else { return [] }
        return selectedEntries(workspace).map(\.ref)
    }

    private func beginExport(selectedOnly: Bool) {
        guard selectedScope != .recentlyDeleted,
              let coordinator = session.exportCoordinator,
              let workspace = session.libraryWorkspace else { return }
        let requested = currentExportRefs()
        if selectedOnly && requested.isEmpty { return }

        coordinator.start {
            if workspace.editor?.isComposing == true
                || (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true {
                throw ExportPreparationError.compositionInProgress
            }
            if selectedOnly, currentExportRefs() != requested {
                throw ExportPreparationError.selectionChanged
            }

            let editorRef = workspace.editor?.ref
            let flushed: ContentRef?
            do {
                flushed = try await workspace.flush()
            } catch {
                throw ExportPreparationError.saveFailed
            }
            guard selectedOnly else { return .allVisible }
            return try ExportSelectionResolver.selectedScope(
                requested: requested,
                editorRef: editorRef,
                flushedRef: flushed,
                displayed: currentExportRefs()
            )
        }
    }

    /// Clipboard, Snippets and Collections sections, then Recently Deleted on its own. Unfiled follows the collections
    /// while there is any: without one it would only repeat All Snippets.
    private var librarySidebar: some View {
        List(selection: $selectedScope) {
            Section(WorkflowText.value("Clipboard", "剪贴板")) {
                Label(WorkflowText.value("Recent Clips", "最近记录"), systemImage: "clock")
                    .badge(count(of: .recentClips))
                    .tag(LibraryScope.recentClips)
            }
            Section(WorkflowText.value("Snippets", "片段")) {
                Label(WorkflowText.value("All Snippets", "全部片段"), systemImage: "bookmark")
                    .badge(count(of: .allSnippets))
                    .tag(LibraryScope.allSnippets)
                Label(WorkflowText.value("Favorites", "收藏"), systemImage: "star")
                    .badge(count(of: .favorites))
                    .tag(LibraryScope.favorites)
            }
            Section {
                if let workspace = session.libraryWorkspace {
                    ForEach(workspace.collections, id: \.value.id) { collection in
                        collectionSidebarRow(collection, workspace: workspace)
                            .badge(count(of: .collection(collection.value.id)))
                            .tag(LibraryScope.collection(collection.value.id))
                    }
                    if !workspace.collections.isEmpty {
                        Label(WorkflowText.value("Unfiled", "未分类"), systemImage: "tray")
                            .badge(count(of: .uncategorized))
                            .tag(LibraryScope.uncategorized)
                    }
                }
            } header: {
                collectionsHeader
            }
            Section {
                Label(WorkflowText.value("Recently Deleted", "最近删除"), systemImage: "trash")
                    .badge(count(of: .recentlyDeleted))
                    .tag(LibraryScope.recentlyDeleted)
            }
        }
        .listStyle(.sidebar)
        .focused($sidebarHasFocus)
        .accessibilityIdentifier("LibrarySidebar")
        .task {
            await session.libraryWorkspace?.refreshCollections()
            // Recently Deleted's count, before the list is first opened.
            await session.maintenance?.refreshTrash()
        }
    }

    /// The Collections heading and its button for a new collection; right-clicking the heading offers the same.
    private var collectionsHeader: some View {
        HStack {
            Text(WorkflowText.value("Collections", "集合"))
            Spacer()
            Button {
                collectionEditorMode = .create
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help("New Collection")
            .accessibilityLabel("New Collection")
            .accessibilityIdentifier("AddCollection")
            .disabled(session.libraryWorkspace == nil)
        }
        // A sidebar heading otherwise reads as one text, and its button cannot be reached on its own.
        .accessibilityElement(children: .contain)
        .contextMenu {
            Button("New Collection…") { collectionEditorMode = .create }
                .disabled(session.libraryWorkspace == nil)
        }
    }

    private func collectionSidebarRow(
        _ collection: CollectionSnapshot,
        workspace: LibraryWorkspace
    ) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.collection(collection.value.color))
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(collection.value.name)
                .lineLimit(1)
                .accessibilityLabel(collection.value.name)
                .help(collection.value.name)
        }
        .accessibilityLabel(collection.value.name)
        .accessibilityIdentifier("CollectionRow-\(collection.value.id.rawValue.uuidString)")
        .contextMenu {
            Button("Rename Collection") { collectionEditorMode = .edit(collection) }
            Button("Move Up") {
                Task { _ = await workspace.reorderCollection(collection, offset: -1) }
            }
            .disabled(workspace.collections.first?.value.id == collection.value.id)
            Button("Move Down") {
                Task { _ = await workspace.reorderCollection(collection, offset: 1) }
            }
            .disabled(workspace.collections.last?.value.id == collection.value.id)
            Divider()
            Button("Delete Collection", role: .destructive) {
                collectionPendingDeletion = collection
            }
        }
    }

    private func deleteCollection(_ collection: CollectionSnapshot) {
        collectionPendingDeletion = nil
        // The library leaves the list if it goes with the collection, and the sidebar follows (`listLibrary`).
        Task { _ = await session.libraryWorkspace?.deleteCollection(collection) }
    }

    /// The list the sidebar chooses. Why new copies are not kept shows over it, unless it is Recently Deleted, which new
    /// copies never reach.
    private var contentColumn: some View {
        VStack(spacing: 0) {
            if selectedScope != .recentlyDeleted, let notice = session.captureNotice { captureNoticeLine(notice) }
            if let message = session.maintenance?.message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.regularMaterial)
                    .accessibilityIdentifier("RecentlyDeletedMessage")
            }
            librarySearchBar
            scopeColumn
        }
    }

    /// Search belongs to the list it filters. Keeping it in that column prevents the inspector's tracking separator
    /// from crossing the field, and leaves the detail toolbar for actions on the open item.
    private var librarySearchBar: some View {
        VStack(spacing: 6) {
            LibrarySearchField(
                text: searchBinding,
                isPresented: $searchPresented,
                prompt: searchPrompt,
                focusRequest: commands.searchRequest
            )
            .frame(height: 28)
            if searchPresented, selectedScope != .recentlyDeleted {
                Picker("Search Scope", selection: $searchScope) {
                    searchScopeOptions
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("LibrarySearchScope")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityIdentifier("LibrarySearchBar")
    }

    @ViewBuilder
    private var scopeColumn: some View {
        if selectedScope == .recentlyDeleted {
            if let maintenance = session.maintenance {
                RecentlyDeletedView(
                    maintenance: maintenance, query: session.libraryWorkspace?.query ?? "",
                    selection: $selectedDeleted,
                    onRecover: { recover($0) },
                    onDeletePermanently: { pendingPermanentDeletion = $0 }
                )
            } else {
                ContentUnavailableView {
                    Label("Recently Deleted Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("Keeptide couldn't check deleted items right now.")
                }
                .accessibilityIdentifier("RecentlyDeletedUnavailable")
            }
        } else if let workspace = session.libraryWorkspace {
            snippetList(workspace, recentStyle: selectedScope == .recentClips)
        } else if let error = session.libraryInitializationError {
            ContentUnavailableView {
                Label("Keeptide Couldn't Open the Library", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            }
            .accessibilityIdentifier("LibraryInitializationError")
        } else {
            ProgressView("Preparing library…")
        }
    }

    /// Why new copies are not kept, while that is so. While they are kept, nothing is said.
    private func captureNoticeLine(_ notice: String) -> some View {
        VStack(spacing: 0) {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .accessibilityIdentifier("CaptureStatus")
            Divider()
        }
        .background(.regularMaterial)
    }

    /// The open item, or what the selection is when no single item is open: several items, one that could not be read,
    /// or none.
    @ViewBuilder
    private var detailColumn: some View {
        VStack(spacing: 0) {
            detailActionBar
            detailContent
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if selectedScope == .recentlyDeleted {
            if let row = selectedDeletedRow {
                deletedItemCard(row)
            } else {
                ContentUnavailableView { Text("No Item Selected") }
                    .accessibilityIdentifier("RecentlyDeletedDetail")
            }
        } else if let workspace = session.libraryWorkspace, selectedEntryIDs.count > 1 {
            ContentUnavailableView { Text(multipleSelectionTitle(workspace)) }
                .accessibilityIdentifier("LibraryMultipleSelection")
        } else if let workspace = session.libraryWorkspace, let selected = selectedEntryIDs.first,
                  workspace.unavailableItemID == selected {
            ContentUnavailableView {
                Label(selectedScope == .recentClips ? "Clip Unavailable" : "Item Unavailable",
                      systemImage: "exclamationmark.triangle")
            } description: {
                Text("It may have been deleted or changed elsewhere.")
            }
            .accessibilityIdentifier("LibraryItemUnavailable")
        } else if let workspace = session.libraryWorkspace, let editor = workspace.editor {
            let focusRequest = bodyFocus.request(for: editor.sessionID, documentID: editor.draftID)
            MemoEditorView(
                editor: editor,
                workspace: workspace,
                resultColumn: resultColumn,
                returnFocusToList: { listHasFocus = true },
                openLanguageMenu: { openLanguageMenu(in: $0, at: $1) },
                openEngineMenu: { openEngineMenu(in: $0, at: $1) },
                copyLiveText: { copyLiveText($0) },
                contentKind: editorContentKind(editor, in: workspace),
                previewService: session.previewService,
                linkPreviews: session.linkPreviews,
                fileAccessStore: session.fileAccessStore,
                fileAccessIdentity: session.fileAccessIdentity,
                applicationNames: applicationNames,
                titleFocusRequest: commands.openRequest?.focusTitle == true && commands.openRequest?.ref == editor.ref
                    ? commands.openRequest?.generation ?? 0 : 0,
                bodyFocusRequest: focusRequest,
                shouldFocusBody: {
                    bodyFocus.isCurrent(
                        sessionID: editor.sessionID,
                        documentID: editor.draftID,
                        request: focusRequest,
                        generation: commands.focusGeneration
                    )
                },
                onBodyFocusAccepted: { sessionID, documentID, request in
                    bodyFocus.consume(
                        sessionID: sessionID,
                        documentID: documentID,
                        request: request
                    )
                },
                onShowInspector: { inspectorPresented = true },
                onShow: { ref in show(ref) }
            )
            .id(editor.sessionID)
        } else {
            ContentUnavailableView { Text(selectedScope == .recentClips ? "No Clip Selected" : "No Snippet Selected") }
        }
    }

    /// Info (⌃⌘I): the open snippet's type, collection, favorite mark and note, and the open item's details.
    @ViewBuilder
    private var inspector: some View {
        if let workspace = session.libraryWorkspace, selectedScope != .recentlyDeleted {
            LibraryInspector(workspace: workspace, selectionCount: selectedEntryIDs.count,
                             applicationNames: applicationNames, onShow: { show($0) },
                             onNewCollection: { collectionEditorMode = .create })
        } else if let row = selectedDeletedRow {
            Form {
                Section("Deleted") {
                    LabeledContent("Kind", value: RecentlyDeletedPresentation.facetName(row.identity.facet))
                    LabeledContent("Deleted", value: row.deletedAt.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Removed On",
                                   value: row.purgeAfter.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Recover", value: row.canRestore
                        ? "Available"
                        : "Unavailable — \(RecentlyDeletedPresentation.restoreUnavailableReason(for: row))")
                }
            }
            .formStyle(.grouped)
            .accessibilityIdentifier("LibraryInspector")
        } else {
            Form {
                Text("No Item Selected").foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .accessibilityIdentifier("LibraryInspector")
        }
    }

    /// The selected deleted facet, while it is still in Recently Deleted.
    private var selectedDeletedRow: TrashFacetSnapshot? {
        guard selectedScope == .recentlyDeleted, let selectedDeleted else { return nil }
        return session.maintenance?.trash.first { $0.identity == selectedDeleted }
    }

    private func recover(_ row: TrashFacetSnapshot) {
        guard row.canRestore, let maintenance = session.maintenance else { return }
        Task { _ = await maintenance.restore(row.identity) }
    }

    /// A deleted item is not previewed: its title, what it was, and when it goes, with what can be done.
    private func deletedItemCard(_ row: TrashFacetSnapshot) -> some View {
        ContentUnavailableView {
            Label(row.title.isEmpty ? "Untitled" : row.title,
                  systemImage: RecentlyDeletedPresentation.symbolName(row.identity.facet))
        } description: {
            VStack(spacing: 4) {
                Text(RecentlyDeletedPresentation.facetName(row.identity.facet))
                Text("Deleted \(row.deletedAt.formatted(date: .abbreviated, time: .shortened))")
                Text("Removed on \(row.purgeAfter.formatted(date: .abbreviated, time: .shortened))")
                if !row.canRestore {
                    Text("Recover: Unavailable — \(RecentlyDeletedPresentation.restoreUnavailableReason(for: row))")
                        .accessibilityIdentifier("RestoreUnavailableReason")
                }
            }
        } actions: {
            Button("Recover") { recover(row) }
                .disabled(!row.canRestore || session.maintenance?.isWorking == true)
            Button("Delete Permanently…", role: .destructive) { pendingPermanentDeletion = row }
                .disabled(session.maintenance?.isWorking == true)
        }
        .accessibilityIdentifier("RecentlyDeletedDetail")
    }

    /// "3 Clips Selected", "2 Snippets Selected", or "4 Items Selected" for clips and snippets found together.
    private func multipleSelectionTitle(_ workspace: LibraryWorkspace) -> String {
        let facets = Set(selectedEntries(workspace).map(\.ref.facet))
        let noun = facets == [.history] ? "Clips" : facets == [.memo] ? "Snippets" : "Items"
        return "\(selectedEntryIDs.count) \(noun) Selected"
    }

    /// Over the list: while the sidebar is hidden, a menu at the toolbar's leading edge chooses the list; then the
    /// group that creates, New Snippet.
    @ToolbarContentBuilder
    private var contentToolbar: some ToolbarContent {
        if sidebarVisibility == .hidden {
            ToolbarItem(placement: .navigation) { scopeMenu }
        }
        ToolbarItem {
            Button {
                commands.requestNewSnippet()
            } label: {
                adaptiveToolbarLabel(
                    WorkflowText.value("New Snippet", "新建片段"), systemImage: "plus"
                )
            }
            .help(WorkflowText.value("New Snippet", "新建片段"))
            .accessibilityIdentifier("NewSnippet")
            // From Recently Deleted too: the new snippet goes to Unfiled, and All Snippets shows it.
            .disabled(session.libraryWorkspace == nil)
        }
        ToolbarItem { filterMenu }
    }

    /// The window toolbar keeps only the inspector control. Actions on the current item live in the detail header,
    /// where the inspector's tracking separator cannot divide their group.
    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        ToolbarSpacer(.flexible)
        if !inspectorPresented {
            ToolbarItem { inspectorToggle }
        }
    }

    /// The inspector owns its visible toggle while open, as native split-column toolbars own controls on each side
    /// of their separator. A flexible spacer keeps it at the inspector's trailing edge.
    @ToolbarContentBuilder
    private var inspectorToolbar: some ToolbarContent {
        if inspectorPresented {
            ToolbarSpacer(.flexible)
            ToolbarItem { inspectorToggle }
        }
    }

    private var inspectorToggle: some View {
        Button { inspectorPresented.toggle() } label: {
            Label("Info", systemImage: "info.circle")
        }
        .help(inspectorPresented ? "Hide Inspector" : "Show Inspector")
        .accessibilityIdentifier("ToggleInspector")
    }

    @ViewBuilder
    private var detailActionBar: some View {
        if selectedScope == .recentlyDeleted {
            deletedActionBar
        } else if session.libraryWorkspace?.editor != nil || !selectionState.refs.isEmpty {
            itemActionBar(selectionState)
        }
    }

    /// Recently Deleted keeps its actions with the selected deleted item.
    private var deletedActionBar: some View {
        let row = selectedDeletedRow
        let isWorking = session.maintenance?.isWorking == true
        return actionBar {
            Button { if let row { recover(row) } } label: {
                Label("Recover", systemImage: "arrow.uturn.backward.circle")
            }
            .help(row.map { $0.canRestore ? "Recover" : RecentlyDeletedPresentation.restoreUnavailableReason(for: $0) }
                ?? "Recover")
            .accessibilityIdentifier("RestoreDeletedItem")
            .disabled(row?.canRestore != true || isWorking)

            Button { pendingPermanentDeletion = row } label: {
                Label("Delete Permanently…", systemImage: "trash.slash")
            }
            .help("Delete Permanently…")
            .accessibilityIdentifier("PermanentlyDeleteItem")
            .disabled(row == nil || isWorking)
        }
    }

    /// Commands for the current selection stay together inside the detail column at every window width.
    private func itemActionBar(_ state: LibrarySelectionState) -> some View {
        actionBar {
            if let editor = session.libraryWorkspace?.editor, !editor.isReadOnly, let ref = editor.ref {
                Button { commands.requestTitleFocus(for: ref) } label: {
                    adaptiveToolbarLabel(
                        WorkflowText.value("Rename", "重命名"), systemImage: "pencil"
                    )
                }
                .accessibilityIdentifier("RenameLibrarySnippet")
            }
            if session.libraryWorkspace?.editor?.kind == .promptTemplate,
               let ref = session.libraryWorkspace?.editor?.ref {
                Button { fillTemplate(ref) } label: {
                    Label(WorkflowText.value("Fill and Copy…", "填写并复制…"), systemImage: "text.badge.plus")
                }
                .help(promptTemplateDiagnostic(for: session.libraryWorkspace?.editor)
                      ?? "Fill and Copy Prompt Template…")
                .accessibilityIdentifier("FillPromptTemplate")
                .disabled(promptTemplateDiagnostic(for: session.libraryWorkspace?.editor) != nil)
            }
            Button { copySelection() } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .help(state.copyHelp)
            .accessibilityIdentifier("CopyLibraryItem")
            .disabled(!state.canCopy)

            Button { saveSelection() } label: {
                Label("Save as Snippet", systemImage: "bookmark")
            }
            .help(state.saveHelp)
            .accessibilityIdentifier("SaveHistoryAsSnippet")
            .disabled(!state.canSave)

            Button { toggleFavorite() } label: {
                Label(state.favoriteTitle, systemImage: state.isFavorite ? "star.fill" : "star")
            }
            .help(state.favoriteTitle)
            .accessibilityIdentifier("SnippetFavoriteToggle")
            .disabled(!state.canFavorite)

            Menu {
                collectionMenu(memberships: state.memberships)
            } label: {
                Label(state.collectionTitle, systemImage: "folder")
            }
            .help(state.hasCollections ? state.collectionTitle : "Create a collection first.")
            .accessibilityIdentifier("CollectionMenu")
            .disabled(!state.canFile)

            Button { translateSelection(into: nil) } label: {
                Label("Translate", systemImage: "translate")
            }
            .help(translateHelp(state))
            .accessibilityIdentifier("TranslateLibraryItem")
            .disabled(!canTranslate(state))
        }
    }

    private func actionBar<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            content()
            Spacer(minLength: 0)
        }
        .labelStyle(.iconOnly)
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("LibraryItemActionBar")
    }

    /// The toolbar's Translate says why the selection can't be translated, where it can't.
    private func translateHelp(_ state: LibrarySelectionState) -> String {
        if canTranslate(state) { return "Translate this item (⌘T)" }
        guard state.refs.count == 1, let workspace = session.libraryWorkspace, let selected = state.refs.first,
              let kind = workspace.entries.first(where: { $0.id == selected.itemID })?.kind else {
            return "Select one text or image to translate."
        }
        return kind == .url || kind == .file ? "Links and files can't be translated." : "This item can't be translated."
    }

    /// The collections and New Collection…, each collection checked when all of the selection is in it. Choosing
    /// one adds the selection to it, saving a clip not yet saved, or takes it out when all of it is in it already.
    @ViewBuilder
    private func collectionMenu(memberships: [Set<CollectionID>]) -> some View {
        let collections = session.libraryWorkspace?.collections.map(\.value) ?? []
        ForEach(CollectionMenu.make(collections: collections, memberships: memberships)) { entry in
            switch entry.role {
            case .separator:
                Divider()
            case .newCollection:
                Button(entry.title) { collectionEditorMode = .create }
            case .collection(let id):
                Toggle(entry.title, isOn: Binding(get: { entry.isChecked }, set: { _ in toggleCollection(id) }))
            }
        }
    }

    /// The search field's prompt names what an empty search lists, and Recently Deleted says it matches titles.
    private var searchPrompt: String {
        switch selectedScope ?? .recentClips {
        case .recentClips: WorkflowText.value("Search Recent Clips", "搜索最近记录")
        case .allSnippets: WorkflowText.value("Search Snippets", "搜索片段")
        case .favorites: WorkflowText.value("Search Favorites", "搜索收藏")
        case .uncategorized: WorkflowText.value("Search Unfiled", "搜索未分类")
        case .recentlyDeleted: WorkflowText.value("Search Recently Deleted by Title", "按标题搜索最近删除")
        case .collection: WorkflowText.value("Search “\(currentScopeTitle)”", "搜索“\(currentScopeTitle)”")
        }
    }

    /// All Content never includes deleted items, so Recently Deleted's search has no scope bar.
    @ViewBuilder
    private var searchScopeOptions: some View {
        if selectedScope != .recentlyDeleted {
            Text("All Content").tag(LibrarySearchScope.allContent)
            Text("This View").tag(LibrarySearchScope.thisView)
        }
    }

    /// The sidebar's lists in its order and sections, and New Collection… after them. ⌘L opens the same lists from
    /// AppKit (`LibraryWindowController.makeListMenu`), finding this menu by its help.
    private var scopeMenu: some View {
        Menu {
            ForEach(Array(listSections.enumerated()), id: \.offset) { index, section in
                if index > 0 { Divider() }
                ForEach(section, id: \.scope) { list in
                    Button {
                        selectedScope = list.scope
                    } label: {
                        Label(list.title, systemImage: list.symbolName)
                    }
                }
            }
            Divider()
            Button {
                collectionEditorMode = .create
            } label: {
                Label("New Collection…", systemImage: "plus")
            }
            .disabled(session.libraryWorkspace == nil)
        } label: {
            Label(currentScopeTitle, systemImage: scopeSymbol)
                .lineLimit(1)
        }
        .help(LibrarySidebar.chooseListHelp)
        .accessibilityLabel("Library Scope: \(currentScopeTitle)")
        .accessibilityIdentifier("LibraryScopeMenu")
    }

    /// The chosen list's symbol, as the sidebar shows it; a collection's is a folder.
    private var scopeSymbol: String {
        let scope = selectedScope ?? .recentClips
        if scope.collectionID != nil { return "folder" }
        return listSections.joined().first { $0.scope == scope }?.symbolName ?? "list.bullet"
    }

    private var listSubtitle: String {
        LibrarySidebar.listSubtitle(for: selectedScope ?? .recentClips, named: currentScopeTitle)
    }

    private var currentScopeTitle: String {
        guard let selectedScope else { return WorkflowText.value("Library", "资料库") }
        switch selectedScope {
        case .recentClips: return WorkflowText.value("Recent Clips", "最近记录")
        case .favorites: return WorkflowText.value("Favorites", "收藏")
        case .allSnippets: return WorkflowText.value("All Snippets", "全部片段")
        case .uncategorized: return WorkflowText.value("Unfiled", "未分类")
        case .recentlyDeleted: return WorkflowText.value("Recently Deleted", "最近删除")
        case .collection(let id):
            return session.libraryWorkspace?.collections.first(where: { $0.value.id == id })?.value.name
                ?? WorkflowText.value("Collection", "集合")
        }
    }

    private var searchBinding: Binding<String> {
        Binding(
            get: { session.libraryWorkspace?.query ?? "" },
            set: { value in session.libraryWorkspace?.updateQuery(value) }
        )
    }

    /// ⌘[ and ⌘]: the previous or next list in the sidebar, stopping at either end.
    private func moveList(_ offset: Int) {
        let collections = session.libraryWorkspace?.collections.map(\.value.id) ?? []
        guard let next = LibrarySidebar.scope(offset, from: selectedScope ?? .recentClips, collections: collections)
        else { return }
        selectedScope = next
    }

    /// View › Show Sidebar / Hide Sidebar: an explicit choice, kept whatever the window's width.
    private func toggleSidebar() {
        sidebarPreference = LibraryLayoutPolicy.preference(toggling: sidebarVisibility)
        updateSidebar(for: availableWidth)
    }

    private func updateSidebar(for width: CGFloat) {
        let next = LibraryLayoutPolicy.sidebarVisibility(
            width: width,
            preference: sidebarPreference,
            current: sidebarVisibility
        )
        sidebarVisibility = next
        splitVisibility = next == .visible ? .all : .doubleColumn
    }

    /// ⌘N, here or from quick access: the new snippet goes where the list asked for, or the list shown, puts it, and
    /// that list is shown (`LibraryScope.newSnippetScope`).
    private func startNewSnippet(focusGeneration: Int) {
        let requestedScope = commands.newSnippetScope ?? selectedScope ?? .recentClips
        Task {
            await session.libraryWorkspace?.startNew(in: requestedScope)
            guard commands.focusGeneration == focusGeneration else { return }
            guard let editor = session.libraryWorkspace?.editor else { return }
            bodyFocus.request(
                sessionID: editor.sessionID,
                documentID: editor.draftID,
                generation: focusGeneration
            )
        }
    }

    /// ⌘S: saves the snippet being edited, or saves the selected clips as snippets.
    private func saveCurrentEditor() {
        guard let workspace = session.libraryWorkspace else { return }
        guard workspace.editor?.isReadOnly == true else {
            Task { _ = try? await workspace.flush() } // The workspace keeps the draft and says why it failed.
            return
        }
        saveSelection()
    }

    /// Copy Entire Item copies the open item, saved first.
    private func copyCurrentEditor() {
        Task { _ = await session.libraryWorkspace?.copyCurrent(mode: .original) }
    }

    // MARK: The selection's actions

    private func selectedEntries(_ workspace: LibraryWorkspace) -> [LibraryEntry] {
        workspace.entries.filter { selectedEntryIDs.contains($0.id) }
    }

    private var selectionState: LibrarySelectionState {
        guard selectedScope != .recentlyDeleted, let workspace = session.libraryWorkspace else {
            return LibrarySelectionState()
        }
        let open = workspace.editor.flatMap { editor in
            editor.ref.map {
                LibrarySelectionState.OpenItem(ref: $0, details: editor.details, kind: editor.kind,
                                               isReadOnly: editor.isReadOnly)
            }
        }
        var entries = selectedEntries(workspace)
        if selectedEntryIDs.isEmpty, let open {
            // Nothing selected, as after writing a new snippet: the actions apply to the item the detail shows.
            entries = [workspace.entries.first { $0.ref == open.ref } ?? LibraryEntry(
                id: open.ref.itemID, ref: open.ref, title: "", snippet: nil, lastCopiedAt: Date(), kind: .text,
                isMemo: open.ref.facet == .memo
            )]
        }
        // Only selected rows move to Recently Deleted, from the list.
        return .make(entries: entries, open: open, hasCollections: !workspace.collections.isEmpty,
                     canDelete: session.maintenance != nil && !selectedEntryIDs.isEmpty)
    }

    private var itemContext: LibraryItemContext {
        let state = selectionState
        return LibraryItemContext(
            selection: state,
            collectionEntries: CollectionMenu.make(
                collections: session.libraryWorkspace?.collections.map(\.value) ?? [],
                memberships: state.memberships
            ),
            removableCollection: removableCollection(for: state),
            inspectorIsPresented: inspectorPresented,
            isRecentlyDeleted: selectedScope == .recentlyDeleted,
            deleted: selectedDeletedRow,
            canExtractText: canExtractText(state),
            canTranslate: canTranslate(state),
            resultColumnIsOpen: resultColumnIsShown
        )
    }

    /// The open text, while the detail shows it in the editor: what a translation is beside.
    private var detailTextRef: ContentRef? {
        guard let ref = detailRef, let workspace = session.libraryWorkspace, let editor = workspace.editor,
              editor.body != nil, (editor.details?.integrity ?? .complete) == .complete,
              !LibraryContentPresentation.showsTypedPreview(isReadOnly: editor.isReadOnly, hasBody: true,
                                                            kind: editorContentKind(editor, in: workspace))
        else { return nil }
        return ref
    }

    /// Whether the result column shows beside the item it is for: the text in an image beside the image, and a
    /// translation beside the image or the text.
    private var resultColumnIsShown: Bool {
        guard let ref = resultColumn.ref else { return false }
        switch resultColumn.showing {
        case .text?: return ref == detailImageRef
        case .translation?: return ref == detailImageRef || ref == detailTextRef
        case nil: return false
        }
    }

    /// Whether Translate acts on the selection: one text or image whose content can be read, in a library that
    /// translates. The detail shows it, or is still to open it.
    private func canTranslate(_ state: LibrarySelectionState) -> Bool {
        guard state.canTranslate, session.derivedText != nil, let selected = state.refs.first else { return false }
        if let open = detailRef, open.itemID == selected.itemID { return detailImageRef != nil || detailTextRef != nil }
        return true
    }

    /// Item › Translate, Translate To and Translate With: the selected item's translation beside it once it is open, into
    /// the language with `code` where one is chosen, made with the engine `choice` where one is.
    private func translateSelection(into code: String?, with choice: EngineChoice? = nil) {
        let state = selectionState
        guard canTranslate(state), let workspace = session.libraryWorkspace, let selected = state.refs.first,
              let entry = workspace.entries.first(where: { $0.id == selected.itemID }) else { return }
        translate(entry, into: code, workspace: workspace, with: choice)
    }

    /// Translate for a row: it opens in the detail unless it is open, and its translation shows beside it once the
    /// detail shows it, into the language with `code` where one is chosen, made with the engine `choice` where one is.
    private func translate(_ entry: LibraryEntry, into code: String?, workspace: LibraryWorkspace,
                           with choice: EngineChoice? = nil) {
        func open(_ ref: ContentRef, isImage: Bool, text: String?) {
            if let choice {
                resultColumn.translate(with: choice, for: ref, isImage: isImage, itemText: text)
            } else if let code {
                resultColumn.chooseLanguage(code, for: ref, isImage: isImage, itemText: text)
            } else {
                resultColumn.showTranslation(ref, isImage: isImage, itemText: text)
            }
        }
        func show() {
            guard let ref = detailImageRef ?? detailTextRef, ref.itemID == entry.id else { return }
            if ref == detailImageRef { return open(ref, isImage: true, text: nil) }
            // A text is translated as the editor shows it: what was typed is saved first, as a copy saves it.
            guard workspace.editor?.isComposing != true else { return NSSound.beep() }
            Task {
                let flushed = try? await workspace.flush()
                guard let saved = (flushed ?? nil) ?? workspace.editor?.ref, saved.itemID == entry.id,
                      saved == detailTextRef else { return }
                open(saved, isImage: false, text: workspace.editor?.body)
            }
        }
        if let open = detailRef, open.itemID == entry.id { return show() }
        selectedEntryIDs = [entry.id]
        Task {
            await workspace.select(entry.id)
            guard selectedEntryIDs == [entry.id] else { return }
            show()
        }
    }

    /// The languages to translate the selected item into, as Translate To lists them, marked for that item once its
    /// language is told: the language its translation shows in, or else the one translations are made in, chosen.
    private func languageMenuForSelection() -> TranslationLanguageMenu? {
        guard let ref = detailImageRef ?? detailTextRef else {
            return resultColumn.languages.menu(for: nil, chosen: resultColumn.translationTarget)
        }
        if ref == resultColumn.ref, resultColumn.showing == .translation {
            resultColumn.readLanguageMarks()
            return resultColumn.languageMenu
        }
        if let derivedText = session.derivedText {
            let text = ref == detailImageRef ? derivedText.recognizedText(in: ref)
                : session.libraryWorkspace?.editor?.body
            resultColumn.languages.readMarks(for: ref, text: { text }, in: derivedText)
        }
        return resultColumn.languages.menu(for: ref, chosen: resultColumn.translationTarget)
    }

    /// The translation's title: the languages to translate the item shown into, below the title.
    private func openLanguageMenu(in view: NSView, at point: NSPoint) {
        let column = resultColumn
        commands.showLanguageMenu(column.languageMenu, view, point) { [weak column] code in
            column?.chooseLanguage(code)
        }
    }

    /// The column's subtitle: the engines to make what it shows with, below the subtitle.
    private func openEngineMenu(in view: NSView, at point: NSPoint) {
        guard let chooser = resultColumn.engineChooser() else { return }
        commands.showEngineMenu(chooser.engines, chooser.title, view, point, chooser.choose)
    }

    /// The item the detail shows, while it shows one: not several, none, one that couldn't be read, or a deleted one.
    private var detailRef: ContentRef? {
        guard selectedScope != .recentlyDeleted, selectedEntryIDs.count <= 1, let workspace = session.libraryWorkspace,
              let editor = workspace.editor else { return nil }
        if let selected = selectedEntryIDs.first, workspace.unavailableItemID == selected { return nil }
        return editor.ref
    }

    /// The open image, while the detail shows it as an image: what the text column is beside. Not an image that
    /// couldn't be read, nor a snippet whose text body the detail shows in its place.
    private var detailImageRef: ContentRef? {
        guard let ref = detailRef, let workspace = session.libraryWorkspace, let editor = workspace.editor,
              editorContentKind(editor, in: workspace) == .image,
              (editor.details?.integrity ?? .complete) == .complete,
              LibraryContentPresentation.showsTypedPreview(isReadOnly: editor.isReadOnly, hasBody: editor.body != nil,
                                                           kind: .image)
        else { return nil }
        return ref
    }

    /// Whether Extract Text acts on the selection: one image whose content can be read, in a library that recognizes
    /// text. The detail shows it as an image, or is still to open it.
    private func canExtractText(_ state: LibrarySelectionState) -> Bool {
        guard state.canExtractText, session.derivedText != nil, let selected = state.refs.first else { return false }
        if let open = detailRef, open.itemID == selected.itemID { return detailImageRef != nil }
        return true
    }

    /// Item › Extract Text and Extract Text With: the text in the selected image, beside it once it is open, made with
    /// the engine `choice` where one is.
    private func extractTextFromSelection(with choice: EngineChoice? = nil) {
        let state = selectionState
        guard canExtractText(state), let workspace = session.libraryWorkspace, let selected = state.refs.first,
              let entry = workspace.entries.first(where: { $0.id == selected.itemID }) else { return }
        extractText(from: entry, workspace: workspace, with: choice)
    }

    /// Extract Text for a row: its image opens in the detail unless it is open, and its text shows beside it once the
    /// detail shows the image, made with the engine `choice` where one is.
    private func extractText(from entry: LibraryEntry, workspace: LibraryWorkspace, with choice: EngineChoice? = nil) {
        func show(_ ref: ContentRef) {
            if let choice { resultColumn.extractText(with: choice, for: ref) } else { resultColumn.showText(ref) }
        }
        if let open = detailRef, open.itemID == entry.id {
            if let ref = detailImageRef { show(ref) }
            return
        }
        selectedEntryIDs = [entry.id]
        Task {
            await workspace.select(entry.id)
            guard selectedEntryIDs == [entry.id], let ref = detailImageRef, ref.itemID == entry.id else { return }
            show(ref)
        }
    }

    /// What Item › Extract Text With and Translate With offer for the selected item, and where Extract Text and
    /// Translate send it.
    private func engineMenuForSelection(_ operation: DerivedTextOperation) -> ActionMenu.Engines? {
        let selected = selectionState.refs.first
        let entry = selected.flatMap { ref in session.libraryWorkspace?.entries.first { $0.id == ref.itemID } }
        return resultColumn.engines(for: operation, of: entry, marks: resultMarks)
    }

    private func copySelection() {
        guard let workspace = session.libraryWorkspace, let ref = selectionState.refs.first else { return }
        Task { _ = await workspace.copy(ref) }
    }

    private func saveSelection() {
        guard let workspace = session.libraryWorkspace else { return }
        let refs = selectionState.refs.isEmpty ? [workspace.editor?.ref].compactMap { $0 } : selectionState.refs
        Task { await workspace.saveAsSnippets(refs) }
    }

    /// ⌘D and the toolbar's star: a clip not yet saved is saved as a favorite snippet.
    private func toggleFavorite() {
        let state = selectionState
        guard state.canFavorite, !state.refs.isEmpty, let workspace = session.libraryWorkspace else { return }
        Task { await workspace.setFavorite(of: state.refs, to: !state.isFavorite) }
    }

    /// Choosing a collection in a collection menu: the selection joins it, or leaves it when all of it is in it.
    private func toggleCollection(_ id: CollectionID) {
        let state = selectionState
        toggle(id, refs: state.refs, memberships: state.memberships)
    }

    private func toggle(_ id: CollectionID, refs: [ContentRef], memberships: [Set<CollectionID>]) {
        guard let workspace = session.libraryWorkspace, !refs.isEmpty,
              let collection = workspace.collections.first(where: { $0.value.id == id }) else { return }
        if CollectionMenu.isEveryOne(of: memberships, in: id) {
            Task { await workspace.remove(refs, from: collection) }
        } else {
            Task { await workspace.add(refs, to: collection) }
        }
    }

    /// The collection being browsed, while the selection has a snippet in it: Remove from “Prompts” takes it out.
    private func removableCollection(for state: LibrarySelectionState) -> CollectionValue? {
        guard let id = selectedScope?.collectionID,
              let collection = session.libraryWorkspace?.collections.first(where: { $0.value.id == id })?.value,
              state.memberships.contains(where: { $0.contains(id) }) else { return nil }
        return collection
    }

    /// Show Snippet and Show in Recent Clips: the list that holds `ref`, with it selected and open.
    private func show(_ ref: ContentRef) {
        let scope: LibraryScope = ref.facet == .memo ? .allSnippets : .recentClips
        pendingReveal = ref
        if selectedScope == scope { revealPending() } else { selectedScope = scope }
    }

    private func revealPending() {
        guard let ref = pendingReveal else { return }
        pendingReveal = nil
        selectedEntryIDs = [ref.itemID]
        Task { await session.libraryWorkspace?.open(ref) }
    }

    /// ⌫ in a list: in a collection the selection leaves the collection, as an album's photos leave the album;
    /// elsewhere it moves to Recently Deleted.
    private func deleteFromList(_ workspace: LibraryWorkspace) {
        let entries = selectedEntries(workspace)
        guard !entries.isEmpty else { return }
        if selectedScope?.collectionID != nil {
            Task { await workspace.removeFromCollection(entries.map(\.ref)) }
        } else {
            moveToRecentlyDeleted(entries, workspace: workspace)
        }
    }

    @ViewBuilder
    private func recoveredDrafts(_ workspace: LibraryWorkspace) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice = workspace.recoveryNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("DraftRecoveryNotice")
            }
            Label("Recovered drafts", systemImage: "arrow.counterclockwise.circle")
                .font(.headline)
            ForEach(workspace.recoveredDrafts) { draft in
                Button {
                    Task { await workspace.recoverDraft(draft.id) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(draft.title.isEmpty ? "Untitled Draft" : draft.title)
                        if let preview = draft.bodyPreview, !preview.isEmpty {
                            Text(preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(.regularMaterial)
        .accessibilityIdentifier("RecoveredDrafts")
    }

    @ViewBuilder
    private func snippetList(_ workspace: LibraryWorkspace, recentStyle: Bool = false) -> some View {
        VStack(spacing: 0) {
            actionStatusLine(workspace)
            filterStatusLine(workspace)
            if !workspace.recoveredDrafts.isEmpty || workspace.recoveryNotice != nil {
                recoveredDrafts(workspace)
                Divider()
            }
            if workspace.isUpdatingCollections {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Updating collections…").font(.callout)
                    Spacer()
                }
                .padding(10)
                .background(.regularMaterial)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("LibraryUpdatingCollections")
            }
            if let message = workspace.message {
                HStack {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                    Spacer()
                    if workspace.editor?.status == .failed {
                        Button("Retry") { saveCurrentEditor() }
                    }
                }
                .padding(10)
                .background(.regularMaterial)
                .accessibilityIdentifier("LibraryFailureMessage")
            }
            if workspace.isLoading {
                ProgressView().controlSize(.small).padding(8)
            }
            if workspace.entries.isEmpty, !workspace.isLoading {
                emptyList(workspace, recentStyle: recentStyle)
            } else {
                HStack {
                    Text(workspace.query.isEmpty
                         ? currentScopeTitle
                         : WorkflowText.value("Search Results", "搜索结果"))
                    Spacer()
                    Text(WorkflowText.value("\(workspace.entries.count) items", "\(workspace.entries.count) 项"))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("LibraryListSummary")
                List(selection: entrySelection(workspace)) {
                    ForEach(workspace.entries) { entry in
                        entryRow(entry, workspace: workspace, recentStyle: recentStyle)
                    }
                }
                .listStyle(.inset)
                .focused($listHasFocus)
                .onDeleteCommand { deleteFromList(workspace) }
                .accessibilityIdentifier("SnippetList")
            }
        }
    }

    // MARK: Counts and the Filter

    /// A list's count from the search index; 0, which shows no badge, while the index cannot give true ones.
    /// Recently Deleted counts what it holds.
    private func count(of scope: LibraryScope) -> Int {
        if scope == .recentlyDeleted { return session.maintenance?.trash.count ?? 0 }
        guard let counts = session.libraryWorkspace?.counts else { return 0 }
        switch scope {
        case .recentClips: return counts.clips
        case .allSnippets: return counts.snippets
        case .favorites: return counts.favorites
        case .uncategorized: return counts.unfiled
        case .collection(let id): return counts.collections[id] ?? 0
        case .recentlyDeleted: return 0
        }
    }

    private var currentFilter: LibraryFilter { session.libraryWorkspace?.filter ?? LibraryFilter() }

    private func updateFilter(_ change: (inout LibraryFilter) -> Void) {
        guard let workspace = session.libraryWorkspace else { return }
        var filter = workspace.filter
        change(&filter)
        workspace.setFilter(filter)
    }

    /// "Favorites, Text, Safari": what the filter keeps.
    private var filterSummary: String {
        let filter = currentFilter
        var names = filter.favoritesOnly && LibraryFilter.offersFavoritesOnly(in: selectedScope ?? .recentClips)
            ? ["Favorites"] : []
        names += ContentKind.filters.filter(filter.kinds.contains).map(\.filterTitle)
        if let app = filter.sourceApp { names.append(applicationNames.name(for: app) ?? app) }
        return names.joined(separator: ", ")
    }

    /// Favorites Only, the types and the source apps, as Mail filters a mailbox: the list's own toolbar item.
    private var filterMenu: some View {
        let filter = currentFilter
        let scope = selectedScope ?? .recentClips
        var apps = session.libraryWorkspace?.sourceApps ?? []
        if let chosen = filter.sourceApp, !apps.contains(chosen) { apps.insert(chosen, at: 0) }
        return Menu {
            Toggle(isOn: Binding(get: { filter.favoritesOnly }, set: { on in updateFilter { $0.favoritesOnly = on } })) {
                Label("Favorites Only", systemImage: "star")
            }
            .disabled(!LibraryFilter.offersFavoritesOnly(in: scope))
            Divider()
            Toggle("All Types", isOn: Binding(get: { filter.kinds.isEmpty }, set: { _ in updateFilter { $0.kinds = [] } }))
            ForEach(ContentKind.filters, id: \.self) { kind in
                Toggle(isOn: Binding(
                    get: { filter.kinds.contains(kind) },
                    set: { on in updateFilter { if on { $0.kinds.insert(kind) } else { $0.kinds.remove(kind) } } }
                )) {
                    Label(kind.filterTitle, systemImage: kind.symbolName)
                }
            }
            Divider()
            Menu("Source App") {
                Toggle("Any App", isOn: Binding(
                    get: { filter.sourceApp == nil }, set: { _ in updateFilter { $0.sourceApp = nil } }
                ))
                if !apps.isEmpty { Divider() }
                ForEach(apps, id: \.self) { app in
                    Toggle(applicationNames.name(for: app) ?? app, isOn: Binding(
                        get: { filter.sourceApp == app }, set: { on in updateFilter { $0.sourceApp = on ? app : nil } }
                    ))
                }
            }
            if filter.isActive {
                Divider()
                Button("Clear Filter") { updateFilter { $0 = LibraryFilter() } }
            }
        } label: {
            adaptiveToolbarLabel(
                WorkflowText.value("Filter", "筛选"),
                systemImage: filter.isActive
                    ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
            )
        }
        .help(filter.isActive ? WorkflowText.value("Filtered by \(filterSummary)", "筛选条件：\(filterSummary)")
              : WorkflowText.value("Filter", "筛选"))
        .accessibilityIdentifier("LibraryFilterMenu")
        .disabled(session.libraryWorkspace == nil || scope == .recentlyDeleted)
    }

    /// The design-size window names its primary toolbar actions. At the minimum supported width the same controls
    /// keep their stable accessibility names and compact to symbols, leaving the document columns inside the window.
    @ViewBuilder
    private func adaptiveToolbarLabel(_ title: String, systemImage: String) -> some View {
        if availableWidth >= 1_000 {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                Text(title)
            }
            .fixedSize()
        } else {
            Image(systemName: systemImage)
                .accessibilityLabel(title)
        }
    }

    /// Over a filtered list, what it is filtered by, and the way back.
    @ViewBuilder
    private func filterStatusLine(_ workspace: LibraryWorkspace) -> some View {
        if workspace.filter.isActive, !filterSummary.isEmpty {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Label("Filtered by \(filterSummary)", systemImage: "line.3.horizontal.decrease.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button("Clear") { updateFilter { $0 = LibraryFilter() } }
                        .controlSize(.small)
                        .accessibilityIdentifier("ClearLibraryFilter")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .accessibilityIdentifier("LibraryFilterStatus")
                Divider()
            }
        }
    }

    /// Copies text selected in an image's Live Text through Keeptide, as the result column's Copy does, so that it
    /// doesn't come back as a clip. A failure beeps.
    private func copyLiveText(_ text: String) {
        guard session.pasteService?.copyText(text) == true else { return NSSound.beep() }
        commands.announce("Copied")
    }

    /// What the store kept of the items listed is read again, as the library changed.
    private func readResultMarksAgain() {
        resultMarks.forget()
        resultMarks.read(for: session.libraryWorkspace?.entries ?? [])
    }

    /// One row of a list, with its menu; the last row asks for the next page.
    private func entryRow(_ entry: LibraryEntry, workspace: LibraryWorkspace, recentStyle: Bool) -> some View {
        LibraryEntryRow(
            entry: entry,
            sourceAppName: entry.sourceApp.flatMap { applicationNames.name(for: $0) },
            collections: showsCollections(workspace)
                ? CollectionBadge.collections(entry.collectionIDs, in: workspace.collections.map(\.value)) : [],
            resultMarks: resultMarks,
            previewService: session.previewService,
            linkPreviews: session.linkPreviews
        )
        .tag(entry.id)
        .accessibilityIdentifier(recentStyle ? "RecentClipRow" : "LibraryEntryRow")
        .contextMenu {
            entryActions(for: contextEntries(entry, workspace: workspace), workspace: workspace)
        }
        .onAppear {
            guard entry.id == workspace.entries.last?.id, workspace.hasMoreEntries else { return }
            Task { await workspace.loadMore() }
        }
    }

    /// All Snippets, Favorites and results from all content name each snippet's collection; a collection's own
    /// list and Unfiled would only repeat it.
    private func showsCollections(_ workspace: LibraryWorkspace) -> Bool {
        if !workspace.query.isEmpty, searchScope == .allContent { return true }
        return selectedScope == .allSnippets || selectedScope == .favorites
    }

    /// What an empty list holds and how things get there; a search that finds nothing says so in the system's words.
    @ViewBuilder
    private func emptyList(_ workspace: LibraryWorkspace, recentStyle: Bool) -> some View {
        if !workspace.query.isEmpty, searchScope == .thisView {
            ContentUnavailableView {
                Label("No Results for “\(workspace.query)”", systemImage: "magnifyingglass")
            } description: {
                Text("Check the spelling or try a new search.")
            } actions: {
                Button("Search All Content") { searchScope = .allContent }
            }
            .accessibilityIdentifier("LibrarySearchEmptyState")
        } else if !workspace.query.isEmpty {
            ContentUnavailableView.search(text: workspace.query)
                .accessibilityIdentifier("LibrarySearchEmptyState")
        } else if workspace.filter.isActive {
            ContentUnavailableView {
                Label("No Matching Items", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("Nothing in this list matches the filter.")
            } actions: {
                Button("Clear Filter") { updateFilter { $0 = LibraryFilter() } }
            }
            .accessibilityIdentifier("LibraryFilterEmptyState")
        } else {
            let empty = LibraryEmptyList.make(
                for: recentStyle ? .recentClips : selectedScope ?? .allSnippets, named: currentScopeTitle
            )
            ContentUnavailableView {
                Label(empty.title, systemImage: empty.symbol)
            } description: {
                Text(empty.message)
            } actions: {
                if empty.offersNewSnippet {
                    Button("New Snippet") { commands.requestNewSnippet() }
                }
            }
            .accessibilityIdentifier(empty.identifier)
        }
    }

    /// Every list selects several rows; exactly one opens in the editor.
    private func entrySelection(_ workspace: LibraryWorkspace) -> Binding<Set<ItemID>> {
        Binding(
            get: { selectedEntryIDs },
            set: { itemIDs in
                selectedEntryIDs = itemIDs
                if itemIDs.count == 1, let itemID = itemIDs.first {
                    Task { await workspace.select(itemID) }
                }
            }
        )
    }

    /// A row's context menu acts on the selection when the row is in it, and on the row alone otherwise.
    @ViewBuilder
    private func entryActions(for entries: [LibraryEntry], workspace: LibraryWorkspace) -> some View {
        let refs = entries.map(\.ref)
        let open = workspace.editor.flatMap { editor in
            editor.ref.map {
                LibrarySelectionState.OpenItem(ref: $0, details: editor.details, kind: editor.kind,
                                               isReadOnly: editor.isReadOnly)
            }
        }
        let state = LibrarySelectionState.make(entries: entries, open: open,
                                               hasCollections: !workspace.collections.isEmpty,
                                               canDelete: session.maintenance != nil)
        Button("Copy") {
            guard let ref = refs.first else { return }
            Task { _ = await workspace.copy(ref) }
        }
        .disabled(!state.canCopy)
        if entries.count == 1, workspace.editor?.kind == .promptTemplate,
           let ref = refs.first {
            Button("Fill and Copy…") { fillTemplate(ref) }
                .disabled(workspace.editor?.ref?.itemID != ref.itemID
                          || promptTemplateDiagnostic(for: workspace.editor) != nil)
        }
        if state.savesIntoCollection {
            Button("Save as Snippet") { Task { await workspace.saveAsSnippets(refs) } }
                .disabled(!state.canSave)
        }
        if entries.count == 1, let entry = entries.first, entry.ref.facet == .memo {
            Button("Rename Snippet…") { commands.requestTitleFocus(for: entry.ref) }
        }
        Menu(state.collectionTitle) {
            ForEach(CollectionMenu.make(collections: workspace.collections.map(\.value),
                                        memberships: state.memberships)) { entry in
                switch entry.role {
                case .separator:
                    Divider()
                case .newCollection:
                    Button(entry.title) { collectionEditorMode = .create }
                case .collection(let id):
                    Toggle(entry.title, isOn: Binding(get: { entry.isChecked }, set: { _ in
                        toggle(id, refs: refs, memberships: state.memberships)
                    }))
                }
            }
        }
        .disabled(entries.isEmpty)
        if let collection = removableCollection(for: state) {
            Button("Remove from “\(collection.name)”") {
                Task { await workspace.removeFromCollection(refs) }
            }
        }
        Button(state.favoriteTitle) {
            Task { await workspace.setFavorite(of: refs, to: !state.isFavorite) }
        }
        .disabled(!state.canFavorite)
        let extracts = canExtractText(state), translates = canTranslate(state)
        if let entry = entries.first, extracts || translates {
            Divider()
            // A view of its own: what it asks of the engines and languages is worked out as the menu opens, not each
            // time the row is drawn.
            LibraryRowResultItems(
                entry: entry, canExtractText: extracts, canTranslate: translates, resultColumn: resultColumn,
                resultMarks: resultMarks,
                extractText: { extractText(from: entry, workspace: workspace, with: $0) },
                translate: { translate(entry, into: $0, workspace: workspace, with: $1) }
            )
        }
        if let linked = state.linked {
            Divider()
            Button(state.linkedTitle) { show(linked) }
        }
        Divider()
        Button("Move to Recently Deleted", role: .destructive) {
            moveToRecentlyDeleted(entries, workspace: workspace)
        }
        .disabled(!state.canDelete)
    }

    private func fillTemplate(_ ref: ContentRef) {
        guard let library = session.libraryService, let paste = session.pasteService else { return }
        if let message = promptTemplateDiagnostic(for: session.libraryWorkspace?.editor) {
            commands.announce(message)
            return
        }
        Task { @MainActor in
            do {
                let committedRef = try await session.libraryWorkspace?.focusLost()
                if let committedRef, committedRef.itemID != ref.itemID { throw StoreError.staleReference }
                let stableRef = committedRef ?? ref
                let identity = try await library.controller.identity()
                let coordinator = TemplateUseCoordinator(library: library, paste: paste)
                templateUse = coordinator
                await coordinator.begin(
                    ref: stableRef, expecting: identity,
                    session: paste.beginSession(target: nil), delivery: .copy,
                    completion: { _ in
                        if templateUse === coordinator { templateUse = nil }
                    }
                )
                if case .finished = coordinator.phase { templateUse = nil }
            } catch {
                commands.announce("This prompt template could not be opened.")
            }
        }
    }

    private func moveToRecentlyDeleted(_ entries: [LibraryEntry], workspace: LibraryWorkspace) {
        guard let maintenance = session.maintenance, !entries.isEmpty else { return }
        Task {
            for entry in entries {
                let removed = await workspace.moveToRecentlyDeleted(entry.ref) { ref in
                    await maintenance.remove(ref)
                }
                guard removed else { break }
            }
            selectedEntryIDs.removeAll()
        }
    }

    private func contextEntries(_ entry: LibraryEntry, workspace: LibraryWorkspace) -> [LibraryEntry] {
        if selectedEntryIDs.contains(entry.id) {
            let selected = selectedEntries(workspace)
            if !selected.isEmpty { return selected }
        }
        return [entry]
    }

    /// What the last action did ("Copied", "Saved to “Prompts”"), or why the clips could not be read, at the top of
    /// every list but Recently Deleted.
    @ViewBuilder
    private func actionStatusLine(_ workspace: LibraryWorkspace) -> some View {
        if let actionMessage = workspace.actionMessage ?? session.actionMessage {
            VStack(spacing: 0) {
                Label(actionMessage, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .accessibilityIdentifier("CaptureActionStatus")
                Divider()
            }
        }
    }

    private func editorContentKind(
        _ editor: MemoEditorSession,
        in workspace: LibraryWorkspace
    ) -> ContentKind {
        guard let ref = editor.ref else { return .text }
        return workspace.entries.first(where: { $0.ref == ref })?.kind
            ?? workspace.entries.first(where: { $0.id == ref.itemID })?.kind
            ?? .text
    }
}

/// What a link's row reads its link again for: another item or version, or loading previews turned on or off.
private struct LinkRowRead: Equatable {
    let ref: ContentRef
    let loadsPreviews: Bool
}

/// One row of a list: what the item is, its title, an excerpt, and a line with the time the list is ordered by,
/// where it came from and its collection. A clip saved as a snippet carries a bookmark; a favorite snippet a star.
private struct LibraryEntryRow: View {
    let entry: LibraryEntry
    let sourceAppName: String?
    /// The snippet's collections, in the sidebar's order, where the list shows them.
    let collections: [CollectionValue]
    /// What the rows say of what was made of their items: this row's marks follow it.
    let resultMarks: LibraryResultMarks
    /// Where a link's row reads its address and the title it was copied with, and the title its page gave.
    var previewService: PreviewService? = nil
    var linkPreviews: LinkPreviewCenter? = nil
    /// A link's address and the title it was copied with, once read, with what they were read from.
    @State private var link: (ref: ContentRef, detail: ClipDetail)?

    var body: some View {
        let detail = link?.ref == entry.ref ? link?.detail : nil
        let shown = LibraryRowText.link(
            entry, address: detail?.excerpt, copiedTitle: detail?.linkTitle,
            pageTitle: detail?.wholeLink.flatMap { linkPreviews?.state(of: $0).loadedPreview?.title })
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbolName)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(shown.title.isEmpty ? WorkflowText.value("Untitled", "未命名") : shown.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if let excerpt = LibraryRowText.excerpt(for: entry) ?? shown.address {
                    Text(excerpt)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text(metadata)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .help(CollectionBadge.names(of: collections))
                    .accessibilityLabel(spokenMetadata)
            }
            Spacer(minLength: 4)
            LibraryRowMarks(entry: entry, marks: resultMarks)
            marker
        }
        .padding(.vertical, 8)
        .accessibilityIdentifier("LibraryEntryRow")
        // Read again for another version, and when loading previews is turned on.
        .task(id: LinkRowRead(ref: entry.ref, loadsPreviews: linkPreviews?.loadsPreviews == true)) { await readLink() }
    }

    /// Reads a link's address and the title it was copied with as its row shows, and asks for what its page gives once
    /// the row has stayed a moment: rows scrolled past ask for nothing.
    private func readLink() async {
        guard entry.kind == .url, let previewService else { return }
        let ref = entry.ref
        guard let detail = try? await previewService.detail(for: ref, kind: .url, frameSize: .zero),
              !Task.isCancelled else { return }
        link = (ref, detail)
        guard let whole = detail.wholeLink, let linkPreviews, linkPreviews.loadsPreviews else { return }
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        linkPreviews.request(whole)
    }

    private var metadata: AttributedString {
        var line = AttributedString(LibraryRowText.time(for: entry))
        if let sourceAppName { line += AttributedString(" · \(sourceAppName)") }
        return line + CollectionBadge.attributed(collections)
    }

    /// The dots say nothing to VoiceOver; the collections are named instead.
    private var spokenMetadata: String {
        var parts = [LibraryRowText.time(for: entry)]
        if let sourceAppName { parts.append(sourceAppName) }
        if !collections.isEmpty { parts.append("In \(CollectionBadge.names(of: collections))") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var marker: some View {
        if entry.ref.facet == .history, entry.isMemo {
            Image(systemName: "bookmark.fill")
                .foregroundStyle(.secondary)
                .help("Saved as Snippet")
                .accessibilityLabel("Saved as Snippet")
        } else if entry.ref.facet == .memo, entry.isFavorite {
            Image(systemName: "star.fill")
                .foregroundStyle(.yellow)
                .help("Favorite")
                .accessibilityLabel("Favorite")
        }
    }

    private var symbolName: String {
        switch entry.kind {
        case .text: "text.alignleft"
        case .url: "link"
        case .image: "photo"
        case .file: "doc"
        case .other: "square.dashed"
        }
    }
}

extension CollectionBadge {
    /// " · ● Prompts" for one collection; for several, up to three dots and "+N" for the rest. Each dot is drawn in
    /// its collection's colour. Empty for a snippet in none.
    static func attributed(_ collections: [CollectionValue]) -> AttributedString {
        guard !collections.isEmpty else { return AttributedString() }
        var line = AttributedString(" · ")
        for collection in dots(for: collections).shown {
            var dot = AttributedString("●")
            dot.foregroundColor = Color.collection(collection.color)
            line += dot
        }
        let caption = caption(for: collections)
        if !caption.isEmpty { line += AttributedString(" \(caption)") }
        return line
    }
}

/// What a row says under its title, apart from the drawing so it can be tested.
enum LibraryRowText {
    /// A link's row: its title and, where the title isn't its address, the start of the address beneath it. The title
    /// is a saved snippet's own, then the title of the page the link was copied from, then the title its page gave, and
    /// else the row's, the start of the address. `address` is the start of the link's address, once it is read.
    static func link(_ entry: LibraryEntry, address: String?, copiedTitle: String?,
                     pageTitle: String?) -> (title: String, address: String?) {
        guard entry.kind == .url, let address, !address.isEmpty else { return (entry.title, nil) }
        if entry.isMemo, !entry.title.isEmpty, !address.hasPrefix(entry.title) { return (entry.title, address) }
        guard let title = [copiedTitle, pageTitle].compactMap(LinkPreview.shownTitle).first else {
            return (entry.title, nil)
        }
        return (title, address)
    }

    /// The start of the text, or a snippet's note where the text only repeats the title.
    static func excerpt(for entry: LibraryEntry) -> String? {
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = entry.snippet?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !text.isEmpty, text != title { return text }
        let note = entry.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { return note }
        if text.isEmpty, entry.kind == .image { return "Image content" }
        return nil
    }

    /// The time the list is ordered by. A clip: when it was last copied. A snippet: when it was last used from
    /// Keeptide; one never used, when it was written, or for a saved clip, when the clip was last copied.
    static func time(for entry: LibraryEntry, now: Date = Date(), locale: Locale = WorkflowText.locale) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .full
        formatter.locale = locale
        let isChinese = locale.identifier.lowercased().hasPrefix("zh")
        func text(_ english: String, _ simplifiedChinese: String) -> String {
            isChinese ? simplifiedChinese : english
        }
        func ago(_ date: Date) -> String { formatter.localizedString(for: min(date, now), relativeTo: now) }
        if entry.ref.facet == .memo {
            if let used = entry.lastUsedAt {
                return text("Used \(ago(used))", "使用于\(ago(used))")
            }
            if entry.sourceApp == nil {
                return text("Created \(ago(entry.lastCopiedAt))", "创建于\(ago(entry.lastCopiedAt))")
            }
        }
        return text("Copied \(ago(entry.lastCopiedAt))", "复制于\(ago(entry.lastCopiedAt))")
    }
}

/// The open item's preview, with the line pointed at in the Extract Text column marked on its image. It reads the
/// line itself, so that only the preview, not the whole editor, follows the pointer.
private struct LibraryItemPreview: View {
    let resultColumn: LibraryResultColumn
    let ref: ContentRef
    let kind: ContentKind
    let service: PreviewService?
    let fileAccessStore: FileAccessStore?
    let fileAccessIdentity: StoreIdentity?
    let applicationName: String?
    let copyLiveText: @MainActor (String) -> Void
    /// Shows a link's picture and title.
    let linkPreviews: LinkPreviewCenter?

    var body: some View {
        let marksLine = resultColumn.ref == ref && resultColumn.showing == .text
        LibraryContentPreview(ref: ref, kind: kind, service: service, fileAccessStore: fileAccessStore,
                              fileAccessIdentity: fileAccessIdentity, applicationName: applicationName,
                              copyLiveText: copyLiveText, liveTextLine: marksLine ? resultColumn.hoveredLine : nil,
                              linkPreviews: linkPreviews)
    }
}

private struct MemoEditorView: View {
    @Bindable var editor: MemoEditorSession
    @Bindable var workspace: LibraryWorkspace
    /// What was made of the open item, shown beside it while the column is open for it.
    let resultColumn: LibraryResultColumn
    /// Gives the keyboard back to the list, as the result column closes from its own text.
    let returnFocusToList: () -> Void
    /// Opens the menu of languages to translate into at a point in a view.
    let openLanguageMenu: (NSView, NSPoint) -> Void
    /// Opens the menu of engines to make the result column's text with at a point in a view.
    let openEngineMenu: (NSView, NSPoint) -> Void
    /// Copies text selected in an image's Live Text.
    let copyLiveText: @MainActor (String) -> Void
    let contentKind: ContentKind
    let previewService: PreviewService?
    /// Shows a link's picture and title.
    let linkPreviews: LinkPreviewCenter?
    let fileAccessStore: FileAccessStore?
    let fileAccessIdentity: StoreIdentity?
    let applicationNames: ApplicationNames
    let titleFocusRequest: Int
    let bodyFocusRequest: Int
    let shouldFocusBody: @MainActor () -> Bool
    let onBodyFocusAccepted: @MainActor (UUID, UUID, Int) -> Void
    /// Opens the inspector: the header's type, collection and note answer a click there.
    let onShowInspector: () -> Void
    /// Show Snippet and Show in Recent Clips.
    let onShow: (ContentRef) -> Void
    @State private var markdownMode = MarkdownReadingMode.source
    @State private var showsFieldInsertion = false
    @State private var fieldName = ""
    @State private var titleHasFocus = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if workspace.recoveryReviewDraftID == editor.draftID {
                HStack(spacing: 12) {
                    Label("The original snippet changed. Review this draft before saving a separate copy.",
                          systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button("Save Recovered Copy") {
                        Task { _ = await workspace.saveRecoveredCopy() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("SaveRecoveredCopy")
                }
                .padding(12)
                .background(.regularMaterial)
                Divider()
            }
            if let integrity = editor.details?.integrity, integrity != .complete {
                LibraryItemText.unavailableContent(integrity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let ref = editor.ref, showsTypedPreview {
                // The preview keeps its place as the column opens beside it, so it isn't read again.
                // Whether a column shows, not what it shows: the preview isn't laid out again as the column changes.
                LibraryResultSplit(showsColumn: resultColumn.ref == ref && resultColumn.showing != nil) {
                    LibraryItemPreview(
                        resultColumn: resultColumn,
                        ref: ref,
                        kind: contentKind,
                        service: previewService,
                        fileAccessStore: fileAccessStore,
                        fileAccessIdentity: fileAccessIdentity,
                        applicationName: editor.details?.sourceApp.flatMap { applicationNames.name(for: $0) },
                        copyLiveText: copyLiveText,
                        linkPreviews: linkPreviews
                    )
                } column: {
                    LibraryResultColumnView(resultColumn: resultColumn, returnFocusToList: returnFocusToList,
                                            openLanguageMenu: openLanguageMenu, openEngineMenu: openEngineMenu)
                }
            } else if let body = editor.body {
                if editor.kind == .markdown {
                    markdownBar
                    Divider()
                }
                // The editor keeps its place as a translation opens beside it.
                LibraryResultSplit(showsColumn: resultColumn.ref == editor.ref
                                    && resultColumn.showing == .translation) {
                    ZStack {
                        EditorBridge(
                            documentID: editor.draftID,
                            text: body,
                            isCode: editor.kind == .code,
                            templateRanges: compiledTemplate?.fieldSourceRanges ?? [],
                            isEditable: canEditSource,
                            focusRequest: bodyFocusRequest,
                            shouldFocus: { canEditSource && shouldFocusBody() },
                            onChange: { value, isComposing in
                                editor.setBody(value, isComposing: isComposing)
                            },
                            onFocusLost: {
                                Task { _ = try? await workspace.focusLost() }
                            },
                            onFocusAccepted: { documentID, request in
                                onBodyFocusAccepted(editor.sessionID, documentID, request)
                            }
                        )
                        .id(editor.sessionID)
                        .opacity(isShowingMarkdownPreview ? 0 : 1)
                        .allowsHitTesting(!isShowingMarkdownPreview)
                        .accessibilityHidden(isShowingMarkdownPreview)
                        .accessibilityIdentifier("SnippetBodyEditor")

                        if isShowingMarkdownPreview {
                            MarkdownReadingView(documentID: editor.draftID, source: body)
                                .background(Color(nsColor: .textBackgroundColor))
                        }
                    }
                } column: {
                    LibraryResultColumnView(resultColumn: resultColumn, returnFocusToList: returnFocusToList,
                                            openLanguageMenu: openLanguageMenu, openEngineMenu: openEngineMenu)
                }
            } else {
                ContentUnavailableView(
                    "Original content preserved",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("This item has no editable text body. Its original formats remain available for copying.")
                )
                .accessibilityIdentifier("SnippetMetadataOnly")
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: editor.kind) { _, kind in
            if kind != .markdown { markdownMode = .source }
        }
        .onChange(of: titleFocusRequest, initial: true) { _, request in
            if request > 0 { titleHasFocus = true }
        }
        .overlay(alignment: .bottomTrailing) {
            if titleHasFocus {
                HStack(spacing: 8) {
                    Text("⌘S")
                        .font(.caption.monospaced().weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    Text(WorkflowText.value("Save title", "保存标题"))
                    Text("Esc")
                        .font(.caption.monospaced().weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    Text(WorkflowText.value("Cancel", "取消"))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(16)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(WorkflowText.value("Command-S saves the title. Escape cancels.",
                                                       "按 Command-S 保存标题，按 Escape 取消。"))
            }
        }
    }

    private var compiledTemplate: PromptTemplate? {
        guard editor.kind == .promptTemplate, let body = editor.body else { return nil }
        return try? PromptTemplate(source: body)
    }

    private var insertFieldMenu: some View {
        Menu {
            Button(WorkflowText.value("New Field…", "新建填写字段…")) { showsFieldInsertion = true }
            if let fields = compiledTemplate?.fields, !fields.isEmpty {
                Divider()
                ForEach(fields, id: \.name) { field in
                    Button(field.name) { fieldName = field.name; insertTemplateField() }
                }
            }
        } label: {
            Label(WorkflowText.value("Insert Field…", "插入字段…"), systemImage: "text.badge.plus")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(WorkflowText.value("Insert Field…", "插入字段…"))
        .disabled(editor.isComposing)
        .accessibilityIdentifier("InsertTemplateField")
        .popover(isPresented: $showsFieldInsertion) {
            VStack(alignment: .leading, spacing: 12) {
                Text(WorkflowText.value("Field name", "字段名称")).font(.headline)
                TextField(WorkflowText.value("For example, audience", "例如：语言"), text: $fieldName)
                    .frame(width: 240)
                HStack {
                    Button(WorkflowText.value("Cancel", "取消"), role: .cancel) { showsFieldInsertion = false }
                    Spacer()
                    Button(WorkflowText.value("Insert", "插入")) { insertTemplateField() }
                        .keyboardShortcut(.defaultAction).disabled(!isValidTemplateFieldName)
                }
            }.padding(16)
        }
    }

    private var isValidTemplateFieldName: Bool {
        (try? PromptTemplate(source: "{{\(fieldName)}}"))?.fields.count == 1
    }

    private func insertTemplateField() {
        guard isValidTemplateFieldName else { return }
        NotificationCenter.default.post(
            name: .insertPromptTemplateField, object: nil,
            userInfo: ["documentID": editor.draftID, "name": fieldName]
        )
        fieldName = ""
        showsFieldInsertion = false
    }

    /// The title, and one line about the item under it. Actions are in the toolbar and the menus, not here.
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            ComposingTextField(
                text: editor.title,
                placeholder: editor.ref?.facet == .history ? "Clipboard Item" : "Untitled Snippet",
                isEditable: !editor.isReadOnly,
                font: .systemFont(ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize, weight: .semibold),
                focusRequest: titleFocusRequest,
                fieldAccessibilityIdentifier: "SnippetTitleEditor",
                onFocusChange: { titleHasFocus = $0 },
                onChange: editor.setTitle
            )
            // Keep the native field editor at its single-line height. Stretching it to the focus outline's
            // height pins its text and insertion point to the top of the header.
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 7)
            .frame(minWidth: 160, idealWidth: titleFieldWidth, maxWidth: titleFieldWidth,
                   minHeight: 34, idealHeight: 34, maxHeight: 34, alignment: .leading)
            .background(
                titleHasFocus ? Color.accentColor.opacity(0.08) : Color.clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: titleHasFocus ? 2 : 0)
            }
            .padding(.leading, -7)
            .accessibilityIdentifier("SnippetTitleEditor")

            metadataLine
            if let message = promptTemplateDiagnostic(for: editor) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("PromptTemplateDiagnostic")
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleFieldWidth: CGFloat {
        let pointSize = NSFont.preferredFont(forTextStyle: .title2).pointSize
        let units = editor.title.reduce(CGFloat.zero) { count, character in
            count + (character.isASCII ? 0.62 : 1)
        }
        return min(440, max(160, (units * pointSize + 28).rounded(.up)))
    }

    /// A clip: "Text · Safari · 3 formats · Copied 2 hours ago", and Show Snippet once it is saved. A snippet:
    /// "★ Markdown snippet · ● Prompts · Created yesterday", its note, Show in Recent Clips while its clip is there,
    /// and how saving goes.
    private var metadataLine: some View {
        HStack(spacing: 8) {
            if editor.ref?.facet == .history {
                Text(clipMetadata)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let snippet = editor.details?.savedSnippet {
                    Button("Show Snippet") { onShow(snippet.ref) }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("OpenSavedSnippet")
                }
            } else {
                Button(action: onShowInspector) {
                    Text(snippetMetadata)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(.plain)
                .help("Show Inspector")
                .accessibilityIdentifier("SnippetMetadata")
                if canEnableTemplate {
                    Button { editor.setKind(.promptTemplate) } label: {
                        Label(
                            WorkflowText.value("Enable Template", "启用模板"),
                            systemImage: "curlybraces"
                        )
                    }
                    .buttonStyle(.link)
                    .disabled(editor.isComposing)
                    .help(WorkflowText.value(
                        "Turn the {{fields}} in this snippet into fillable values.",
                        "将这个片段中的 {{字段}} 变成可填写的值。"
                    ))
                    .accessibilityIdentifier("UseAsPromptTemplate")
                }
                if !editor.note.isEmpty {
                    Button(action: onShowInspector) {
                        Label("Note", systemImage: "note.text")
                    }
                    .buttonStyle(.plain)
                    .help(editor.note)
                    .accessibilityIdentifier("SnippetNoteLink")
                }
                if case .available(let clip)? = editor.details?.originalClip {
                    Button("Show in Recent Clips") { onShow(clip) }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("ShowInRecentClips")
                }
            }
            Spacer(minLength: 0)
            if editor.kind == .promptTemplate, canEditSource {
                insertFieldMenu
            }
            statusLabel
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(minHeight: 18)
    }

    private var clipMetadata: String {
        var parts = [contentKind.accessibilityName]
        if let details = editor.details {
            if let app = details.sourceApp.flatMap({ applicationNames.name(for: $0) }) { parts.append(app) }
            parts.append(details.integrity == .complete
                ? LibraryItemText.formats(details.formatCount)
                : LibraryItemText.integritySummary(details.integrity))
            let relative = details.lastCopiedAt.formatted(
                .relative(presentation: .named).locale(WorkflowText.locale)
            )
            parts.append(WorkflowText.value("Copied \(relative)", "复制于\(relative)"))
        }
        return parts.joined(separator: " · ")
    }

    private var snippetMetadata: AttributedString {
        let details = editor.details
        var line = AttributedString((details?.isFavorite == true ? "★ " : "") + LibraryItemText.snippetName(editor.kind))
        let ids = editor.ref == nil ? editor.collectionIDs : details?.collectionIDs ?? []
        line += CollectionBadge.attributed(CollectionBadge.collections(ids, in: workspace.collections.map(\.value)))
        if let created = details?.createdAt {
            let relative = created.formatted(.relative(presentation: .named).locale(WorkflowText.locale))
            line += AttributedString(WorkflowText.value(" · Created \(relative)", " · 创建于\(relative)"))
        }
        return line
    }

    private var canEnableTemplate: Bool {
        guard canEditSource, !editor.isComposing,
              editor.kind == .plainText || editor.kind == .prompt,
              let body = editor.body, body.contains("{{"),
              let template = try? PromptTemplate(source: body) else { return false }
        return !template.fields.isEmpty
    }

    /// Source or Preview for a Markdown snippet, over its body, apart from the header.
    private var markdownBar: some View {
        HStack {
            Picker("Markdown view", selection: markdownModeBinding) {
                Text("Source")
                    .tag(MarkdownReadingMode.source)
                    .accessibilityIdentifier("MarkdownModeSource")
                Text("Preview")
                    .tag(MarkdownReadingMode.preview)
                    .accessibilityIdentifier("MarkdownModePreview")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 160)
            .disabled(editor.isComposing || activeTextViewIsComposing)
            .accessibilityIdentifier("MarkdownModePicker")
            .help(
                editor.isComposing || activeTextViewIsComposing
                    ? "Finish text composition before changing view"
                    : "Switch Markdown view"
            )
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(height: 28)
        .background(.bar)
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch editor.status {
        case .clean:
            EmptyView()
        case .saving:
            Label(editor.isComposing ? "Saving draft…" : "Saving…", systemImage: "circle.dotted")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .saved:
            Label("Saved", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed:
            HStack(spacing: 6) {
                Label(editor.failureMessage ?? "Could not save", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                Button("Retry") { Task { _ = try? await workspace.flush() } }
                    .controlSize(.small)
            }
        }
    }

    private var markdownModeBinding: Binding<MarkdownReadingMode> {
        Binding(
            get: { markdownMode },
            set: { mode in
                guard !editor.isComposing, !activeTextViewIsComposing else { return }
                markdownMode = mode
            }
        )
    }

    private var activeTextViewIsComposing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    private var isShowingMarkdownPreview: Bool {
        editor.kind == .markdown && markdownMode == .preview
    }

    private var canEditSource: Bool {
        !editor.isReadOnly && !workspace.isClosing && !isShowingMarkdownPreview
    }

    private var showsTypedPreview: Bool {
        LibraryContentPresentation.showsTypedPreview(
            isReadOnly: editor.isReadOnly,
            hasBody: editor.body != nil,
            kind: contentKind
        )
    }
}

/// The inspector's grouped form. Type, collection, favorite and note belong to the open snippet; Details describe
/// the open item. Several selected items have no single set of details.
private struct LibraryInspector: View {
    private struct PendingKindChange {
        let sessionID: UUID
        let kind: MemoKind
        let materializesInheritedBody: Bool
    }

    @Bindable var workspace: LibraryWorkspace
    let selectionCount: Int
    let applicationNames: ApplicationNames
    let onShow: (ContentRef) -> Void
    let onNewCollection: () -> Void
    @State private var pendingKindChange: PendingKindChange?

    var body: some View {
        Form {
            if selectionCount > 1 {
                Text("Select one snippet to edit its details.")
                    .foregroundStyle(.secondary)
            } else if let editor = workspace.editor {
                if !editor.isReadOnly { snippetSection(editor) }
                detailsSection(editor)
            } else {
                Text("No Item Selected")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("LibraryInspector")
        .confirmationDialog(
            "Convert this snippet?",
            isPresented: Binding(
                get: { pendingKindChange != nil },
                set: { if !$0 { pendingKindChange = nil } }
            )
        ) {
            Button("Convert") {
                guard let pendingKindChange, let editor = workspace.editor,
                      editor.sessionID == pendingKindChange.sessionID else {
                    self.pendingKindChange = nil
                    return
                }
                self.pendingKindChange = nil
                editor.setKind(pendingKindChange.kind)
            }
            Button("Cancel", role: .cancel) { pendingKindChange = nil }
        } message: {
            if pendingKindChange?.materializesInheritedBody == true {
                Text("Keeptide will make an editable text copy for this snippet. The original clipboard item and all of its formats stay unchanged.")
            } else {
                Text("Keeptide will keep the current source characters and convert the snippet's stored text format.")
            }
        }
    }

    private func snippetSection(_ editor: MemoEditorSession) -> some View {
        Section("Snippet") {
            Picker("Type", selection: Binding(get: { editor.kind }, set: { requestKind($0, for: editor) })) {
                Text("Text").tag(MemoKind.plainText)
                Text("Prompt").tag(MemoKind.prompt)
                Text(WorkflowText.value("Prompt Template", "Prompt 模板")).tag(MemoKind.promptTemplate)
                Text("Code").tag(MemoKind.code)
                Text("Markdown").tag(MemoKind.markdown)
            }
            .accessibilityIdentifier("SnippetKindPicker")
            .disabled(editor.isReadOnly || editor.body == nil || editor.isComposing)

            LabeledContent("Collections") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(workspace.collections, id: \.value.id) { collection in
                        Toggle(isOn: membership(editor, in: collection.value.id)) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color.collection(collection.value.color))
                                    .frame(width: 8, height: 8)
                                    .accessibilityHidden(true)
                                Text(collection.value.name)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("CollectionToggle-\(collection.value.id.rawValue.uuidString)")
                    }
                    Button(CollectionMenu.newCollectionTitle, action: onNewCollection)
                        .buttonStyle(.link)
                }
            }
            .accessibilityIdentifier("CollectionChecklist")

            // A new snippet is marked once it is saved.
            Toggle("Favorite", isOn: Binding(
                get: { editor.details?.isFavorite == true },
                set: { value in
                    guard let ref = editor.ref else { return }
                    Task { await workspace.setFavorite(of: [ref], to: value) }
                }
            ))
            .disabled(editor.ref == nil)
            .accessibilityIdentifier("InspectorFavoriteToggle")

            LabeledContent("Note") {
                ComposingTextField(
                    text: editor.note,
                    placeholder: "Optional note",
                    isEditable: true,
                    font: .preferredFont(forTextStyle: .body),
                    isBezeled: true,
                    fieldAccessibilityIdentifier: "SnippetNoteEditor",
                    onChange: editor.setNote
                )
                .frame(height: 22)
                .accessibilityIdentifier("SnippetNoteEditor")
            }
        }
    }

    private func requestKind(_ kind: MemoKind, for editor: MemoEditorSession) {
        guard kind != editor.kind else { return }
        if editor.bodyMode == .inheritedCapture || editor.bodyMode != kind.bodyMode {
            pendingKindChange = PendingKindChange(
                sessionID: editor.sessionID, kind: kind,
                materializesInheritedBody: editor.bodyMode == .inheritedCapture
            )
        } else {
            editor.setKind(kind)
        }
    }

    /// A new snippet is created in the collections checked; a saved one joins or leaves each as it is checked.
    private func membership(_ editor: MemoEditorSession, in id: CollectionID) -> Binding<Bool> {
        Binding(
            get: { (editor.ref == nil ? editor.collectionIDs : editor.details?.collectionIDs ?? []).contains(id) },
            set: { isMember in
                guard let ref = editor.ref else {
                    let others = editor.collectionIDs.filter { $0 != id }
                    editor.setCollectionIDs(isMember ? others + [id] : others)
                    return
                }
                guard let collection = workspace.collections.first(where: { $0.value.id == id }) else { return }
                Task {
                    if isMember {
                        await workspace.add([ref], to: collection)
                    } else {
                        await workspace.remove([ref], from: collection)
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func detailsSection(_ editor: MemoEditorSession) -> some View {
        if let details = editor.details {
            Section("Details") {
                if editor.ref?.facet == .history {
                    if let app = details.sourceApp {
                        LabeledContent("Source", value: applicationNames.name(for: app) ?? app)
                    }
                    LabeledContent("Created", value: details.createdAt.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Last Copied",
                                   value: details.lastCopiedAt.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Copies", value: details.copyCount.formatted())
                    if details.integrity == .complete {
                        LabeledContent("Formats", value: details.formatCount.formatted())
                        LabeledContent("Size",
                                       value: ByteCountFormatter.string(fromByteCount: details.byteCount, countStyle: .file))
                    } else {
                        LabeledContent("Formats", value: LibraryItemText.integritySummary(details.integrity))
                    }
                } else {
                    LabeledContent("Created", value: details.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if let original = details.originalClip {
                        LabeledContent("Original Clip") { originalClip(original) }
                    }
                    if editor.richSourceWarning {
                        Text("Edits are saved as plain text. The original clip keeps its formats.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func originalClip(_ state: LibraryItemDetails.OriginalClip) -> some View {
        switch state {
        case .available(let clip):
            VStack(alignment: .trailing, spacing: 2) {
                Text("Formats kept in Recent Clips")
                Button("Show in Recent Clips") { onShow(clip) }
                    .buttonStyle(.link)
            }
        case .recentlyDeleted(let until):
            Text("Clip in Recently Deleted until \(until.formatted(date: .abbreviated, time: .omitted))")
        case .gone:
            Text("Clip expired")
        }
    }
}

/// What the library says about an item's content: in the header, the inspector and in place of a body.
enum LibraryItemText {
    static func integritySummary(_ integrity: ContentIntegrity) -> String {
        switch integrity {
        case .complete: "Original formats available"
        case .requiresRelocation: "File access required"
        case .recovering: "Content is still recovering"
        case .corrupt: "Content is unavailable"
        }
    }

    static func formats(_ count: Int) -> String {
        count == 1 ? "1 format" : "\(count) formats"
    }

    static func snippetName(_ kind: MemoKind) -> String {
        switch kind {
        case .plainText: WorkflowText.value("Text snippet", "文本片段")
        case .prompt: WorkflowText.value("Prompt snippet", "Prompt 片段")
        case .promptTemplate: WorkflowText.value("Prompt template", "Prompt 模板")
        case .code: WorkflowText.value("Code snippet", "代码片段")
        case .markdown: WorkflowText.value("Markdown snippet", "Markdown 片段")
        }
    }

    @MainActor @ViewBuilder
    static func unavailableContent(_ integrity: ContentIntegrity) -> some View {
        switch integrity {
        case .complete:
            EmptyView()
        case .requiresRelocation:
            ContentUnavailableView(
                "File access required",
                systemImage: "doc.badge.ellipsis",
                description: Text("Choose the original file again before copying this clip.")
            )
        case .recovering:
            ContentUnavailableView(
                "Content is recovering",
                systemImage: "arrow.trianglehead.2.clockwise.rotate.90",
                description: Text("Keeptide will make this clip available after recovery completes.")
            )
        case .corrupt:
            ContentUnavailableView(
                "Content unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text("The original formats could not be verified, so this clip cannot be copied.")
            )
        }
    }
}

/// What the selection allows. The detail action bar, the Item menu and a row's context menu all read
/// this one answer. The editor speaks for the selection only while it holds the one item selected.
struct LibrarySelectionState: Equatable {
    struct OpenItem: Equatable {
        var ref: ContentRef
        var details: LibraryItemDetails?
        var kind: MemoKind
        var isReadOnly: Bool
    }

    var refs: [ContentRef] = []
    var canCopy = false
    var copyHelp = "Copy Entire Item"
    var canSave = false
    var saveHelp = "Save as Snippet"
    var canFavorite = false
    var isFavorite = false
    var hasCollections = false
    /// The action bar's collection menu needs a collection to offer; the context menu also offers New Collection….
    var canFile = false
    /// A clip not yet saved is saved into the collection chosen.
    var savesIntoCollection = false
    /// The collections of each selected item, empty for one in none: a collection the selection is all in is
    /// checked in the collection menus, and choosing it takes the selection out.
    var memberships: [Set<CollectionID>] = []
    /// The open snippet's type; nil when no type can be chosen.
    var kind: MemoKind?
    /// The open clip's snippet, or the open snippet's clip while it is in Recent Clips.
    var linked: ContentRef?
    var canDelete = false
    /// One image is selected whose content can be read: its text can be extracted.
    var canExtractText = false
    /// One text or image is selected whose content can be read: it can be translated.
    var canTranslate = false

    var favoriteTitle: String { isFavorite ? "Remove from Favorites" : "Add to Favorites" }
    var collectionTitle: String { savesIntoCollection ? "Save to Collection" : "Add to Collection" }
    var linkedTitle: String { linked?.facet == .history ? "Show in Recent Clips" : "Show Snippet" }

    static func make(
        entries: [LibraryEntry], open: OpenItem?, hasCollections: Bool, canDelete: Bool
    ) -> LibrarySelectionState {
        var state = LibrarySelectionState()
        state.refs = entries.map(\.ref)
        state.hasCollections = hasCollections
        guard !entries.isEmpty else { return state }
        let open = entries.count == 1 && open?.ref.itemID == entries[0].id ? open : nil
        let details = open?.details
        // A clip whose formats cannot all be read is neither copied nor saved.
        let unreadable = (details?.integrity ?? .complete) != .complete
        let clips = entries.filter { $0.ref.facet == .history }
        let unsavedClips = clips.filter { clip in
            guard let open, open.ref.itemID == clip.id else { return !clip.isMemo }
            return open.ref.facet == .history && details?.savedSnippet == nil
        }

        state.canCopy = entries.count == 1 && !unreadable
        state.copyHelp = entries.count > 1 ? "Select one item to copy."
            : unreadable ? "This clip can't be copied until its content is available." : "Copy Entire Item"
        state.canSave = clips.count == entries.count && !unsavedClips.isEmpty && !unreadable
        state.saveHelp = unreadable ? "This clip can't be saved until its content is available."
            : clips.count == entries.count && unsavedClips.isEmpty ? "Already in Snippets" : "Save as Snippet"
        state.canFavorite = !unreadable
        state.canFile = hasCollections && !unreadable
        state.savesIntoCollection = !unsavedClips.isEmpty
        state.canDelete = canDelete
        state.canExtractText = entries.count == 1 && entries[0].kind == .image && !unreadable
        state.canTranslate = entries.count == 1 && [.text, .image].contains(entries[0].kind) && !unreadable
        if let open {
            switch open.ref.facet {
            case .history:
                state.isFavorite = details?.savedSnippet?.isFavorite == true
                if let snippet = details?.savedSnippet {
                    state.memberships = [Set(snippet.collectionIDs)]
                    state.linked = snippet.ref
                } else {
                    state.memberships = [[]]
                }
            case .memo:
                state.isFavorite = details?.isFavorite == true
                state.memberships = [Set(details?.collectionIDs ?? [])]
                if !open.isReadOnly { state.kind = open.kind }
                if case .available(let clip)? = details?.originalClip { state.linked = clip }
            }
        } else {
            state.isFavorite = entries.allSatisfy { $0.ref.facet == .memo && $0.isFavorite }
            // A clip's row does not know its snippet's collections; it counts as in none.
            state.memberships = entries.map { $0.ref.facet == .memo ? Set($0.collectionIDs) : [] }
        }
        return state
    }
}

enum LibraryContentPresentation {
    nonisolated static func showsTypedPreview(
        isReadOnly: Bool,
        hasBody: Bool,
        kind: ContentKind
    ) -> Bool {
        guard hasBody else { return true }
        guard isReadOnly else { return false }
        return kind == .url || kind == .image || kind == .file
    }
}

/// A native search field fixed to the list column. `focusRequest` carries ⇧⌘F even when the editor owns ⌘F.
private struct LibrarySearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isPresented: Bool
    let prompt: String
    let focusRequest: Int

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.controlSize = .regular
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        field.setAccessibilityIdentifier("LibrarySearchField")
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = prompt
        guard context.coordinator.acceptedFocusRequest != focusRequest else { return }
        context.coordinator.acceptedFocusRequest = focusRequest
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: LibrarySearchField
        var acceptedFocusRequest = 0

        init(parent: LibrarySearchField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            parent.isPresented = true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.cancelOperation(_:)),
                  let field = control as? NSSearchField else { return false }
            if field.stringValue.isEmpty {
                parent.isPresented = false
                field.window?.makeFirstResponder(nil)
            } else {
                field.stringValue = ""
                parent.text = ""
            }
            return true
        }
    }
}

private struct ComposingTextField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let isEditable: Bool
    let font: NSFont
    /// A bordered field, as the inspector's rows have; the header's title is plain text that can be edited.
    var isBezeled = false
    var focusRequest = 0
    var fieldAccessibilityIdentifier: String?
    var onFocusChange: @MainActor (Bool) -> Void = { _ in }
    let onChange: @MainActor (String, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange, onFocusChange: onFocusChange)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        // Read-only NSTextFields otherwise insist on the full title's intrinsic
        // width, expanding the entire split-view detail beyond its visible column.
        return CGSize(width: width, height: proposal.height ?? nsView.fittingSize.height)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = isBezeled
        field.isBezeled = isBezeled
        if isBezeled { field.bezelStyle = .roundedBezel }
        field.drawsBackground = isBezeled
        field.focusRingType = isBezeled ? .default : .none
        field.placeholderString = placeholder
        field.font = font
        field.setAccessibilityIdentifier(fieldAccessibilityIdentifier)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.isEditable = isEditable
        field.isSelectable = true
        field.font = font
        field.setAccessibilityIdentifier(fieldAccessibilityIdentifier)
        if isEditable, focusRequest > context.coordinator.acceptedFocusRequest {
            context.coordinator.acceptedFocusRequest = focusRequest
            DispatchQueue.main.async {
                guard field.window?.makeFirstResponder(field) == true else { return }
                field.currentEditor()?.selectAll(nil)
            }
        }
        guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true,
              field.stringValue != text else { return }
        field.stringValue = text
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let onChange: @MainActor (String, Bool) -> Void
        let onFocusChange: @MainActor (Bool) -> Void
        var acceptedFocusRequest = 0
        var valueAtFocus: String?

        init(onChange: @escaping @MainActor (String, Bool) -> Void,
             onFocusChange: @escaping @MainActor (Bool) -> Void) {
            self.onChange = onChange
            self.onFocusChange = onFocusChange
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            valueAtFocus = field.stringValue
            DispatchQueue.main.async { [onFocusChange] in onFocusChange(true) }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            onChange(field.stringValue, (field.currentEditor() as? NSTextView)?.hasMarkedText() == true)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            onChange(field.stringValue, false)
            valueAtFocus = nil
            DispatchQueue.main.async { [onFocusChange] in onFocusChange(false) }
        }

        func control(_ control: NSControl, textView: NSTextView,
                     doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.cancelOperation(_:)),
                  let field = control as? NSTextField else { return false }
            if let valueAtFocus {
                field.stringValue = valueAtFocus
                onChange(valueAtFocus, false)
            }
            field.window?.makeFirstResponder(nil)
            return true
        }
    }
}

/// What an empty list says.
private struct LibraryEmptyList {
    let title: String
    let message: String
    let symbol: String
    let identifier: String
    let offersNewSnippet: Bool

    static func make(for scope: LibraryScope, named name: String) -> LibraryEmptyList {
        switch scope {
        case .recentClips:
            LibraryEmptyList(title: "No Recent Clips", message: "New copies appear here while Keeptide is running.",
                             symbol: "clock", identifier: "RecentClipsEmptyState", offersNewSnippet: false)
        case .favorites:
            LibraryEmptyList(title: "No Favorites", message: "Snippets you mark as favorites appear here.",
                             symbol: "star", identifier: "FavoritesEmptyState", offersNewSnippet: false)
        case .uncategorized:
            LibraryEmptyList(title: "Nothing Unfiled", message: "Every snippet is in a collection.",
                             symbol: "tray", identifier: "UnfiledEmptyState", offersNewSnippet: false)
        case .collection:
            LibraryEmptyList(title: "No Snippets in “\(name)”", message: "Move snippets here, or write a new one.",
                             symbol: "folder", identifier: "CollectionEmptyState", offersNewSnippet: true)
        case .allSnippets, .recentlyDeleted:
            LibraryEmptyList(title: "No Snippets", message: "Save a clip with ⌘S, or write a new one.",
                             symbol: "bookmark", identifier: "SnippetsEmptyState", offersNewSnippet: true)
        }
    }
}

/// A row's Extract Text, Extract Text With, Translate, Translate With and Translate To: named for the cloud models a
/// request would send the row's item to, and offering the engines and languages for it, as the Item menu does. A view of
/// its own, so that SwiftUI works these out as the menu opens rather than each time the row is drawn.
private struct LibraryRowResultItems: View {
    let entry: LibraryEntry
    let canExtractText: Bool
    let canTranslate: Bool
    let resultColumn: LibraryResultColumn
    let resultMarks: LibraryResultMarks
    /// Makes the item's text, with the engine given where one is chosen.
    let extractText: (EngineChoice?) -> Void
    /// Translates the item, into the language with the code given and with the engine given, where they are chosen.
    let translate: (String?, EngineChoice?) -> Void

    var body: some View {
        if canExtractText {
            let engines = resultColumn.engines(for: .extractText, of: entry, marks: resultMarks)
            Button(ActionMenu.title("Extract Text", sendingTo: engines?.destination ?? RequestDestination())) {
                extractText(nil)
            }
            .help(engines?.destination.unavailable ?? "")
            engineMenu("Extract Text With", engines) { extractText($0) }
        }
        if canTranslate {
            let engines = resultColumn.engines(for: .translate, of: entry, marks: resultMarks)
            Button(ActionMenu.title("Translate", sendingTo: engines?.destination ?? RequestDestination())) {
                translate(nil, nil)
            }
            .help(engines?.destination.unavailable ?? "")
            engineMenu("Translate With", engines) { translate(nil, $0) }
            Menu("Translate To") {
                // The row's column, while it shows a translation, chooses its own language.
                let languages = entry.ref == resultColumn.ref && resultColumn.showing == .translation
                    ? resultColumn.languageMenu
                    : resultColumn.languages.menu(for: entry.ref, chosen: resultColumn.translationTarget)
                ForEach(languages.preferred, id: \.code) { language in
                    languageToggle(language) { translate(language.code, nil) }
                }
                if !languages.preferred.isEmpty, !languages.others.isEmpty { Divider() }
                ForEach(languages.others, id: \.code) { language in
                    languageToggle(language) { translate(language.code, nil) }
                }
            }
        }
    }

    /// A language in the row's Translate To, checked where it is the one chosen, said with what translating into it
    /// needs.
    private func languageToggle(_ language: TranslationLanguageMenu.Item, choose: @escaping () -> Void) -> some View {
        Toggle(language.menuTitle, isOn: Binding(get: { language.isChosen }, set: { _ in choose() }))
            .accessibilityLabel(language.spokenName)
    }

    /// Extract Text With or Translate With: the engines a person may choose for the row's item, the one its requests go
    /// to checked and one a request can't reach off, saying why, as the Item menu lists them. Only where there is more
    /// than this Mac's to choose.
    @ViewBuilder
    private func engineMenu(_ title: String, _ engines: ActionMenu.Engines?,
                            choose: @escaping (EngineChoice) -> Void) -> some View {
        if let engines, engines.offersChoice {
            Menu(title) {
                ForEach(engines.options, id: \.choice) { option in
                    Toggle(option.title, isOn: Binding(get: { option.choice == engines.current },
                                                       set: { _ in choose(option.choice) }))
                        .disabled(option.help != nil)
                        .help(option.help ?? "")
                }
            }
        }
    }
}
