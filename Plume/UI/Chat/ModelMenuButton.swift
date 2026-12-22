import os
import AppKit
import SwiftUI

/// Keep native menu keyboard/navigation behavior, with explicit header image
/// visibility: macOS 27's automatic policy normally hides menu images.
struct ModelMenuButton: NSViewRepresentable {
    @Environment(\.openSettings) private var openSettings
    let state: ComposerSettings
    let label: String
    let onCustomModel: (AgentProviderKind) -> Void

    func makeNSView(context: Context) -> ModelPopupButton {
        let button = ModelPopupButton()
        button.isBordered = false
        button.title = ""
        button.target = button
        button.action = #selector(ModelPopupButton.clicked)
        Task { await AgentCLIAvailability.shared.load() }
        return button
    }

    func updateNSView(_ button: ModelPopupButton, context: Context) {
        button.setAccessibilityLabel("Model")
        button.setAccessibilityValue(label)
        button.setAccessibilityIdentifier(AccessibilityID.composerModelControl)
        button.prepareMenu = { installed in await state.refreshModels(installed: installed) }
        #if DEBUG
        button.tabID = state.tabID
        #endif
        button.preload(tabID: state.tabID)
        button.makeMenu = { installed in ModelMenu.make(state: state, installed: installed, onOpenSettings: { openSettings() }, onCustomModel: onCustomModel) }
    }
}

final class ModelPopupButton: NSButton {
    var prepareMenu: ((Set<AgentProviderKind>) async -> Void)?
    var makeMenu: ((Set<AgentProviderKind>) -> NSMenu)?
    private var checking = false
    private var refreshing = false
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    // The SwiftUI segment beneath this button supplies all its appearance.
    override func draw(_ dirtyRect: NSRect) {}

    #if DEBUG
    /// Its object is the ID of the tab whose menu opens.
    nonisolated static let openNotification = Notification.Name("PlumeModelMenuOpen")
    var tabID: UUID?
    private var openObserver: NSObjectProtocol?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let openObserver { NotificationCenter.default.removeObserver(openObserver) }
        openObserver = window == nil ? nil : NotificationCenter.default.addObserver(forName: Self.openNotification, object: nil, queue: .main) { [weak self] note in
            let target = note.object as? UUID
            MainActor.assumeIsolated {
                guard let self, self.tabID == target else { return }
                self.showModels()
            }
        }
    }
    #endif

    @objc func clicked() { showModels() }

    /// Opens from the cached catalogs and refreshes behind the menu; only the
    /// first ever open waits, for the CLI lookup.
    private func showModels() {
        let start = ContinuousClock.now
        if let installed = AgentCLIAvailability.shared.providers {
            finish(installed: installed, since: start)
            refreshInBackground(installed)
            return
        }
        guard !checking else { return }
        checking = true
        Task { [weak self] in
            let installed = await AgentCLIAvailability.shared.load()
            await self?.prepareMenu?(installed)
            self?.checking = false
            self?.finish(installed: installed, since: start)
        }
    }

    /// Warms the catalogs once a tab's composer mounts, at most once a minute per tab.
    func preload(tabID: UUID) {
        let now = ContinuousClock.now
        if let last = Self.lastPreload[tabID], last.duration(to: now) < .seconds(60) { return }
        Self.lastPreload[tabID] = now
        Task { [weak self] in
            let installed = await AgentCLIAvailability.shared.load()
            self?.refreshInBackground(installed)
        }
    }

    private static var lastPreload: [UUID: ContinuousClock.Instant] = [:]

    private func refreshInBackground(_ installed: Set<AgentProviderKind>) {
        guard !refreshing else { return }
        refreshing = true
        Task { [weak self] in
            await self?.prepareMenu?(installed)
            self?.refreshing = false
        }
    }

    private func finish(installed: Set<AgentProviderKind>, since start: ContinuousClock.Instant) {
        Log.app.info("model menu: click to popup \(start.duration(to: .now), privacy: .public)")
        // A run loop block, because a menu opened from inside a `Task` holds
        // every other main-actor job until it closes.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.showMenu(installed: installed) }
        }
    }

    private func showMenu(installed: Set<AgentProviderKind>) {
        guard window != nil, let menu = makeMenu?(AgentCLIInstallation.displayedProviders(installed)) else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.minY), in: self)
    }
}

@MainActor enum ModelMenu {
    static func make(state: ComposerSettings, installed: Set<AgentProviderKind>, settings: AppSettings? = nil, openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }, onOpenSettings: @escaping () -> Void = {}, onCustomModel: @escaping (AgentProviderKind) -> Void) -> NSMenu {
        let menu = NSMenu(title: "Model")
        menu.autoenablesItems = false
        let settings = settings ?? .shared
        settings.reconcileInstalledProviders(installed)
        let candidates: [AgentProviderKind] = state.canChangeProvider ? AgentProviderKind.allCases : [state.provider]
        let providers = candidates.filter { installed.contains($0) || !settings.dismissedMissingProviders.contains($0) }
        for (index, provider) in providers.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            let header = NSMenuItem.sectionHeader(title: provider.sectionHeaderTitle)
            header.image = NSImage(named: provider.assetName)?.copy() as? NSImage
            header.image?.size = NSSize(width: 14, height: 14)
            header.image?.isTemplate = true
            if #available(macOS 27.0, *) { header.preferredImageVisibility = .visible }
            menu.addItem(header)

            guard installed.contains(provider) else {
                menu.addItem(ModelActionItem(title: AgentCLIInstallation.downloadTitle(for: provider)) {
                    openURL(AgentCLIInstallation.downloadURL(for: provider))
                })
                menu.addItem(ModelActionItem(title: "Dismiss") { settings.dismissMissingProvider(provider) })
                continue
            }
            let defaultTitle = state.defaultModel(for: provider).map { "Default (\($0.label))" } ?? "Default"
            menu.addItem(ModelActionItem(title: defaultTitle) { state.clearModel(for: provider) })
            let topLevel = state.topLevelModels(for: provider)
            for model in topLevel {
                menu.addItem(ModelActionItem(title: model.label) { state.setModel(model, provider: provider) })
            }
            let more = NSMenu(title: "More")
            more.autoenablesItems = false
            for model in state.models(for: provider) where !topLevel.contains(model) {
                more.addItem(ModelActionItem(title: model.label) { state.setModel(model, provider: provider) })
            }
            if !more.items.isEmpty { more.addItem(.separator()) }
            more.addItem(ModelActionItem(title: "Other…") { onCustomModel(provider) })
            let moreItem = NSMenuItem(title: "More", action: nil, keyEquivalent: "")
            moreItem.submenu = more
            menu.addItem(moreItem)
        }
        if menu.items.isEmpty {
            menu.addItem(ModelActionItem(title: "Install a CLI in Settings…", perform: onOpenSettings))
        }
        return menu
    }
}

// Nonisolated so the stubs Swift synthesizes for NSMenuItem's other designated
// initializers match the nonisolated originals.
private nonisolated final class ModelActionItem: NSMenuItem {
    private let perform: () -> Void
    @MainActor init(title: String, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @MainActor @objc private func invoke() { perform() }
}
