import SwiftUI

/// Settings › AI's Privacy & Usage section: when Keeptide asks before a clip goes to a cloud model, the answers it
/// keeps, and what this month's requests came to, by estimate, kept current as the month turns over while the page
/// shows.
struct CloudPrivacySection: View {
    let model: CloudModelsSettings

    var body: some View {
        @Bindable var choices = model.choices
        Section {
            Picker("Ask before sending to a cloud model", selection: $choices.askBeforeSending) {
                Text("First Time for Each Provider").tag(AskBeforeSending.firstTimeForEachProvider)
                Text("Every Time").tag(AskBeforeSending.everyTime)
            }
            .accessibilityIdentifier("AskBeforeSendingPicker")
            HStack {
                Spacer()
                Button("Reset Answers") { model.resetAnswers() }
                    .disabled(!model.hasAnswers)
                    .help("Asks again before each kind of clip goes to each provider.")
                    .accessibilityIdentifier("ResetAnswersButton")
            }
            LabeledContent {
                TimelineView(.everyMinute) { _ in
                    Button("Reset Count") { model.resetUsage() }
                        .disabled(!model.hasUsage)
                        .help("Counts this month from nothing. Your provider's bill isn't affected.")
                        .accessibilityLabel("Reset This Month's Count")
                        .accessibilityIdentifier("ResetUsageButton")
                }
            } label: {
                Text("This month")
                TimelineView(.everyMinute) { _ in
                    Text(model.usageSummary)
                }
                .accessibilityIdentifier("CloudUsageSummary")
            }
        } header: {
            Text("Privacy & Usage")
        } footer: {
            Text("""
                Keeptide asks, as chosen here, before quick access or the library sends a clip to a cloud model, \
                and counts each request a model answers. Costs are estimated from Keeptide's own price list, not \
                from the provider's bill.
                """)
                .foregroundStyle(.secondary)
        }
    }
}
