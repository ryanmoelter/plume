#if DEBUG
import SwiftUI

struct FoldMotionDebugSection: View {
    @AppStorage(ChatFoldStyle.defaultsKey) private var style = ChatFoldStyle.standard
    @AppStorage(ChatFoldStyle.speedDefaultsKey) private var speed = 1.0

    private static let speeds = [1.0, 0.5, 0.25]

    var body: some View {
        Section {
            Picker("Style", selection: $style) {
                ForEach(ChatFoldStyle.allCases, id: \.self) { style in
                    Text(style.label).tag(style)
                }
            }
            .plumeID(
                AccessibilityID.debugFoldStylePicker,
                value: style.rawValue,
                setValue: { if let style = ChatFoldStyle(rawValue: $0) { self.style = style } }
            )
            Picker("Speed", selection: $speed) {
                ForEach(Self.speeds, id: \.self) { speed in
                    Text("\(speed.formatted())×").tag(speed)
                }
            }
            .plumeID(
                AccessibilityID.debugFoldSpeedPicker,
                value: speed.formatted(),
                setValue: { if let speed = Double($0), Self.speeds.contains(speed) { self.speed = speed } }
            )
            Button("Replay") { ChatFoldReplay.request() }
                .plumeID(AccessibilityID.debugFoldReplayButton, invoke: { ChatFoldReplay.request() })
                .help("Open the last finished turn of the chat on screen, then fold it as if it just ended")
        } header: {
            Text("Turn folding")
        } footer: {
            Text("Applies from the next fold. Replay needs a chat on screen whose last turn has finished.")
                .foregroundStyle(.secondary)
        }
    }
}

private extension ChatFoldStyle {
    var label: String {
        switch self {
        case .slide: "Slide in, nearest first"
        case .gather: "Gather"
        case .fade: "Fade, then close"
        case .intoRowAbove: "Into the row above"
        }
    }
}

/// Asks every chat on screen to fold its last finished turn again.
enum ChatFoldReplay {
    static let requested = Notification.Name("PlumeChatFoldReplay")
    /// How long the turn stays open, enough for its rows to grow in and for
    /// its own row to fold away at the chosen speed.
    static var openTime: Duration { .seconds(0.4 + 0.5 / ChatFoldStyle.speed) }

    static func request() {
        NotificationCenter.default.post(name: requested, object: nil)
    }
}
#endif
