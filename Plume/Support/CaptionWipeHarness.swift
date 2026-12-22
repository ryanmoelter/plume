#if DEBUG
import AppKit
import SwiftUI

/// `PLUME_CAPTION_HARNESS=1` opens a small window with a real collapsed
/// `ChatTurnRow` that loops a scripted live turn: the working verb,
/// four Bash labels sharing a prefix, the finish, then a one-line summary.
/// It lets the control server record the row's wipes (`recordStart` with
/// `target={"id":"caption-harness"}`) without a live agent.
@MainActor
enum CaptionWipeHarness {
    private static var window: NSWindow?

    static func openIfRequested(environment: [String: String]) {
        guard environment["PLUME_CAPTION_HARNESS"] == "1", window == nil else { return }
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 520, height: 64),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Caption harness"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CaptionWipeHarnessView().plumeTheme(bodySize: 13))
        window.orderFrontRegardless()
        self.window = window
    }
}

private struct CaptionWipeHarnessView: View {
    @State private var toggle = ChatTurnCollapse.Toggle(turnKey: "harness-0", isExpanded: false)

    private static let labels = [
        "Sleep 3 seconds, then echo alpha",
        "Sleep 3 seconds, then echo beta",
        "Sleep 3 seconds, then echo gamma",
        "Sleep 3 seconds, then echo delta",
    ]

    var body: some View {
        ChatTurnRow(label: toggle, key: toggle.turnKey, controlID: AccessibilityID.chatTurnToggle, help: ("", ""), onToggle: {})
            .frame(width: 480, alignment: .leading)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .plumeID("caption-harness", value: Self.describe(toggle))
            .task { await run() }
    }

    private func run() async {
        var cycle = 0
        while !Task.isCancelled {
            // Off the whole second, so clock ticks land mid-wipe.
            let started = Date().addingTimeInterval(-3.4)
            toggle = ChatTurnCollapse.Toggle(turnKey: "harness-\(cycle)", isExpanded: false, startedAt: started)
            toggle.activity = .working
            try? await Task.sleep(for: .seconds(2))
            for label in Self.labels {
                toggle.activity = .describedTool(name: "Bash", description: label)
                try? await Task.sleep(for: .seconds(2.6))
            }
            toggle.activity = nil
            toggle.duration = Date().timeIntervalSince(started)
            try? await Task.sleep(for: .seconds(1.6))
            toggle.summary = .oneLine("Echoed four words with pauses")
            try? await Task.sleep(for: .seconds(2.4))
            cycle += 1
        }
    }

    private static func describe(_ toggle: ChatTurnCollapse.Toggle) -> String {
        ChatTurnRow.controlValue(of: toggle)
    }
}
#endif
