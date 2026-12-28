import SwiftUI

/// Lists physical devices and running emulators to show, AVDs to boot, remote devices to reserve,
/// iOS Simulators, and macOS VM slots. Discovery runs only while this view is on screen.
struct DevicePickerView: View {
    let tab: TaskTab
    /// The device whose reservation just ended, after an attempt that failed.
    var endedReservationName: String?
    let onConnect: (PhysicalDevice) -> Void
    let onAttach: (RunningEmulator) -> Void
    let onBoot: (AVD) -> Void
    let onReserve: (RemoteDeviceModel, String) -> Void
    let onSimulator: (Simulator) -> Void

    @State private var lookup: AndroidSDKLookup?
    @State private var avds: [AVD] = []
    /// Nil until simctl answers.
    @State private var simulators: SimulatorCatalog.Listing?
    @State private var remoteSearch = ""
    @State private var isPairingOverWifi = false
    /// Held until the sheet is gone, because connecting replaces this view and the sheet with it.
    @State private var pairedDevice: PhysicalDevice?
    @Environment(\.openSettings) private var openSettings
    private var discovery: EmulatorDiscovery { .shared }
    private var physicalDiscovery: PhysicalDeviceDiscovery { .shared }
    private var remoteCatalog: RemoteDeviceCatalog { .shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                VStack(alignment: .leading, spacing: Spacing.xxxs) {
                    Label("Device", systemImage: "ipad.landscape.and.iphone")
                        .font(.title2.weight(.semibold))
                    if let endedReservationName {
                        let text = ReleaseCopy.ended(endedReservationName)
                        Text(text)
                            .foregroundStyle(.secondary)
                            .plumeID(AccessibilityID.devicePickerReservationEnded, value: text)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.25), value: endedReservationName)
                content
            }
            .frame(maxWidth: 460, alignment: .leading)
            .padding(Spacing.xl)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            discovery.retain()
            physicalDiscovery.retain()
        }
        .onDisappear {
            discovery.release()
            physicalDiscovery.release()
        }
        .onChange(of: remoteCatalog.selectedProject) {
            Task { await remoteCatalog.loadModels() }
        }
        .sheet(isPresented: $isPairingOverWifi, onDismiss: connectPairedDevice) {
            WirelessPairingSheet { device in
                pairedDevice = device
                isPairingOverWifi = false
            }
        }
        .task { await load(refresh: false) }
        .task { await loadSimulators() }
        .task {
            await remoteCatalog.loadIfNeeded()
            await remoteCatalog.loadModels()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch lookup {
        case nil:
            ProgressView().controlSize(.small)
        case .notFound(let searched):
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("No Android SDK or adb was found.").font(.headline)
                Text("Plume looked in:").foregroundStyle(.secondary)
                ForEach(searched, id: \.self) { path in
                    Text(path).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Button("Look Again", action: lookAgain)
                    .plumeID(AccessibilityID.devicePickerRetryButton)
            }
        case .found(let sdk):
            physicalSection(hasADB: sdk.adbURL != nil)
            emulatorSections(hasEmulator: sdk.emulatorURL != nil)
        }
        simulatorSection
        vmSection
        if case .found = lookup {
            remoteSection
        }
    }

    /// Hidden without a selected Xcode, since a Mac without one has no simulators to offer.
    @ViewBuilder
    private var simulatorSection: some View {
        switch simulators {
        case nil, .unavailable:
            EmptyView()
        case .failed(let message):
            section("iOS Simulators") {
                placeholder(message)
                Button("Try Again") { Task { await loadSimulators() } }
                    .plumeID(AccessibilityID.devicePickerRetryButton, label: "simulators")
                    .padding(.horizontal, Spacing.s)
                    .padding(.bottom, Spacing.s)
            }
        case .listed(_, let list):
            let groups = SimulatorCatalog.pickerGroups(list)
            section("iOS Simulators") {
                if groups.booted.isEmpty && groups.available.isEmpty {
                    placeholder("No iPhone, iPad or Apple Watch simulators exist. Create one in Xcode's Devices and Simulators window.")
                }
                if !groups.booted.isEmpty {
                    subheading("Booted")
                    ForEach(groups.booted, id: \.udid) { simulatorRow($0) }
                }
                ForEach(groups.available, id: \.form) { group in
                    subheading(group.form?.groupTitle ?? "Other")
                    ForEach(group.simulators, id: \.udid) { simulatorRow($0) }
                }
            }
        }
    }

    private func simulatorRow(_ simulator: Simulator) -> some View {
        row(
            title: simulator.name,
            symbol: simulator.form?.symbol,
            detail: simulator.isUp || simulator.isShuttingDown ? "\(simulator.runtime) · \(simulator.state)" : simulator.runtime,
            action: simulator.isUp || simulator.isShuttingDown ? "Show" : "Boot",
            id: AccessibilityID.devicePickerSimulatorRow,
            label: simulator.udid
        ) { onSimulator(simulator) }
    }

    @ViewBuilder
    private var vmSection: some View {
        if AppSettings.shared.labsVMsEnabled || VMManager.shared.hasVMFromBefore {
            section("macOS VMs") { VMPickerSection(tab: tab) }
        }
    }

    /// Remote devices this app reserved are adb devices too; they show as their own tabs instead.
    private var physicalDevices: [PhysicalDevice] {
        let remoteSerials = DeviceSessionManager.shared.remoteSerials
        return physicalDiscovery.phones(in: physicalDiscovery.devices.filter { !remoteSerials.contains($0.serial) })
    }

    private func physicalSection(hasADB: Bool) -> some View {
        section("Physical devices", accessory: { if hasADB { pairOverWifiButton } }) {
            if !hasADB {
                placeholder("adb wasn't found. Install Android SDK Platform-Tools with Android Studio's SDK Manager.")
            } else if physicalDevices.isEmpty {
                placeholder("No devices are connected. Connect one over USB with USB debugging on, or pair one over Wi-Fi.")
            }
            ForEach(physicalDevices) { device in
                row(
                    title: device.displayName,
                    detail: detail(for: device),
                    action: "Show",
                    id: AccessibilityID.devicePickerPhysicalRow,
                    label: device.serial
                ) { onConnect(device) }
                .disabled(!device.isReady)
            }
        }
    }

    private func connectPairedDevice() {
        guard let pairedDevice else { return }
        self.pairedDevice = nil
        onConnect(pairedDevice)
    }

    private var pairOverWifiButton: some View {
        Button("Pair over Wi-Fi…") { isPairingOverWifi = true }
            .controlSize(.small)
            .plumeID(AccessibilityID.devicePickerPairWifiButton) { isPairingOverWifi = true }
    }

    private func detail(for device: PhysicalDevice) -> String {
        let transport = device.isNetwork ? "Wi-Fi" : "USB"
        return switch device.state {
        case .ready: "\(transport) · \(device.serial)"
        case .unauthorized: device.isNetwork ? "Allow debugging on the device." : "Allow USB debugging on the device."
        case .offline: device.isNetwork ? "The device is offline. Check Wireless debugging is on." : "The device is offline. Reconnect it."
        case .other(let state): "\(transport) · adb reports it as \(state)."
        }
    }

    private var remoteSection: some View {
        section("Remote devices", accessory: { remoteProjectLine }) {
            switch remoteCatalog.availability {
            case .loading:
                ProgressView().controlSize(.small).padding(Spacing.s)
            case .cliMissing:
                remotePlaceholder("Reserve a device from Google's lab with the android command-line tool. Install it, then sign in from Settings ▸ Integrations.")
            case .signedOut:
                remotePlaceholder("Sign in to the android command-line tool in Settings ▸ Integrations to reserve a remote device.")
            case .failed(let message), .projectsFailed(_, let message):
                remotePlaceholder(message)
                Button("Try Again") { Task { await remoteCatalog.load(refresh: true) } }
                    .plumeID(AccessibilityID.devicePickerRemoteRetryButton)
                    .padding(.horizontal, Spacing.s)
            case .signedIn:
                remoteModels
            }
        }
    }

    @ViewBuilder
    private var remoteModels: some View {
        if let project = remoteCatalog.selectedProject {
            TextField("Search models", text: $remoteSearch)
                .textFieldStyle(.roundedBorder)
                .plumeID(AccessibilityID.devicePickerRemoteSearch, value: remoteSearch)
                .padding(Spacing.s)
            if remoteCatalog.isLoadingModels {
                ProgressView().controlSize(.small).padding(Spacing.s)
            } else if let error = remoteCatalog.modelsError {
                placeholder(error)
            } else if filteredModels.isEmpty {
                placeholder(remoteCatalog.models.isEmpty ? "No models are available." : "No models match.")
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !isSearching, !recentModels.isEmpty {
                        subheading("Recently used")
                        ForEach(recentModels, id: \.recentRowID) { modelRow($0, project: project, isRecent: true) }
                    }
                    ForEach(RemoteDeviceModel.FormFactor.allCases, id: \.self) { factor in
                        let models = filteredModels.filter { $0.formFactor == factor }
                        if !models.isEmpty {
                            subheading(factor.groupTitle)
                            ForEach(models) { modelRow($0, project: project) }
                        }
                    }
                }
            }
        } else {
            remotePlaceholder("No Google Cloud project is ready for device streaming.")
        }
    }

    private var isSearching: Bool { !remoteSearch.trimmingCharacters(in: .whitespaces).isEmpty }

    private var recentModels: [RemoteDeviceModel] {
        let byID = Dictionary(remoteCatalog.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return AppSettings.shared.recentRemoteDeviceModels.compactMap { byID[$0] }
    }

    private func subheading(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, Spacing.s)
            .padding(.top, Spacing.s)
            .padding(.bottom, Spacing.xxxs)
    }

    private func modelRow(_ model: RemoteDeviceModel, project: String, isRecent: Bool = false) -> some View {
        row(
            title: model.name,
            symbol: model.formFactor.symbol,
            detail: "\(model.manufacturer) · API \(model.api) · \(model.formFactor.title)",
            action: "Reserve",
            id: AccessibilityID.devicePickerRemoteRow,
            label: (isRecent ? "recent:" : "") + model.id,
            menu: isRecent ? { recentMenu(for: model) } : nil
        ) { onReserve(model, project) }
    }

    private func recentMenu(for model: RemoteDeviceModel) -> some View {
        Menu {
            Button("Remove from Recents") {
                AppSettings.shared.removeRecentRemoteDeviceModel(model.id)
            }
            .plumeID(AccessibilityID.devicePickerRecentRemoveItem, label: model.id) {
                AppSettings.shared.removeRecentRemoteDeviceModel(model.id)
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .plumeID(AccessibilityID.devicePickerRecentMenu, label: model.id)
    }

    private var filteredModels: [RemoteDeviceModel] {
        let query = remoteSearch.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return remoteCatalog.models }
        return remoteCatalog.models.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.manufacturer.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query)
        }
    }

    private func remotePlaceholder(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Open Settings", action: openIntegrationsSettings)
                .plumeID(AccessibilityID.devicePickerRemoteSettingsButton, invoke: openIntegrationsSettings)
        }
        .padding(Spacing.s)
    }

    private func openIntegrationsSettings() {
        UserDefaults.standard.set(SettingsPane.integrations.rawValue, forKey: SettingsPane.selectionKey)
        openSettings()
    }

    @ViewBuilder
    private func emulatorSections(hasEmulator: Bool) -> some View {
        section("Running emulators") {
            if discovery.running.isEmpty {
                placeholder("No emulators are running.")
            }
            ForEach(discovery.running, id: \.self) { emulator in
                row(
                    title: emulator.avdName,
                    detail: emulator.grpcToken == nil
                        ? "Can't attach: it published no gRPC token."
                        : emulator.adbSerial,
                    action: "Show",
                    id: AccessibilityID.devicePickerRunningRow,
                    label: emulator.avdID
                ) { onAttach(emulator) }
                .disabled(emulator.grpcToken == nil)
            }
        }
        section("Available emulators") {
            let available = avds.filter { avd in !discovery.running.contains { $0.avdID == avd.id } }
            if !hasEmulator {
                placeholder("The Android emulator isn't installed. Install it with Android Studio's SDK Manager.")
            } else if available.isEmpty {
                placeholder(avds.isEmpty ? "No virtual devices exist. Create one in Android Studio." : "Every virtual device is running.")
            }
            ForEach(available) { avd in
                row(
                    title: avd.displayName,
                    detail: avd.id,
                    action: "Boot",
                    id: AccessibilityID.devicePickerAvailableRow,
                    label: avd.id
                ) { onBoot(avd) }
            }
        }
    }

    @ViewBuilder
    private var remoteProjectLine: some View {
        if case .signedIn = remoteCatalog.availability, let project = remoteCatalog.selectedProject {
            if remoteCatalog.projects.count > 1 {
                Picker("Google Cloud Project", selection: Binding(
                    get: { project },
                    set: { remoteCatalog.selectedProject = $0 }
                )) {
                    ForEach(remoteCatalog.projects, id: \.self) { Text($0).tag($0) }
                }
                .font(.caption)
                .plumeID(AccessibilityID.devicePickerRemoteProjectPicker, value: project)
            } else {
                Text("Google Cloud Project: \(project)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func section(
        _ title: String,
        @ViewBuilder accessory: () -> some View = { EmptyView() },
        @ViewBuilder rows: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title).font(.headline)
            accessory()
            VStack(spacing: 0) { rows() }
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: CornerRadius.medium))
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.s)
    }

    private func row(
        title: String,
        symbol: String? = nil,
        detail: String?,
        action: String,
        id: String,
        label: String,
        menu: (() -> some View)? = nil as (() -> EmptyView)?,
        perform: @escaping () -> Void
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                if let symbol {
                    Label(title, systemImage: symbol)
                } else {
                    Text(title)
                }
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(action, action: perform)
                .plumeID(id, label: label, invoke: perform)
            if let menu { menu() }
        }
        .padding(Spacing.s)
    }

    private func lookAgain() {
        Task { await load(refresh: true) }
        Task { await loadSimulators() }
    }

    private func loadSimulators() async {
        simulators = await SimulatorCatalog.list()
    }

    private func load(refresh: Bool) async {
        let lookup = await AndroidSDKLocator.locate(refresh: refresh)
        self.lookup = lookup
        await discovery.refresh()
        if let sdk = lookup.sdk {
            avds = await AVDCatalog.list(sdk: sdk)
        }
    }
}

private extension RemoteDeviceModel {
    var recentRowID: String { "recent:" + id }
}
