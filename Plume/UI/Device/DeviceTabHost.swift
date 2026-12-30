import SwiftUI

struct DeviceTabHost: View {
    let tab: TaskTab
    let isVisible: Bool

    @State private var session: DeviceSession?

    var body: some View {
        VStack(spacing: 0) {
            if isVisible, let session {
                ReleaseFailureNotices(session: session)
            }
            content
        }
        .onAppear(perform: makeSession)
        .onChange(of: isVisible ? session?.releaseAnnouncement?.id : nil, initial: true) { announceRelease() }
    }

    private var content: some View {
        Group {
            if isVisible, let session {
                if session.state == .needsDevice {
                    DevicePickerView(
                        tab: tab,
                        endedReservationName: session.endedReservationName,
                        onConnect: session.attach,
                        onAttach: session.attach,
                        onBoot: session.boot,
                        onReserve: session.reserve,
                        onSimulator: session.show
                    )
                } else {
                    AndroidDeviceView(session: session)
                }
            } else {
                Color.clear
            }
        }
    }

    private func announceRelease() {
        guard isVisible, let session, let announcement = session.releaseAnnouncement else { return }
        session.releaseAnnouncement = nil
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        var text = AttributedString(announcement.text)
        // Otherwise the focus moving with the card cuts it off.
        text.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(text).post()
    }

    private func makeSession() {
        guard session == nil else { return }
        session = DeviceSessionManager.shared.prepareSession(for: tab)
    }
}
