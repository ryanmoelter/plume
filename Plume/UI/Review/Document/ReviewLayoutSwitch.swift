import SwiftUI

/// Picks unified or split for every review document, through
/// `AppSettings.reviewDiffLayout`.
struct ReviewLayoutSwitch: View {
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        Picker("Layout", selection: $settings.reviewDiffLayout) {
            ForEach(ReviewDiffLayout.allCases, id: \.self) { layout in
                Text(layout.title).tag(layout)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .controlSize(.small)
        .help("Diff layout")
        .plumeID(
            AccessibilityID.reviewLayoutSwitch,
            value: settings.reviewDiffLayout.rawValue,
            setValue: { raw in
                if let layout = ReviewDiffLayout(rawValue: raw) { settings.reviewDiffLayout = layout }
            }
        )
    }
}
