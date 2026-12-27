import SwiftData
import SwiftUI

/// How long Claude Code keeps transcripts, with an offer to keep them longer.
struct TranscriptRetentionRow: View {
    @Environment(\.modelContext) private var modelContext
    @State private var model = TranscriptRetentionModel.shared
    @State private var confirms = false

    var body: some View {
        LabeledContent {
            HStack {
                if let days = model.reading?.effectiveDays {
                    Text(TranscriptRetentionText.days(days))
                        .foregroundStyle(.secondary)
                        .plumeID(AccessibilityID.settingsTranscriptRetentionValue, value: TranscriptRetentionText.days(days))
                }
                if model.reading?.offersToKeepLonger == true {
                    Button("Keep for 10 Years…", action: ask)
                        .plumeID(AccessibilityID.settingsKeepTranscriptsButton, invoke: ask)
                        .disabled(model.isBusy)
                        .confirmsKeepingTranscripts(isPresented: $confirms)
                        .leadingRetentionSpinner(isBusy: model.isBusy)
                }
            }
        } label: {
            Text("Keep chats for")
            Text(status)
                .plumeID(AccessibilityID.settingsTranscriptRetentionStatus, value: status)
            if let warning { ProjectRetentionWarning(text: warning) }
            if let error = model.error { Text(error).foregroundStyle(.red) }
        }
        .announcesSelection(model.error ?? model.confirmation)
        .onAppear { model.clearResult() }
        .task { await model.refresh(context: modelContext) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh(context: modelContext) }
        }
    }

    private var status: String {
        model.reading.map(TranscriptRetentionText.status) ?? "Checking…"
    }

    private var warning: String? {
        model.reading.flatMap {
            TranscriptRetentionText.overrides($0, below: $0.effectiveDays ?? TranscriptRetention.longDays)
        }
    }

    private func ask() {
        Task { confirms = await model.ask(context: modelContext) }
    }
}

extension View {
    /// The only way to the settings write: it names the file and the change.
    func confirmsKeepingTranscripts(isPresented: Binding<Bool>) -> some View {
        modifier(KeepTranscriptsConfirmation(isPresented: isPresented))
    }
}

private struct KeepTranscriptsConfirmation: ViewModifier {
    @Binding var isPresented: Bool
    @State private var model = TranscriptRetentionModel.shared

    func body(content: Content) -> some View {
        content
            .confirmationDialog(TranscriptRetentionText.confirmationTitle, isPresented: $isPresented) {
                Button("Keep for 10 Years", action: change)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(message)
            }
            .plumeMenuItem(
                AccessibilityID.keepTranscriptsConfirmButton, value: message, isPresent: isPresented
            ) {
                isPresented = false
                change()
            }
            .plumeMenuItem(AccessibilityID.keepTranscriptsCancelButton, isPresent: isPresented) {
                isPresented = false
            }
    }

    private var message: String {
        model.confirming.map(TranscriptRetentionText.confirmation) ?? ""
    }

    private func change() {
        Task { await model.keepLonger() }
    }
}

private struct ProjectRetentionWarning: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.subheadline)
            .plumeID(AccessibilityID.settingsTranscriptRetentionWarning, value: text)
    }
}

extension View {
    /// Puts a spinner before this view once the wait is long enough to notice.
    func leadingRetentionSpinner(isBusy: Bool, spacing: CGFloat? = nil) -> some View {
        modifier(RetentionBusySpinner(isBusy: isBusy, spacing: spacing))
    }
}

private struct RetentionBusySpinner: ViewModifier {
    let isBusy: Bool
    let spacing: CGFloat?
    @State private var isShown = false

    func body(content: Content) -> some View {
        HStack(spacing: spacing) {
            if isShown {
                ProgressView()
                    .controlSize(.small)
                    .plumeID(AccessibilityID.keepTranscriptsSpinner)
            }
            content
        }
        .task(id: isBusy) {
            isShown = false
            guard isBusy else { return }
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { isShown = true }
        }
    }
}
