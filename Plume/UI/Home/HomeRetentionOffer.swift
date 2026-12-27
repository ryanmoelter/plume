import SwiftData
import SwiftUI

/// Home's one-time offer to keep chats longer, for a user who has never set
/// how long. Whether it shows is settled when Home opens, so it never pushes
/// the page down under the user.
struct HomeRetentionOfferSlot: View {
    /// The skills offer comes first, and this one then waits for another visit.
    let isBlocked: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShown: Bool
    @State private var isFaded = false
    @State private var closing: String?

    /// The success line that warns about a project is long enough to need
    /// longer.
    private static func closingDuration(_ message: String) -> Duration {
        message.count > 60 ? .seconds(8) : .milliseconds(2500)
    }

    init(isBlocked: Bool) {
        self.isBlocked = isBlocked
        _isShown = State(initialValue: !isBlocked && TranscriptRetentionModel.shared.offersOnHome)
    }

    var body: some View {
        if isShown {
            HomeRetentionOffer(closing: $closing)
                .opacity(isFaded ? 0 : 1)
                .task(id: closing) {
                    guard let closing else { return }
                    try? await Task.sleep(for: Self.closingDuration(closing))
                    if !Task.isCancelled { collapse() }
                }
                .onChange(of: isBlocked) { _, blocked in
                    if blocked { isShown = false }
                }
        }
    }

    private func collapse() {
        guard !reduceMotion else {
            isShown = false
            return
        }
        withAnimation(HomeSectionReveal.collapseFade) {
            isFaded = true
        } completion: {
            withAnimation(HomeSectionReveal.collapseHeight(count: 1)) {
                isShown = false
            }
        }
    }
}

private struct HomeRetentionOffer: View, ThemedView {
    @Binding var closing: String?
    @Environment(\.theme) var theme
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model = TranscriptRetentionModel.shared
    @State private var confirms = false

    var body: some View {
        Group {
            if let closing {
                Text(closing)
                    .font(typography.body.font)
                    .emphasis(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            } else {
                offer.transition(.opacity)
            }
        }
        .padding(dimensions.composerFieldInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay {
            RoundedRectangle(cornerRadius: dimensions.panelCornerRadius)
                .strokeBorder(colors.attention, lineWidth: 1)
        }
        .announcesSelection(closing ?? model.error)
        .onAppear { model.clearResult() }
        .task { await model.refresh(context: modelContext) }
        .onChange(of: model.reading) { _, reading in
            guard let reading, let days = reading.effectiveDays, days >= TranscriptRetention.longDays,
                  model.error == nil
            else { return }
            close(TranscriptRetentionText.offerAccepted(reading))
        }
    }

    private var offer: some View {
        VStack(alignment: .leading, spacing: dimensions.panelContentInset) {
            Text(TranscriptRetentionText.offerTitle)
                .font(typography.body.font)
                .fontWeight(.semibold)
            Text(explanation)
                .font(typography.body.font)
            if let error = model.error {
                Text(error)
                    .font(typography.caption.font)
                    .foregroundStyle(colors.danger)
            }
            HStack(spacing: dimensions.panelContentInset) {
                Spacer()
                Button(action: dismiss) {
                    Text("Not Now").font(typography.body.font)
                }
                .buttonStyle(.bordered)
                .tint(colors.foreground)
                .plumeID(AccessibilityID.homeRetentionNotNowButton, invoke: dismiss)
                .disabled(model.isBusy)
                if model.reading?.offersToKeepLonger != false {
                    Button(action: ask) {
                        Text("Keep for 10 Years…").font(typography.body.font)
                    }
                    .buttonStyle(.bordered)
                    .tint(colors.selection)
                    .plumeID(AccessibilityID.homeRetentionKeepButton, invoke: ask)
                    .disabled(model.isBusy)
                    .confirmsKeepingTranscripts(isPresented: $confirms)
                    .leadingRetentionSpinner(isBusy: model.isBusy, spacing: dimensions.panelContentInset)
                }
            }
        }
    }

    private var explanation: String {
        guard let reading = model.reading, !reading.isUntouched else { return TranscriptRetentionText.offerBody }
        return TranscriptRetentionText.status(reading)
    }

    private func ask() {
        Task { confirms = await model.ask(context: modelContext) }
    }

    private func dismiss() {
        AppSettings.shared.transcriptRetentionOfferDismissed = true
        model.clearResult()
        close(TranscriptRetentionText.offerDeclined)
    }

    private func close(_ message: String) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: HomeSectionReveal.rowFadeDuration)) {
            closing = message
        }
    }
}
