#if DEBUG
import SwiftUI

struct SwitchAnimationsDebugSection: View {
    @AppStorage(SwitchTransitionStyle.slowFactorDefaultsKey) private var slowFactor = 1.0

    var body: some View {
        Section {
            Picker("Slow motion", selection: $slowFactor) {
                ForEach([1.0, 2.0, 4.0, 10.0], id: \.self) { factor in
                    Text("\(Int(factor))×").tag(factor)
                }
            }
            .plumeID(AccessibilityID.debugSwitchSlowMotionPicker, value: "\(Int(slowFactor))×")
        } header: {
            Text("Switch animations")
        } footer: {
            Text("Applies from the next switch. The PLUME_SWITCH_ANIMATION_SCALE environment variable overrides it.")
                .foregroundStyle(.secondary)
        }
    }
}
#endif
