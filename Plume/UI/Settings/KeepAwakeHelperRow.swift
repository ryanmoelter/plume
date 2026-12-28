import SwiftUI

struct KeepAwakeHelperRow: View {
    @State private var keepAwake = KeepAwakeCoordinator.shared

    var body: some View {
        let status = keepAwake.lidOverrideStatus
        VStack(alignment: .leading, spacing: Spacing.xs) {
            LabeledContent {
                HStack {
                    summary(of: status)
                    SleepHelperButtons(actions: status.actions, change: status.change)
                }
            } label: {
                Text("Sleep helper")
                Text("Allows staying awake while your Mac's lid is closed")
                    .foregroundStyle(.secondary)
            }
            if let warning = status.removalWarning {
                Text(warning)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .plumeID(AccessibilityID.keepAwakeLidNote)
            }
        }
        .onAppear { keepAwake.refreshLidOverride() }
    }

    @ViewBuilder
    private func summary(of status: LidSleepOverrideStatus) -> some View {
        switch status {
        case .unavailable(let reason):
            Text(reason).foregroundStyle(.red)
        case .unresponsive:
            Text("Broken").foregroundStyle(.red)
        case .ready, .engaged, .sleepLeftDisabled(.heldByAnotherApp):
            Text("Installed").foregroundStyle(.secondary)
        case .notRegistered, .needsApproval, .sleepLeftDisabled, .kept, .changing:
            EmptyView()
        }
    }
}
