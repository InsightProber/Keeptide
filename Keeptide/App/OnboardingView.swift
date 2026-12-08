import SwiftUI

/// The welcome explains what Keeptide saves, and neither choice changes that.
struct OnboardingActions {
    var done: @MainActor () -> Void
    var openLibrary: @MainActor () -> Void
}

struct OnboardingView: View {
    let actions: OnboardingActions
    /// Whether Keeptide can paste into the app you were using, and turning it on, as Settings › General has them.
    /// Without it, the welcome says nothing of direct paste.
    var directPaste: DirectPasteSettingsModel?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Image("BrandMark")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 44, height: 44)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                Text("Welcome to Keeptide")
                    .font(.largeTitle.bold())
                Text("Clipboard history and a reusable library for the commands, prompts, links, and notes you use again.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                Label("Keeptide saves what you copy so you can find and reuse it.", systemImage: "doc.on.clipboard")
                Label("Keeptide skips apps you ignore and content that apps mark as private, such as passwords "
                      + "from a password manager.", systemImage: "eye.slash")
            }
            .fixedSize(horizontal: false, vertical: true)

            if let directPaste {
                DirectPasteGuide(directPaste: directPaste)
            }

            HStack {
                Button("Open Library", action: actions.openLibrary)
                    .accessibilityIdentifier("OnboardingOpenLibrary")
                Spacer()
                Button("Done", action: actions.done)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("OnboardingDone")
            }
        }
        .padding(32)
        .frame(width: 560)
    }
}

/// How to let Keeptide paste the clip you choose into the app you were using, which asks for nothing until the person
/// turns it on, and the one thing to do about it now, as Settings › General has it. The steps are this macOS's, and
/// what the access is for answers the warnings macOS shows while it is given. Until the library opens, it isn't known
/// whether direct paste is on: the guide reads as when it is off, its button not available yet, so that on a first
/// launch, where it is off, nothing moves under the pointer once the library opens.
private struct DirectPasteGuide: View {
    let directPaste: DirectPasteSettingsModel

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 8) {
                Text(OnboardingWords.directPasteTitle)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                switch directPaste.state {
                case .on:
                    Text(OnboardingWords.directPasteOn)
                    Label("Direct paste is on.", systemImage: "checkmark.circle")
                        .accessibilityIdentifier("OnboardingDirectPasteOn")
                case .off, nil:
                    Text(OnboardingWords.directPasteIntro)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(OnboardingWords.directPasteSteps(directPaste.setup).enumerated()),
                                id: \.offset) { number, step in
                            Text("\(number + 1). \(step)")
                        }
                    }
                    Text(directPaste.setup.reassurance)
                        .font(.callout)
                        .accessibilityIdentifier("OnboardingDirectPasteReassurance")
                    HStack {
                        Button("Turn On Direct Paste…", action: directPaste.turnOn)
                            .disabled(directPaste.state != .off)
                            .accessibilityIdentifier("OnboardingTurnOnDirectPaste")
                        Text(OnboardingWords.directPasteLater)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } icon: {
            Image(systemName: "arrow.turn.down.left")
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What the welcome says about direct paste.
enum OnboardingWords {
    static let directPasteTitle = "Paste into the app you were using"
    static let directPasteIntro = "Return in quick access copies the clip you choose, and you paste it with ⌘V. "
        + "Keeptide can paste it for you once you allow it to press ⌘V:"
    static func directPasteSteps(_ setup: DirectPasteSetup) -> [String] {
        ["Choose Turn On Direct Paste…, then Open System Settings."] + setup.steps
    }
    static let directPasteLater = "Or later, in Settings › General."
    static let directPasteOn = "Return in quick access pastes the clip you choose into the app you were using."
}
