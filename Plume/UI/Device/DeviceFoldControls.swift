import SwiftUI

/// The fold postures of a device with a hinge, as one toolbar button each. Shows nothing for a device without one.
struct DeviceFoldControls: View {
    let session: DeviceSession
    var vertical = false

    var body: some View {
        if !session.postures.isEmpty {
            let layout = vertical ? AnyLayout(VStackLayout(spacing: Spacing.xxxs)) : AnyLayout(HStackLayout(spacing: Spacing.xxxs))
            layout {
                ForEach(session.postures, id: \.self) { posture in
                    button(for: posture)
                }
                if vertical {
                    Divider().frame(width: 14).padding(.vertical, Spacing.xxs)
                } else {
                    Divider().frame(height: 14).padding(.horizontal, Spacing.xxs)
                }
            }
        }
    }

    private func button(for posture: DevicePosture) -> some View {
        let selected = session.posture == posture
        let isSlow = session.slowFold == posture
        let action = { session.setPosture(posture) }
        return Button(action: action) {
            ZStack {
                if isSlow {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: posture.symbol)
                }
            }
            .frame(width: 24, height: 22)
            .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            // An inactive window draws the tint in the text color.
            .background { SidebarSelectionFill(isSelected: selected) }
        }
        .buttonStyle(.borderless)
        .help(posture.help)
        .accessibilityLabel(posture.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(isSlow ? "In progress" : "")
        .plumeID(
            AccessibilityID.deviceFoldPostureButton, label: posture.help,
            value: isSlow ? "in progress" : selected ? "selected" : nil, invoke: action)
    }
}

extension DevicePosture {
    var title: String {
        switch self {
        case .closed: "Closed"
        case .halfOpen: "Half-Open"
        case .open: "Open"
        }
    }

    var help: String {
        switch self {
        case .closed: "Fold the device closed"
        case .halfOpen: "Fold the device half open"
        case .open: "Unfold the device fully"
        }
    }

    var symbol: String {
        switch self {
        case .closed: "book.closed"
        case .halfOpen: "laptopcomputer"
        case .open: "book"
        }
    }
}
