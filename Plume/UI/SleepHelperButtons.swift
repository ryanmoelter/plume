import ServiceManagement
import SwiftUI

/// What the user can do about the sleep helper, or one disabled button that
/// says what is being done to it.
struct SleepHelperButtons: View {
    let actions: [SleepHelperAction]
    let change: SleepHelperChange?
    /// Off where the control sits beside the helper's name.
    var namesHelper = false

    var body: some View {
        if let change {
            Button(change.title) {}
                .accessibilityLabel(change.accessibilityLabel)
                .plumeID(AccessibilityID.keepAwakeLidChangingButton, value: change.title)
                .disabled(true)
        } else {
            ForEach(actions, id: \.self) { action in
                Button(namesHelper ? action.title : action.shortTitle) { perform(action) }
                    .accessibilityLabel(action.accessibilityLabel)
                    .plumeID(action.plumeID)
            }
        }
    }

    private func perform(_ action: SleepHelperAction) {
        let coordinator = KeepAwakeCoordinator.shared
        switch action {
        case .install: coordinator.installLidHelper()
        case .openLoginItems: SMAppService.openSystemSettingsLoginItems()
        case .repair: coordinator.reinstallLidHelper()
        case .uninstall: coordinator.uninstallLidHelper()
        }
    }
}

private extension SleepHelperAction {
    var plumeID: String {
        switch self {
        case .install: AccessibilityID.keepAwakeLidInstallButton
        case .openLoginItems: AccessibilityID.keepAwakeLidApprovalButton
        case .repair: AccessibilityID.keepAwakeLidReinstallButton
        case .uninstall: AccessibilityID.keepAwakeLidUninstallButton
        }
    }
}
