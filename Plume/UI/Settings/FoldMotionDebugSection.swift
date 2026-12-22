#if DEBUG
import SwiftUI

struct FoldMotionDebugSection: View {
    @AppStorage(ChatFoldRun.speedDefaultsKey) private var speed = 1.0

    private static let speeds = [1.0, 0.5, 0.25]

    var body: some View {
        Section {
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

/// Asks every chat on screen to fold its last finished turn again.
enum ChatFoldReplay {
    static let requested = Notification.Name("PlumeChatFoldReplay")
    /// How long the turn stays open, enough for its rows to grow in and for
    /// its own row to fold away at the chosen speed.
    static var openTime: Duration { .seconds(0.4 + 0.5 / ChatFoldRun.speed) }

    static func request() {
        NotificationCenter.default.post(name: requested, object: nil)
    }
}
#endif
