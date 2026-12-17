#if DEBUG
import SwiftUI

struct SwitchAnimationsDebugSection: View {
    @AppStorage(SwitchTransitionStyle.stripDefaultsKey) private var morphsStrip = false
    @AppStorage(SwitchTransitionStyle.slowFactorDefaultsKey) private var slowFactor = 1.0

    var body: some View {
        Section {
            Picker("Tab strip on task switch", selection: $morphsStrip) {
                Text("Crossfade").tag(false)
                Text("Morph").tag(true)
            }
            .plumeID(AccessibilityID.debugSwitchStripPicker, value: morphsStrip ? "Morph" : "Crossfade")

            Picker("Slow motion", selection: $slowFactor) {
                ForEach([1.0, 2.0, 4.0, 10.0], id: \.self) { factor in
                    Text("\(Int(factor))×").tag(factor)
                }
            }
            .plumeID(AccessibilityID.debugSwitchSlowMotionPicker, value: "\(Int(slowFactor))×")
        } header: {
            Text("Switch animations")
        } footer: {
            Text(
                "Applies from the next task switch. The PLUME_SWITCH_STRIP and " +
                "PLUME_SWITCH_ANIMATION_SCALE environment variables override these."
            )
            .foregroundStyle(.secondary)
        }
    }
}
#endif
