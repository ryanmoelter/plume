import AppKit
import SwiftUI
import Testing

@testable import Plume

@MainActor
struct ChatErrorLayoutTests {
    private func height(_ view: some View, width: CGFloat) -> CGFloat {
        NSHostingController(rootView: view.frame(width: width))
            .sizeThatFits(in: CGSize(width: width, height: CGFloat.infinity)).height
    }

    /// Beside two buttons, about as wide as Reconnect and Start New Chat.
    private func banner(_ text: String, stacks: Bool = true) -> some View {
        ChatErrorBannerLayout(stacksWhenNarrow: stacks) {
            Text(text)
        } actions: {
            Color.clear.frame(width: 80, height: 20)
            Color.clear.frame(width: 110, height: 20)
        }
    }

    @Test func aNarrowBannerPutsItsButtonsUnderTheText() {
        let error = String(repeating: "Session sess_1 could not be opened by the agent. ", count: 3)
        #expect(height(banner(error), width: 640) == height(banner(error, stacks: false), width: 640))
        #expect(height(banner(error), width: 320) == height(Text(error), width: 320) + 8 + 20)
        #expect(height(banner(error), width: 320) < height(banner(error, stacks: false), width: 320))
    }

    @Test(arguments: [(600.0, false), (200.0, true)])
    func stackedButtonsShareOneWidth(paneWidth: CGFloat, sharesWidth: Bool) {
        var widths: [String: CGFloat] = [:]
        let view = FailedStartButtonLayout {
            ForEach(["Try Again", "Open Terminal Tab"], id: \.self) { title in
                Button {} label: {
                    Text(title)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths[title] = $0 }
            }
        }
        .frame(width: paneWidth, height: 200)
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: paneWidth, height: 200)
        host.layoutSubtreeIfNeeded()

        #expect(widths.count == 2)
        #expect((widths["Try Again"] == widths["Open Terminal Tab"]) == sharesWidth)
        #expect(widths.values.allSatisfy { $0 < paneWidth })
    }
}
