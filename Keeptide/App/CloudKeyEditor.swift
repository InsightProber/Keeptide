import Foundation
import Observation

/// A provider's key as Settings' Edit sheet shows it: the key's end and when it was added, how the connection stands,
/// the model each task uses and whether the task uses the provider by default, which change at once, and checking the
/// key again, replacing it, or removing it.
@MainActor @Observable
final class KeyEditorModel {
    let provider: ProviderPreset.ID
    private(set) var isRemoving = false

    /// The key the keychain wouldn't remove when last asked.
    private var unremoved: Credential?
    @ObservationIgnored private let connections: ProviderConnections
    @ObservationIgnored private let preferences: CloudModelPreferences
    @ObservationIgnored private let now: () -> Date

    /// The sheet for `provider`'s key, kept in `connections`, with its choices in `preferences`.
    init(provider: ProviderPreset.ID, connections: ProviderConnections, preferences: CloudModelPreferences,
         now: @escaping () -> Date = Date.init) {
        self.provider = provider
        self.connections = connections
        self.preferences = preferences
        self.now = now
    }

    /// The key as the sheet shows it, "••••AbCd", or "••••" for a key whose end isn't shown; nil once it is removed.
    var key: String? {
        connections.credentials[provider].map { "••••" + $0.lastFour.suffix(4) }
    }

    /// When the key was added, such as "Added Nov 11, 2026".
    var added: String? {
        connections.credentials[provider].map { "Added \($0.addedDay)" }
    }

    /// How the connection stands now.
    var status: ConnectionStatus {
        ConnectionStatus(of: provider, in: connections, now: now())
    }

    /// Whether Check Again can be pressed: the provider has a key, which isn't being checked or changed.
    var canCheckAgain: Bool {
        connections.canRefresh(provider)
    }

    /// Lists the provider's models again with its key, unless it is being checked or changed already. What went wrong
    /// removing the key is no longer said once it is checked.
    func checkAgain() async {
        guard connections.canRefresh(provider) else { return }
        unremoved = nil
        await connections.refresh(provider)
    }

    /// The menu of the models the key last listed for `task`, with the model chosen; before they are listed, of the
    /// model chosen alone. It is made each time it is asked for, as it is of what the time is too.
    func menu(for task: DerivedTextOperation) -> ModelMenu {
        ModelMenu(listed: connections.listed[provider]?.models, from: provider, for: task, chosen: model(for: task),
                  now: now())
    }

    /// The model `task` uses from the provider, by its identifier, once one is chosen.
    func model(for task: DerivedTextOperation) -> String? {
        preferences.model(for: task, from: provider)
    }

    /// Chooses `model` for `task` at once, if the task's menu offers it: one the key listed, and for text in an image,
    /// one that may read images.
    func choose(_ model: String, for task: DerivedTextOperation) {
        guard menu(for: task).item(for: model)?.isEnabled == true else { return }
        preferences.setModel(model, for: task, from: provider)
    }

    /// Whether `task` uses the provider by default.
    func isDefault(for task: DerivedTextOperation) -> Bool {
        preferences.engine(for: task) == .cloud(provider)
    }

    /// Whether `task` can be made to use the provider by default: it has a key, and the model chosen for the task is
    /// one the menu offers, as the model chosen before the key's models are listed is.
    func canBeDefault(for task: DerivedTextOperation) -> Bool {
        connections.credentials[provider] != nil
            && ModelMenu.model(chosen: model(for: task), for: task, from: provider,
                               listed: connections.listed[provider]?.models, now: now()) != nil
    }

    /// Makes `task` use the provider by default, if it can, or no longer, at once: then this Mac, unless the task uses
    /// another provider.
    func setDefault(_ isDefault: Bool, for task: DerivedTextOperation) {
        if isDefault {
            guard canBeDefault(for: task) else { return }
            preferences.setEngine(.cloud(provider), for: task)
        } else if self.isDefault(for: task) {
            preferences.setEngine(.onThisMac, for: task)
        }
    }

    /// Whether Replace Key… and Remove Key… can be pressed: the provider has a key, which isn't being changed. A check
    /// under way is let go once a change begins, whether or not the change is made; Check Again lists again.
    var canChange: Bool {
        connections.credentials[provider] != nil && !connections.changing.contains(provider)
    }

    /// Begins replacing the key, as Replace Key… does: the sheet that replaces it, which keeps to this provider. What
    /// went wrong removing the key is no longer said then, as replacing it may remove the key too.
    func beginReplacing() -> KeySetupModel {
        unremoved = nil
        return KeySetupModel(connections: connections, preferences: preferences, replacing: provider, now: now)
    }

    /// What the confirmation before removing the key asks.
    var removalTitle: String {
        "Remove \(provider.displayName) API Key?"
    }

    /// What removing the key does, said beneath the question: the tasks that use the provider by default use this Mac.
    var removalMessage: String {
        let removed = "Keeptide will remove the key from your keychain."
        let tasks = DerivedTextOperation.allCases.filter { isDefault(for: $0) }.map(Self.name)
        guard !tasks.isEmpty else { return removed }
        let named = tasks.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        return "\(removed) \(named.prefix(1).uppercased() + named.dropFirst()) will use this Mac instead."
    }

    /// Why the key wasn't removed, as a person reads it: said while that key is still the provider's, until it is
    /// checked again, removing it is tried again, or replacing it begins.
    var removeProblem: String? {
        guard let unremoved, unremoved == connections.credentials[provider] else { return nil }
        return "Keeptide couldn't remove the \(provider.displayName) API key from your keychain. Nothing has changed."
    }

    /// Removes the key, and all that is kept of it, and then what was chosen for the provider, so that the tasks that
    /// used it use this Mac. Whether it was removed; if not, `removeProblem` says why, and nothing changes.
    func remove() async -> Bool {
        guard canChange, let credential = connections.credentials[provider] else { return false }
        isRemoving = true
        defer { isRemoving = false }
        unremoved = nil
        do {
            try await connections.remove(provider)
        } catch {
            unremoved = credential
            return false
        }
        preferences.forget(provider)
        return true
    }

    /// A task as the confirmation names it.
    private static func name(_ task: DerivedTextOperation) -> String {
        switch task {
        case .translate: "translation"
        case .extractText: "text recognition"
        }
    }
}
