import Foundation

/// A model provider Keeptide knows, as data: where its API is, how a request proves who sends it, the headers each
/// request carries, and the pages of a person's account that set right a request it turned away. A provider that speaks
/// a wire Keeptide already speaks needs only another preset.
struct ProviderPreset: Hashable, Sendable {
    enum ID: String, Codable, Sendable {
        case anthropic
        case openAI = "openai"
    }

    /// How requests and their streamed answers are shaped.
    enum Wire: Sendable {
        case anthropicMessages
        case openAIResponses
    }

    /// Where the API key goes: a bearer token, or a header of its own.
    enum Auth: Hashable, Sendable {
        case bearer
        case header(String)
    }

    let id: ID
    /// The provider as people see it, such as "Anthropic".
    let displayName: String
    let wire: Wire
    let baseURL: URL
    let auth: Auth
    let fixedHeaders: [String: String]
    /// The account's page where credit is bought, as the provider's own documentation names it.
    let billingURL: URL
    /// The account's page where its spending limits are seen and raised, as the provider's own documentation names it.
    let spendingLimitsURL: URL

    static let anthropic = ProviderPreset(
        id: .anthropic, displayName: "Anthropic", wire: .anthropicMessages,
        baseURL: URL(string: "https://api.anthropic.com")!, auth: .header("x-api-key"),
        fixedHeaders: ["anthropic-version": "2026-10-21"],
        billingURL: URL(string: "https://platform.claude.com/settings/billing")!,
        spendingLimitsURL: URL(string: "https://platform.claude.com/settings/spend-limits")!
    )

    static let openAI = ProviderPreset(
        id: .openAI, displayName: "OpenAI", wire: .openAIResponses,
        baseURL: URL(string: "https://api.openai.com")!, auth: .bearer, fixedHeaders: [:],
        billingURL: URL(string: "https://platform.openai.com/settings/organization/billing")!,
        spendingLimitsURL: URL(string: "https://platform.openai.com/settings/organization/limits")!
    )

    static let all: [ProviderPreset] = [.anthropic, .openAI]
}

/// A page of a provider's account, which a browser opens, where what turned a request away is set right: buying credit,
/// or raising a spending limit.
struct AccountPage: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case billing
        case spendingLimits
    }

    let provider: ProviderPreset.ID
    let kind: Kind

    var url: URL {
        switch kind {
        case .billing: provider.preset.billingURL
        case .spendingLimits: provider.preset.spendingLimitsURL
        }
    }
}

extension ProviderPreset.ID {
    /// The provider's preset.
    var preset: ProviderPreset {
        switch self {
        case .anthropic: .anthropic
        case .openAI: .openAI
        }
    }

    /// The provider as people see it, such as "Anthropic".
    var displayName: String { ProviderPreset.all.first { $0.id == self }?.displayName ?? rawValue }

    /// Where the provider's API is, such as "api.anthropic.com".
    var host: String { ProviderPreset.all.first { $0.id == self }?.baseURL.host() ?? displayName }

    /// How the provider's API keys begin, as it writes them.
    var keyPrefix: String {
        switch self {
        case .anthropic: "sk-ant-"
        case .openAI: "sk-"
        }
    }
}
