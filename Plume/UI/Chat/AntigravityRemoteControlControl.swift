import AppKit
import SwiftUI

/// Brief state-change notices for Antigravity Remote Control, with failures
/// retained until resolved.
struct AntigravityRemoteControlNotice: View, ThemedView {
    @Environment(\.theme) var theme
    let remote: AntigravityRemoteControl
    @State private var showsDetails = false
    @State private var transientStatus: AntigravityRemoteControl.Status?

    private var error: String? {
        remote.operationError ?? (remote.status == .errored ? "Antigravity could not establish remote access" : nil)
    }

    var body: some View {
        Group {
            if error != nil || transientStatus != nil {
                Button { showsDetails = true } label: {
                    RemoteControlToastContent(
                        symbol: error != nil ? "exclamationmark.triangle"
                            : transientStatus == .disabled ? "\(StatusSymbol.remoteControl.name).slash"
                            : StatusSymbol.remoteControl.name,
                        title: title,
                        detail: error,
                        tint: error != nil ? colors.danger
                            : transientStatus == .disabled ? colors.foreground : colors.attention
                    )
                }
                .buttonStyle(.plain)
                .help("Show Antigravity remote access and device details")
                .transition(.opacity)
                .plumeID(
                    AccessibilityID.remoteControlToast,
                    label: title,
                    value: error,
                    invoke: { showsDetails = true }
                )
            }
        }
        .animation(.easeInOut(duration: 0.2), value: error != nil || transientStatus != nil)
        .sheet(isPresented: $showsDetails) { AntigravityRemoteControlPanel(remote: remote) }
        .onChange(of: remote.status) { _, status in
            transientStatus = status == .errored ? nil : status
        }
        .onChange(of: remote.operation) { _, operation in
            if operation == .enabling { transientStatus = .connecting }
        }
        .task(id: transientStatus) {
            guard transientStatus != nil else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            transientStatus = nil
        }
    }

    private var title: String {
        if error != nil { return "Remote Control failed" }
        switch transientStatus {
        case .connected: return "Remote Control is on"
        case .connecting: return "Connecting…"
        case .disabled: return "Remote Control is off"
        case .errored: return "Remote Control failed"
        case nil: return "Remote Control"
        }
    }
}

/// Render once per pairing link, reusing the sharp Core Image QR renderer.
struct AntigravityPairingQRCode: View {
    let url: URL
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.white
            if let image {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(Spacing.s)
                    .accessibilityLabel("Scan this pairing code with your phone to connect Antigravity")
            } else if failed {
                Text("QR code unavailable. Use Copy Pairing Link.")
                    .font(.caption)
                    .foregroundStyle(.black)
                    .multilineTextAlignment(.center)
                    .padding(Spacing.s)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 180, height: 180)
        .fixedSize()
        .clipShape(.rect(cornerRadius: CornerRadius.medium))
        .plumeID(
            "antigravity-pairing-qr",
            value: "\(image != nil ? "ready" : failed ? "failed" : "loading"); characters=\(url.absoluteString.count)"
        )
        .task(id: url) {
            image = CodexPairingQRRenderer.image(for: url)
            failed = image == nil
        }
    }
}

struct AntigravityRemoteControlPanel: View, ThemedView {
    private enum CopiedField: Equatable { case link, code }

    private struct PanelAnimationState: Equatable {
        let status: AntigravityRemoteControl.Status
        let operation: AntigravityRemoteControl.Operation?
        let pairing: AntigravityRemoteControl.Pairing?
        let isLoadingPairing: Bool
        let pairingUnavailable: Bool
        let unpairUnavailable: Bool
        let deviceNumbers: [Int]
        let unpairingDeviceNumber: Int?
        let hasError: Bool
    }

    @Environment(\.theme) var theme
    let remote: AntigravityRemoteControl
    @Environment(\.dismiss) private var dismiss
    @State private var copiedField: CopiedField?
    @State private var copyCount = 0

    private var panelAnimationState: PanelAnimationState {
        PanelAnimationState(
            status: remote.status,
            operation: remote.operation,
            pairing: remote.pairing,
            isLoadingPairing: remote.isLoadingPairing,
            pairingUnavailable: remote.pairingUnavailable,
            unpairUnavailable: remote.unpairUnavailable,
            deviceNumbers: remote.devices.map(\.number),
            unpairingDeviceNumber: remote.unpairingDeviceNumber,
            hasError: remote.operationError != nil
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.base) {
            Text("Antigravity Remote Control").font(.headline)
            Text("Remote access applies to the Antigravity daemon on this Mac, not just this chat.")
                .foregroundStyle(.secondary)
            Text("Started for this macOS login session. It stays running until you disconnect or log out — closing \(AppIdentity.displayName) or an Antigravity tab does not stop it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Label(statusText, systemImage: statusSymbol)
                    .foregroundStyle(statusTint)
                Spacer()
                if remote.operation != nil { ProgressView().controlSize(.small) }
                Button {
                    Task { await remote.setEnabled(!remote.isAvailableForRemoteAccess) }
                } label: {
                    ZStack {
                        Text("Disconnect").hidden()
                        Text(remote.isAvailableForRemoteAccess ? "Disconnect" : "Connect")
                    }
                }
                .plumeID(
                    "antigravity-remote-toggle",
                    label: remote.isAvailableForRemoteAccess ? "Disconnect" : "Connect",
                    value: statusText,
                    invoke: { Task { await remote.setEnabled(!remote.isAvailableForRemoteAccess) } }
                )
                .disabled(remote.operation == .disabling)
            }
            if let error = remote.operationError {
                Text(error).foregroundStyle(colors.danger).textSelection(.enabled)
            } else if remote.status == .errored {
                Text("Antigravity could not establish remote access.")
                    .foregroundStyle(colors.danger)
            }
            if remote.status == .connected {
                Divider()
                Text("Pair a device").font(.subheadline.bold())
                if remote.pairingUnavailable {
                    Text("Personal accounts connect automatically when signed in to Antigravity on another device with the same account. One-time pairing codes are only used for Business accounts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Personal accounts connect automatically with the same sign-in. For Business accounts, generate a one-time pairing code to link another device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let pairing = remote.pairing {
                        pairingSection(for: pairing)
                            .opacity(remote.isLoadingPairing ? 0.55 : 1)
                    }
                    HStack(spacing: Spacing.xs) {
                        Button(
                            remote.isLoadingPairing
                                ? "Generating…"
                                : remote.pairing == nil ? "Generate Pairing Code" : "Generate New Code"
                        ) {
                            Task { await remote.startPairing() }
                        }
                        .plumeID(
                            "antigravity-remote-generate-pairing",
                            invoke: { Task { await remote.startPairing() } }
                        )
                        .disabled(remote.isLoadingPairing || remote.operation != nil)
                        if remote.isLoadingPairing {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                Divider()
                HStack {
                    Text("Connected devices").font(.subheadline.bold())
                    Spacer()
                    Button("Refresh") { Task { await remote.refresh() } }
                        .plumeID(
                            "antigravity-remote-refresh",
                            invoke: { Task { await remote.refresh() } }
                        )
                        .disabled(remote.isRefreshing || remote.isUnpairing || remote.operation != nil)
                }
                if remote.unpairUnavailable {
                    Text("Device unpairing is only available for Business accounts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if remote.devices.isEmpty {
                    Text(
                        remote.isRefreshing && !remote.hasLoadedStatus
                            ? "Loading devices…"
                            : remote.hasLoadedStatus
                                ? "No connected devices."
                                : "Connected devices could not be loaded."
                    )
                    .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            ForEach(remote.devices) { device in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(device.displayName)
                                        if let detail = device.detail {
                                            Text(detail)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if remote.unpairingDeviceNumber == device.number {
                                        ProgressView().controlSize(.small)
                                    }
                                    Button("Unpair", role: .destructive) {
                                        Task { await remote.unpairDevice(number: device.number) }
                                    }
                                    .plumeID(
                                        "antigravity-remote-unpair",
                                        label: device.displayName,
                                        invoke: { Task { await remote.unpairDevice(number: device.number) } }
                                    )
                                    .disabled(remote.unpairUnavailable || remote.isUnpairing || remote.operation != nil)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    // Sized after the text, or the list takes more than its rows and cuts off a line.
                    // The minimum keeps one row when the window is too short for the panel.
                    .frame(minHeight: 31, maxHeight: 180)
                    .layoutPriority(-1)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .plumeID("antigravity-remote-done", invoke: { dismiss() })
            }
        }
        .animation(.easeInOut(duration: 0.2), value: panelAnimationState)
        .padding(Spacing.l)
        .frame(width: 470)
        .onChange(of: remote.pairing) { _, _ in
            copiedField = nil
        }
        .task(id: copyCount) {
            guard copiedField != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1_500)) } catch { return }
            copiedField = nil
        }
        .task {
            await remote.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await remote.refresh()
            }
        }
    }

    @ViewBuilder
    private func pairingSection(for pairing: AntigravityRemoteControl.Pairing) -> some View {
        if let expiresAt = pairing.expiresAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if expiresAt <= context.date {
                    Text("Pairing code expired. Generate a new code.")
                        .foregroundStyle(.secondary)
                } else {
                    pairingDetails(for: pairing, expiresAt: expiresAt)
                }
            }
        } else {
            pairingDetails(for: pairing, expiresAt: nil)
        }
    }

    private func pairingDetails(
        for pairing: AntigravityRemoteControl.Pairing,
        expiresAt: Date?
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Scan the QR code or open the pairing link on your other device, or enter the code in Antigravity Remote Control.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: Spacing.base) {
                if let url = pairing.url {
                    AntigravityPairingQRCode(url: url)
                }
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    if let url = pairing.url {
                        Button(copiedField == .link ? "Copied" : "Copy Pairing Link") {
                            copyPairingValue(url.absoluteString, field: .link, pairing: pairing)
                        }
                        .plumeID(
                            "antigravity-remote-copy-link",
                            invoke: { copyPairingValue(url.absoluteString, field: .link, pairing: pairing) }
                        )
                    }
                    if let code = pairing.code {
                        Text(code)
                            .font(.title3.monospaced())
                            .textSelection(.enabled)
                        Button(copiedField == .code ? "Copied" : "Copy Code") {
                            copyPairingValue(code, field: .code, pairing: pairing)
                        }
                        .plumeID(
                            "antigravity-remote-copy-code",
                            invoke: { copyPairingValue(code, field: .code, pairing: pairing) }
                        )
                    }
                    if let expiresAt {
                        Text("Expires in \(expiresAt, style: .relative)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let expiresText = pairing.expiresText {
                        Text(expiresText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func copyPairingValue(
        _ string: String,
        field: CopiedField,
        pairing: AntigravityRemoteControl.Pairing
    ) {
        guard !pairing.isExpired() else { return }
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(string, forType: .string) {
            copiedField = field
            copyCount += 1
        }
    }

    private var statusText: String {
        if remote.operation == .disabling { return "Disconnecting…" }
        switch remote.status {
        case .disabled: return remote.operation == .enabling ? "Connecting…" : "Off"
        case .connecting: return "Connecting…"
        case .connected: return "On — \(remote.instanceName ?? "Antigravity host")"
        case .errored: return "Connection failed"
        }
    }

    private var statusSymbol: String {
        if remote.operation == .enabling || remote.operation == .disabling {
            return StatusSymbol.remoteControl.name
        }
        switch remote.status {
        case .disabled: return "\(StatusSymbol.remoteControl.name).slash"
        case .errored: return "exclamationmark.triangle"
        case .connecting, .connected: return StatusSymbol.remoteControl.name
        }
    }

    private var statusTint: Color {
        if remote.operation == .enabling || remote.operation == .disabling {
            return colors.foreground
        }
        switch remote.status {
        case .connected: return colors.attention
        case .errored: return colors.danger
        case .disabled, .connecting: return colors.foreground
        }
    }
}
