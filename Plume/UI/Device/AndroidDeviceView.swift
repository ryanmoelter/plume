import SwiftUI

/// A live Android device or iOS Simulator with its controls. Depends only on the session, so any
/// container can host it.
struct AndroidDeviceView: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    let session: DeviceSession
    @State private var confirmingShutDown = false
    @State private var confirmingEndReservation = false

    /// A live reservation's identity row and buttons need the width of a top bar.
    private func placement(for size: CGSize) -> DeviceToolbarPlacement {
        guard !session.hasLiveReservation, session.state != .endingReservation else { return .top }
        return DeviceToolbarPlacement.choose(tabSize: size, deviceAspect: session.toolbarAspect)
    }

    private var viewport: some View {
        ZStack {
            (ThemeChrome.background(for: colorScheme) ?? Color(nsColor: .windowBackgroundColor))
            DeviceSurface(session: session, background: ThemeChrome.background(for: colorScheme))
                .plumeID(AccessibilityID.deviceSurface, value: stateDescription)
            overlay
        }
        .overlay(alignment: .bottomLeading) { failureNotices }
    }

    private var failureNotices: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let failure = session.foldFailure {
                FailureToast(text: failure.message, isOpaque: true, lineLimit: nil, dismiss: session.dismissFoldFailure)
                    .plumeID(AccessibilityID.deviceFoldFailureNotice, value: failure.message, invoke: session.dismissFoldFailure)
                    .transition(.opacity)
            }
            if let failure = session.turnFailure {
                FailureToast(text: failure.message, isOpaque: true, dismiss: session.dismissTurnFailure)
                    .plumeID(AccessibilityID.deviceTurnFailureNotice, value: failure.message, invoke: session.dismissTurnFailure)
                    .transition(.opacity)
            }
        }
        .padding(Spacing.xs)
        .animation(.easeInOut(duration: 0.25), value: session.turnFailure?.id)
        .animation(.easeInOut(duration: 0.25), value: session.foldFailure?.id)
        .plumeTheme(bodySize: CGFloat(AppSettings.defaultChatFontSize), setsAmbientFont: false)
    }

    var body: some View {
        GeometryReader { proxy in
            let placement = placement(for: proxy.size)
            Group {
                switch placement {
                case .top:
                    VStack(spacing: 0) {
                        toolbar
                        Divider()
                        viewport
                    }
                case .leading:
                    HStack(spacing: 0) {
                        sideToolbar
                        Divider()
                        viewport
                    }
                }
            }
            .plumeID(AccessibilityID.deviceToolbarPlacement, value: placement == .top ? "top" : "leading")
        }
        .confirmationDialog(
            "Shut down \(session.displayName ?? "this emulator")?",
            isPresented: $confirmingShutDown
        ) {
            Button("Shut Down", role: .destructive) { session.shutDownEmulator() }
                .plumeID(AccessibilityID.emulatorShutDownConfirmButton, invoke: {
                    confirmingShutDown = false
                    session.shutDownEmulator()
                })
        } message: {
            Text("Anything else using it, such as an agent's adb connection, loses it too.")
        }
        .confirmationDialog(
            "End the reservation for \(session.displayName ?? "this device")?",
            isPresented: $confirmingEndReservation
        ) {
            Button("End Reservation", role: .destructive) { session.endReservation() }
                .plumeID(AccessibilityID.deviceEndReservationConfirmButton, invoke: {
                    confirmingEndReservation = false
                    session.endReservation()
                })
        } message: {
            Text("The device will be disconnected and stop costing money per minute.")
        }
        .alert(
            "Couldn't extend the reservation",
            isPresented: Binding(get: { session.extendError != nil }, set: { if !$0 { session.extendError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(session.extendError ?? "")
        }
    }

    private var hasFailedRelease: Bool {
        if case .releaseFailed = session.state { true } else { false }
    }

    /// The failure card's Try Again takes its place.
    private var offersEndReservation: Bool { session.canEndReservation && !hasFailedRelease }

    private var isEmulator: Bool { session.target?.isEmulator == true }

    private var deviceName: String {
        session.displayName ?? session.target?.fallbackName ?? "Device"
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.xxxs) {
                identity
                Spacer(minLength: Spacing.xs)
                controls(vertical: false)
            }
            VStack(spacing: Spacing.xxxs) {
                HStack(spacing: Spacing.xxxs) {
                    identity
                    Spacer(minLength: Spacing.xs)
                }
                HStack(spacing: Spacing.xxxs) {
                    Spacer(minLength: Spacing.xs)
                    controls(vertical: false)
                }
            }
        }
        .padding(.vertical, Spacing.xxs)
    }

    private var sideToolbar: some View {
        VStack(spacing: Spacing.xxxs) {
            controls(vertical: true)
            Spacer(minLength: 0)
        }
        .frame(width: DeviceToolbarPlacement.leadingThickness)
        .padding(.vertical, Spacing.xxs)
    }

    private var identity: some View {
        HStack(spacing: Spacing.xxxs) {
            Text(deviceName)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .padding(.leading, Spacing.xs)
            if session.hasLiveReservation {
                reservationControls
            }
        }
    }

    private func controls(vertical: Bool) -> some View {
        let axis = vertical ? AnyLayout(VStackLayout(spacing: Spacing.xxxs)) : AnyLayout(HStackLayout(spacing: Spacing.xxxs))
        return axis {
            Group {
                if session.isSimulator {
                    button("circle", "Go to the home screen", AccessibilityID.deviceHomeButton) { session.press(.home) }
                    separator(vertical: vertical)
                } else {
                    button("arrow.uturn.backward", "Go back", AccessibilityID.deviceBackButton) { session.press(.back) }
                    button("circle", "Go to the home screen", AccessibilityID.deviceHomeButton) { session.press(.home) }
                    button("square.on.square", "Show recent apps", AccessibilityID.deviceOverviewButton) { session.press(.overview) }
                    separator(vertical: vertical)
                }
                // A phone's orientation follows its own sensor and auto-rotate setting, but nobody
                // can turn a lab device. scrcpy's rotate only toggles, so it has no direction.
                if session.isRemote {
                    button("rotate.right", "Rotate the screen clockwise", AccessibilityID.deviceRotateButton) { session.rotate(clockwise: true) }
                    separator(vertical: vertical)
                } else if session.rotatesBothWays {
                    button("rotate.left", "Rotate the screen counterclockwise", AccessibilityID.deviceRotateLeftButton, value: session.rotation.orientationName) { session.rotate(clockwise: false) }
                    button("rotate.right", "Rotate the screen clockwise", AccessibilityID.deviceRotateRightButton, value: session.rotation.orientationName) { session.rotate(clockwise: true) }
                    separator(vertical: vertical)
                }
                DeviceFoldControls(session: session, vertical: vertical)
                button("speaker.minus", "Turn the volume down", AccessibilityID.deviceVolumeDownButton) { session.press(.volumeDown) }
                button("speaker.plus", "Turn the volume up", AccessibilityID.deviceVolumeUpButton) { session.press(.volumeUp) }
                button("power", "Press the power button", AccessibilityID.devicePowerButton) { session.press(.power) }
            }
            .disabled(!session.isConnected)
            Menu {
                if !(session.isRemote && offersEndReservation) {
                    Button("Change Device…") { session.changeDevice() }
                        .plumeID(AccessibilityID.deviceChangeDeviceMenuItem)
                }
                if session.isRemote {
                    let autoRotate = session.autoRotate ?? false
                    Button {
                        session.setAutoRotate(!autoRotate)
                    } label: {
                        Label("Auto-Rotate", systemImage: autoRotate ? "checkmark" : "xmark")
                    }
                    .disabled(session.autoRotate == nil || !session.isConnected)
                    .plumeID(AccessibilityID.deviceAutoRotateMenuItem, value: autoRotate ? "on" : "off")
                }
                if session.isPhysical {
                    if session.state == .streamingPaused {
                        Button("Turn On Streaming") { session.resumeStreaming() }
                            .plumeID(AccessibilityID.deviceStreamingMenuItem, value: "off")
                    } else {
                        Button("Turn Off Streaming") { session.pauseStreaming() }
                            .disabled(!session.canPauseStreaming)
                            .plumeID(AccessibilityID.deviceStreamingMenuItem, value: "on")
                    }
                    if !session.videoQualityLevels.isEmpty {
                        videoQualityPicker
                    }
                }
                if offersEndReservation {
                    Button("End Reservation…") { confirmingEndReservation = true }
                        .plumeID(AccessibilityID.deviceEndReservationMenuItem)
                }
                if isEmulator {
                    Button("Shut Down Emulator…") { confirmingShutDown = true }
                        .disabled(!session.canShutDownEmulator)
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.horizontal, Spacing.xs)
            .help("More device actions")
            .plumeID(AccessibilityID.deviceMoreMenu, label: "More device actions")
            .plumeMenuItem(
                AccessibilityID.emulatorShutDownMenuItem,
                isPresent: isEmulator,
                isEnabled: session.canShutDownEmulator
            ) { confirmingShutDown = true }
        }
    }

    @ViewBuilder
    private func separator(vertical: Bool) -> some View {
        if vertical {
            Divider().frame(width: 14).padding(.vertical, Spacing.xxs)
        } else {
            Divider().frame(height: 14).padding(.horizontal, Spacing.xxs)
        }
    }

    /// "Automatic" names the level it is at, since that level changes with the connection.
    private var videoQualityPicker: some View {
        let levels = session.videoQualityLevels
        return Picker("Video Quality", selection: Binding(get: { session.videoQualityChoice }, set: { session.setVideoQuality($0) })) {
            Text("Automatic (\(levels[min(session.videoQualityLevel, levels.count - 1)]))").tag(VideoQualityChoice.automatic)
            ForEach(levels.indices, id: \.self) { level in
                Text(levels[level]).tag(VideoQualityChoice.fixed(level))
            }
        }
        .pickerStyle(.menu)
        .plumeID(
            AccessibilityID.deviceVideoQualityMenu,
            value: session.videoQualityChoice == .automatic ? "automatic" : String(session.videoQualityLevel),
            setValue: { value in
                session.setVideoQuality(Int(value).map(VideoQualityChoice.fixed) ?? .automatic)
            }
        )
    }

    private var reservationControls: some View {
        HStack(spacing: Spacing.xxs) {
            TimelineView(.periodic(from: .now, by: 15)) { context in
                let minutes = session.reservation?.expiresAt.map { Self.minutesLeft(until: $0, now: context.date) }
                Text(minutes.map { "\($0) min left" } ?? "Reserved")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle((minutes ?? Int.max) < 3 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .plumeID(AccessibilityID.deviceTimeLeft, value: minutes.map(String.init))
            }
            if offersEndReservation {
                Button(action: extend) {
                    if session.isExtending {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("+\(DeviceSession.extendMinutes) min")
                    }
                }
                .controlSize(.small)
                .help("Extend the reservation by \(DeviceSession.extendMinutes) minutes")
                .plumeID(AccessibilityID.deviceExtendButton, invoke: extend)
                .disabled(session.isExtending)
                Button("End Reservation…") { confirmingEndReservation = true }
                    .controlSize(.small)
                    .tint(.red)
                    .plumeID(AccessibilityID.deviceEndReservationButton) { confirmingEndReservation = true }
            }
        }
        .padding(.leading, Spacing.xs)
    }

    private func extend() {
        session.extendReservation()
    }

    /// Rounded up, so "1 min left" shows until the reservation actually ends.
    static func minutesLeft(until expiry: Date, now: Date) -> Int {
        max(0, Int((expiry.timeIntervalSince(now) / 60).rounded(.up)))
    }

    private func button(_ symbol: String, _ help: String, _ id: String, value: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 24, height: 22)
        }
        .buttonStyle(.borderless)
        .help(help)
        .plumeID(id, label: help, value: value, invoke: action)
    }

    @ViewBuilder
    private var overlay: some View {
        switch session.state {
        case .connected, .needsDevice:
            EmptyView()
        case .locating, .connecting, .suspended:
            ProgressView()
                .controlSize(.small)
        case .streamingPaused:
            status("Streaming turned off", detail: "To save bandwidth.") {
                Button("Re-enable streaming") { session.resumeStreaming() }
                    .plumeID(AccessibilityID.deviceResumeStreamingButton)
            }
        case .booting:
            status("Booting \(session.displayName ?? (session.isSimulator ? "the simulator" : "the emulator"))…", showsProgress: true)
        case .shuttingDown:
            status("Shutting down \(session.displayName ?? "the simulator")…", showsProgress: true)
        case .notRunning where session.isSimulator:
            status("\(session.displayName ?? "This simulator") isn't booted.") {
                Button("Boot") { session.bootChosenDevice() }
                    .plumeID(AccessibilityID.simulatorBootButton, invoke: { session.bootChosenDevice() })
            }
        case .notRunning where session.isPhysical:
            status(
                "\(session.displayName ?? "This device") isn't connected.",
                detail: !session.adbFound
                    ? "adb wasn't found. Install Android SDK Platform-Tools with Android Studio's SDK Manager."
                    : !session.isWifi
                    ? "Connect it over USB and allow USB debugging on the device."
                    : session.wifiReconnectsByItself
                    ? "Turn on Wireless debugging on the device, on the same network as this Mac."
                    : "adb can't discover devices on this network, so it won't reconnect by itself. Choose Change Device… and pair or connect it again over Wi-Fi."
            ) {
                Button("Try Again") { session.locate() }
                    .plumeID(AccessibilityID.deviceRetryButton)
            }
        case .notRunning:
            status("\(session.displayName ?? "This emulator") isn't running.") {
                Button("Boot") { session.bootChosenDevice() }
                    .plumeID(AccessibilityID.emulatorBootButton, invoke: { session.bootChosenDevice() })
            }
        case .disconnected(let reason):
            status("Lost the connection to the \(session.isSimulator ? "simulator" : session.isPhysical ? "device" : "emulator").", detail: reason) {
                Button("Reconnect") { session.locate() }
                    .plumeID(AccessibilityID.deviceReconnectButton)
            }
        case .failed(let reason) where session.isSimulator:
            status("The simulator can't be shown.", detail: reason) {
                Button("Try Again") { session.locate() }
                    .plumeID(AccessibilityID.deviceRetryButton)
            }
        case .failed(let reason):
            status("The emulator could not start.", detail: reason) {
                Button("Try Again") { session.bootChosenDevice() }
                    .plumeID(AccessibilityID.emulatorBootButton, invoke: { session.bootChosenDevice() })
            }
        case .reserving:
            status(
                "Reserving \(session.displayName ?? "a remote device")…",
                detail: "This may take a minute or two",
                showsProgress: true
            )
        case .reservationEnded:
            status("The reservation for \(session.displayName ?? "this device") ended.") {
                reserveAgainButton
            }
        case .reservationFailed(let reason):
            status("Device Streaming didn't respond as expected.", detail: reason) {
                if session.hasLiveReservation {
                    Button("Try Again") { session.locate() }
                        .plumeID(AccessibilityID.deviceRetryButton)
                } else {
                    reserveAgainButton
                }
            }
        case .endingReservation:
            status(ReleaseCopy.ending(session.displayName ?? "this device"), showsProgress: true)
        case .releaseFailed(let reason):
            TimelineView(.periodic(from: .now, by: 15)) { context in
                let minutes = session.reservation?.expiresAt.map { Self.minutesLeft(until: $0, now: context.date) }
                status(
                    ReleaseCopy.failed(session.displayName ?? "this device"),
                    isWarning: true,
                    message: ReleaseCopy.charges(minutesLeft: minutes)
                        + " \(AppIdentity.displayName) also tries again when you close this tab or quit.",
                    detail: reason
                ) {
                    Button("Try Again") { session.endReservation() }
                        .plumeID(AccessibilityID.deviceRetryButton, invoke: session.endReservation)
                }
            }
        }
    }

    @ViewBuilder
    private var reserveAgainButton: some View {
        if session.remoteDetails?.model != nil {
            Button("Reserve Again") { session.reserveAgain() }
                .plumeID(AccessibilityID.deviceReserveAgainButton)
        }
    }

    private func status(
        _ title: String,
        isWarning: Bool = false,
        message: String? = nil,
        detail: String? = nil,
        showsProgress: Bool = false,
        @ViewBuilder actions: () -> some View = { EmptyView() }
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            if showsProgress { ProgressView().controlSize(.small) }
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                if isWarning {
                    ReleaseWarningIcon()
                        .plumeTheme(bodySize: CGFloat(AppSettings.defaultChatFontSize), setsAmbientFont: false)
                }
                Text(title)
            }
            .font(.headline)
            if let message {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                // A live reservation is ended only through End Reservation, which confirms first.
                if session.state == .reserving || !session.hasLiveReservation || hasFailedRelease {
                    Button(session.state == .reserving ? "Cancel" : "Change Device…") { session.changeDevice() }
                        .buttonStyle(.bordered)
                        .plumeID(AccessibilityID.deviceChangeDeviceButton, invoke: session.changeDevice)
                }
                actions()
                    .buttonStyle(.borderedProminent)
            }
            .padding(.top, Spacing.xxs)
        }
        .frame(maxWidth: 420, alignment: .leading)
        .padding(Spacing.l)
        .glassEffect(statusGlass, in: .rect(cornerRadius: CornerRadius.large))
        .padding(.horizontal, Spacing.l)
    }

    private var statusGlass: Glass {
        ThemeChrome.background(for: colorScheme).map { Glass.regular.tint($0.opacity(0.5)) } ?? .regular
    }

    private var stateDescription: String {
        switch session.state {
        case .needsDevice: "needsDevice"
        case .locating: "locating"
        case .notRunning: session.isSimulator ? "notBooted" : "notRunning"
        case .booting: "booting"
        case .shuttingDown: "shuttingDown"
        case .connecting: "connecting"
        case .connected: session.isStreaming ? "streaming" : "connected"
        case .suspended: "suspended"
        case .streamingPaused: "streamingPaused"
        case .disconnected: "disconnected"
        case .failed: "failed"
        case .reserving: "reserving"
        case .reservationEnded: "reservationEnded"
        case .reservationFailed: "reservationFailed"
        case .endingReservation: "endingReservation"
        case .releaseFailed: "releaseFailed"
        }
    }
}
