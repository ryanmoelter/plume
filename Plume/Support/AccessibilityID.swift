import Foundation

/// Identifiers passed to `plumeID(_:)`, which sets the accessibility
/// identifier and registers the control with the debug control server.
/// `PlumeUITests` and other drivers query by these, not by the visible label.
enum AccessibilityID {
    // MARK: Sidebar

    static let taskRow = "task-row"
    static let taskStatusBadge = "task-status-badge"
    static let taskSubagentBadge = "task-subagent-badge"
    static let sidebarHomeRow = "sidebar-home-row"
    static let sidebarReviewsRow = "sidebar-reviews-row"
    static let sidebarIssuesRow = "sidebar-issues-row"
    static let groupHeader = "group-header"
    static let groupHeaderNewTaskButton = "group-header-new-task-button"
    static let groupHeaderDisclosureButton = "group-header-disclosure-button"
    static let newTaskButton = "new-task-button"
    static let newGroupButton = "new-group-button"
    static let sidebarArchiveButton = "sidebar-archive-button"
    static let taskArchiveButton = "task-archive-button"
    static let taskDeleteButton = "task-delete-button"
    static let taskRemoteControlToggle = "task-remote-control-toggle"
    static let taskRemoteControlAllButton = "task-remote-control-all-button"
    static let taskDeviceLeaseBadge = "task-device-lease-badge"
    static let taskDescription = "task-description"
    static let taskAgentGroup = "task-agent-group"
    static let taskProviderIcon = "task-provider-icon"
    static let taskAgentProviderIcon = "task-agent-provider-icon"
    static let taskAgentCapToggle = "task-agent-cap-toggle"
    static let taskEditButton = "task-edit-button"
    static let groupNewTaskMenuItem = "group-new-task-menu-item"
    static let groupEditButton = "group-edit-button"
    static let groupHeaderEditButton = "group-header-edit-button"
    static let sidebarNameField = "sidebar-name-field"
    static let sidebarDescriptionField = "sidebar-description-field"
    static let sidebarAppearancePopover = "sidebar-appearance-popover"
    static let sidebarTintSwatch = "sidebar-tint-swatch"
    static let sidebarIconSwatch = "sidebar-icon-swatch"
    static let sidebarSFSymbolsLink = "sidebar-sf-symbols-link"
    static let sidebarIconNameField = "sidebar-icon-name-field"
    static let sidebarIconSuggestions = "sidebar-icon-suggestions"
    static let sidebarIconNoMatch = "sidebar-icon-no-match"
    static let sidebarIconSuggestionRow = "sidebar-icon-suggestion-row"
    static let sidebarIconClearButton = "sidebar-icon-clear-button"
    static let sidebarIconRevertButton = "sidebar-icon-revert-button"
    static let archivedTaskUnarchiveButton = "archived-task-unarchive-button"
    static let sidebarSettingsButton = "sidebar-settings-button"
    static let sidebarKeepAwakeButton = "sidebar-keep-awake-button"
    static let sidebarQuotaRow = "sidebar-quota-row"
    static let sidebarQuotaFable = "sidebar-quota-fable"
    static let sidebarQuotaCredit = "sidebar-quota-credit"
    static let sidebarQuotaFablePopover = "sidebar-quota-fable-popover"
    static let sidebarQuotaCreditPopover = "sidebar-quota-credit-popover"
    static let sidebarBuildLabel = "sidebar-build-label"
    static let keepAwakePanel = "keep-awake-panel"
    static let keepAwakeModePicker = "keep-awake-mode-picker"
    static let keepAwakeReasonRow = "keep-awake-reason-row"
    static let keepAwakeLidNote = "keep-awake-lid-note"
    static let keepAwakeLidToggle = "keep-awake-lid-toggle"
    static let devicesKeepShortcutsToggle = "devices-keep-shortcuts-toggle"
    static let taskProgress = "task-progress"
    static let taskProjectLine = "task-project-line"
    static let taskBranchLine = "task-branch-line"
    static let taskPRLine = "task-pr-line"
    static let taskLinearIssueLine = "task-linear-issue-line"
    static let taskPinnedPullRequestLine = "task-pinned-pull-request-line"
    static let taskLinkedPullRequestLine = "task-linked-pull-request-line"
    static let taskLinkOverflowLine = "task-link-overflow-line"
    static let taskRequestChip = "task-request-chip"
    static let taskIssueChip = "task-issue-chip"
    static let keepAwakeLidApprovalButton = "keep-awake-lid-approval-button"
    static let keepAwakeLidInstallButton = "keep-awake-lid-install-button"
    static let keepAwakeLidUninstallButton = "keep-awake-lid-uninstall-button"
    static let keepAwakeLidReinstallButton = "keep-awake-lid-reinstall-button"
    static let keepAwakeLidChangingButton = "keep-awake-lid-changing-button"
    static let keepAwakeThermalPicker = "keep-awake-thermal-picker"
    static let sidebarUpdateButton = "sidebar-update-button"
    static let sidebarAgentUpdatesButton = "sidebar-agent-updates-button"
    static let sidebarAgentUpdatesPanel = "sidebar-agent-updates-panel"
    static let sidebarSkillsOutdatedButton = "sidebar-skills-outdated-button"

    // MARK: Home

    static let homeView = "home-view"
    static let homeGreeting = "home-greeting"
    static let homeRow = "home-row"
    static let homeSideWorkChip = "home-side-work-chip"
    static let homeEmptyState = "home-empty-state"
    static let homeNeedsAttentionHeader = "home-needs-attention-header"
    static let homeIdleHeader = "home-idle-header"
    static let homeFromLastTimeHeader = "home-from-last-time-header"
    static let homeNotStartedHeader = "home-not-started-header"
    static let homeReviewsGroupHeader = "home-reviews-group-header"
    static let homeReviewsGroupTitle = "home-reviews-group-title"
    static let homeReviewRow = "home-review-row"
    /// A row's open mark, labelled like `homeReviewRow`.
    static let homeReviewRowOpen = "home-review-row-open"
    /// A row's `…` menu, labelled like `homeReviewRow`; its items are below.
    static let homeReviewRowMenu = "home-review-row-menu"
    static let homeReviewRowOpenInPlume = "home-review-row-open-in-plume-menu-item"
    static let homeReviewRowOpenOnGitHub = "home-review-row-open-on-github-menu-item"
    static let homeReviewRowCopyURL = "home-review-row-copy-url-menu-item"
    static let homeReviewRowAlwaysOpenIn = "home-review-row-always-open-in-menu-item"
    static let settingsReviewQueueOwnerPrefixPicker = "settings-review-queue-owner-prefix-picker"
    static let homeReviewsEmptyState = "home-reviews-empty-state"
    static let homeReviewsError = "home-reviews-error"
    static let homeReviewsLoading = "home-reviews-loading"
    static let homeComposerError = "home-composer-error"
    static let homeSkillsInstallButton = "home-skills-install-button"
    static let homeSkillsNotNowButton = "home-skills-not-now-button"
    static let homeRetentionNotNowButton = "home-retention-not-now-button"
    static let homeRetentionKeepButton = "home-retention-keep-button"
    static let homeComposerGroupMenu = "home-composer-group-menu"
    static let homeComposerProjectMenu = "home-composer-project-menu"
    static let homeComposerSubfolderMenu = "home-composer-subfolder-menu"
    static let homeComposerWorkspaceMenu = "home-composer-workspace-menu"

    // MARK: Settings

    static let linearAPIKeyField = "linear-api-key-field"
    static let linearAddAccountButton = "linear-add-account-button"
    static let linearRemoveAccountButton = "linear-remove-account-button"
    static let linearAccountRow = "linear-account-row"
    static let linearAccountInfoButton = "linear-account-info-button"
    static let linearAccountRefreshButton = "linear-account-refresh-button"
    static let linearCreateKeyLink = "linear-create-key-link"
    static let deviceToolbarPlacement = "device-toolbar-placement"
    static let pullRequestDestinationPicker = "pull-request-destination-picker"
    static let linearIssueDestinationPicker = "linear-issue-destination-picker"
    static let settingsAboutReleaseNotesLink = "settings-about-release-notes-link"
    static let linearShowIssuesToggle = "linear-show-issues-toggle"
    static let linearBareIssueChipsToggle = "linear-bare-issue-chips-toggle"
    static let linearStateColorsPicker = "linear-state-colors-picker"
    static let linearShowAddFormButton = "linear-show-add-form-button"
    static let linearCancelAddButton = "linear-cancel-add-button"
    static let linearAccountDetailsToggle = "linear-account-details-toggle"
    static let linearStateColorsPreviewButton = "linear-state-colors-preview-button"

    static let settingsPane = "settings-pane"
    static let settingsDefaultProviderPicker = "settings-default-provider-picker"
    static let settingsDefaultClaudeModelPicker = "settings-default-claude-model-picker"
    static let settingsThemeReloadButton = "settings-theme-reload-button"
    static let settingsAccentSwatch = "settings-accent-swatch"
    static let settingsExtendedPaletteToggle = "settings-extended-palette-toggle"
    static let settingsOtherPaletteButton = "settings-other-palette-button"
    static let settingsSidebarShowsTaskColorBarToggle = "settings-sidebar-shows-task-color-bar-toggle"
    static let settingsCollapseFinishedTurnsToggle = "settings-collapse-finished-turns-toggle"
    static let settingsSidebarColorsTaskNamesToggle = "settings-sidebar-colors-task-names-toggle"
    static let settingsSidebarBoldTaskNamesToggle = "settings-sidebar-bold-task-names-toggle"
    static let settingsSidebarBoldAgentAttentionToggle = "settings-sidebar-bold-agent-attention-toggle"
    static let settingsAlwaysShowsCreditAndFableQuotaToggle = "settings-always-shows-credit-and-fable-quota-toggle"
    static let settingsReadsClaudeUsageToggle = "settings-reads-claude-usage-toggle"
    static let settingsTranscriptRetentionStatus = "settings-transcript-retention-status"
    static let settingsTranscriptRetentionValue = "settings-transcript-retention-value"
    static let settingsTranscriptRetentionWarning = "settings-transcript-retention-warning"
    static let keepTranscriptsSpinner = "keep-transcripts-spinner"
    static let settingsKeepTranscriptsButton = "settings-keep-transcripts-button"
    static let keepTranscriptsConfirmButton = "keep-transcripts-confirm-button"
    static let keepTranscriptsCancelButton = "keep-transcripts-cancel-button"
    static let chatStartNewChatButton = "chat-start-new-chat-button"
    static let chatStartNewChatConfirm = "chat-start-new-chat-confirm"
    static let chatStartNewChatCancel = "chat-start-new-chat-cancel"
    static let chatUnsentNotice = "chat-unsent-notice"
    static let chatHeldNotice = "chat-held-notice"
    static let settingsDefaultAntigravityModePicker = "settings-default-antigravity-mode-picker"
    static let settingsAntigravityAutoCompactField = "settings-antigravity-auto-compact-field"
    static let settingsRemoteControlForNewSessionsPicker = "settings-remote-control-for-new-sessions-picker"
    static let settingsAutoContinuesStoppedRepliesToggle = "settings-auto-continues-stopped-replies-toggle"
    static let settingsSidebarColorsTaskIconsToggle = "settings-sidebar-colors-task-icons-toggle"
    static let settingsSidebarTwoToneIconsToggle = "settings-sidebar-two-tone-icons-toggle"
    static let settingsSidebarPreview = "settings-sidebar-preview"
    static let settingsSidebarSuggestsFilledIconsToggle = "settings-sidebar-suggests-filled-icons-toggle"
    static let importSourceItem = "import-source-item"
    static let sidebarImportMenu = "sidebar-import-menu"
    static let settingsCommandLineToolToggle = "settings-command-line-tool-toggle"
    static let settingsCommandLineToolUpdateButton = "settings-command-line-tool-update-button"
    static let settingsWTToggle = "settings-wt-toggle"
    static let settingsWTUpdateButton = "settings-wt-update-button"
    static let settingsStackToggle = "settings-stack-toggle"
    static let settingsStackUpdateButton = "settings-stack-update-button"
    static let settingsSkillsInstallAllButton = "settings-skills-install-all-button"
    static let settingsSkillState = "settings-skill-state"
    static let settingsSkillInstallButton = "settings-skill-install-button"
    static let settingsSkillUpdateButton = "settings-skill-update-button"
    static let settingsSkillReplaceButton = "settings-skill-replace-button"
    static let settingsSkillConfirmReplaceButton = "settings-skill-confirm-replace-button"
    static let settingsSkillRemoveButton = "settings-skill-remove-button"
    static let settingsShellSetupCopyButton = "settings-shell-setup-copy-button"
    static let settingsShellSetupAddButton = "settings-shell-setup-add-button"
    static let settingsShellSetupStatus = "settings-shell-setup-status"
    static let settingsNerdFontPicker = "settings-nerd-font-picker"
    static let settingsNerdFontStatus = "settings-nerd-font-status"
    static let settingsProjectRow = "settings-project-row"
    static let settingsProjectAddButton = "settings-project-add-button"
    static let settingsProjectRemoveButton = "settings-project-remove-button"
    static let settingsProjectField = "settings-project-field"
    static let settingsProjectForgePicker = "settings-project-forge-picker"
    static let settingsProjectNoPrefixToggle = "settings-project-no-prefix-toggle"
    static let settingsProjectListAddButton = "settings-project-list-add-button"
    static let settingsProjectListRemoveButton = "settings-project-list-remove-button"
    static let settingsProjectListUseDefaultButton = "settings-project-list-use-default-button"
    static let settingsSummarizeTaskTitlesToggle = "settings-summarize-task-titles-toggle"
    static let settingsRestoreTerminalOutputToggle = "settings-restore-terminal-output-toggle"
    static let settingsRestoreTerminalOutputCaption = "settings-restore-terminal-output-caption"
    static let settingsTaskTitlesCaption = "settings-task-titles-caption"
    static let settingsImportCmuxButton = "settings-import-cmux-button"
    static let settingsImportOrcaButton = "settings-import-orca-button"
    static let settingsImportClaudeDesktopButton = "settings-import-claude-desktop-button"
    static let importRow = "import-row"
    static let importRunningWarning = "import-running-warning"
    static let importSelectAllButton = "import-select-all-button"
    static let importSelectNoneButton = "import-select-none-button"
    static let importCancelButton = "import-cancel-button"
    static let importConfirmButton = "import-confirm-button"
    static let settingsCodexProgressInInfoPaneToggle = "settings-codex-progress-in-info-pane-toggle"
    static let settingsSeedAgentCardsButton = "settings-seed-agent-cards-button"
    static let settingsSeedFixturesButton = "settings-seed-fixtures-button"
    static let settingsRemoveFixturesButton = "settings-remove-fixtures-button"
    static let settingsAboutNotabilityLink = "settings-about-notability-link"
    static let settingsAboutHeypennyLink = "settings-about-heypenny-link"
    static let composerSendKeyPicker = "composer-send-key-picker"
    static let escapeInterruptsTurnToggle = "escape-interrupts-turn-toggle"
    static let queuedMessageDeliveryPicker = "queued-message-delivery-picker"
    static let shortcutRecorder = "shortcut-recorder"
    static let shortcutResetButton = "shortcut-reset-button"
    static let shortcutResetAllButton = "shortcut-reset-all-button"
    static let fullDiskAccessOpenButton = "full-disk-access-open-button"
    static let fullDiskAccessDismissButton = "full-disk-access-dismiss-button"
    static let fullDiskAccessStatus = "full-disk-access-status"
    static let fullDiskAccessManageButton = "full-disk-access-manage-button"
    static let updatesAutoCheckToggle = "updates-auto-check-toggle"
    static let updatesCheckNowButton = "updates-check-now-button"
    static let updatesChannelPicker = "updates-channel-picker"
    static let debugUpdatesFeedURLField = "debug-updates-feed-url-field"
    static let debugUpdatesCheckBackgroundButton = "debug-updates-check-background-button"
    static let debugUpdatesResetStateButton = "debug-updates-reset-state-button"
    static let debugSwitchSlowMotionPicker = "debug-switch-slow-motion-picker"
    static let debugFoldSpeedPicker = "debug-fold-speed-picker"
    static let debugFoldReplayButton = "debug-fold-replay-button"
    static let debugThemeOverridePicker = "debug-theme-override-picker"
    static let debugGreetingOverridePicker = "debug-greeting-override-picker"

    // MARK: Tab strip

    /// One per pane, labelled like `newTabButton`.
    static let tabStrip = "tab-strip"
    static let maximizePaneButton = "maximize-pane-button"
    static let tabChip = "tab-chip"
    static let tabChipClose = "tab-chip-close"
    static let tabChipProviderIcon = "tab-chip-provider-icon"
    /// Present on an agent chip only while its tab waits on background tasks;
    /// its value is the status's raw value.
    static let tabChipStatus = "tab-chip-status"
    /// The arrow in front of a child session's title.
    static let tabChipChildMarker = "tab-chip-child-marker"
    static let tabChildrenToggle = "tab-children-toggle"
    /// The bar under a parent tab and its attached children, labelled like
    /// the parent's chip.
    static let tabGroupBar = "tab-group-bar"
    /// The chip's context menu, each labelled like its `tabChip`.
    static let tabMoveToOtherPaneMenuItem = "tab-move-to-other-pane-menu-item"
    static let tabCloseSplitMenuItem = "tab-close-split-menu-item"
    static let tabOpenInSplitMenuItem = "tab-open-in-split-menu-item"
    static let tabSwitchTransportMenuItem = "tab-switch-transport-menu-item"
    static let tabStartFreshMenuItem = "tab-start-fresh-menu-item"
    static let tabMoveToNewTaskMenuItem = "tab-move-to-new-task-menu-item"
    static let tabMoveNextToParentMenuItem = "tab-move-next-to-parent-menu-item"
    static let taskAgentChildMarker = "task-agent-child-marker"
    /// The starter's name above a detached child; `value` is the name shown.
    static let taskAgentStarter = "task-agent-starter"
    /// A `.other` note from another session in the chat, which selects its tab.
    static let sideSessionEventRow = "side-session-event-row"
    /// A proposed session's whole card and its buttons; `label` is the
    /// proposal's task_id.
    static let proposalCard = "proposal-card"
    static let proposalStartButton = "proposal-start-button"
    static let proposalDismissButton = "proposal-dismiss-button"
    /// A started card's line, which selects the child's tab.
    static let proposalStartedRow = "proposal-started-row"
    /// A dismissed or expired card's state, in `value`.
    static let proposalState = "proposal-state"
    /// An offered session's whole card and its buttons; `label` is the call's
    /// tool use id.
    static let offerCard = "offer-card"
    static let offerNewSessionButton = "offer-new-session-button"
    static let offerDoItHereButton = "offer-do-it-here-button"
    /// An offer card's state, in `value`, as `ChildSessionOfferCardState.word`
    /// says it. A started card's also names the child and selects its tab.
    static let offerState = "offer-state"
    /// "Show more" under a cut brief, with `value` `collapsed` or `expanded`.
    /// `label` is the proposal's task_id or the offer's tool use id.
    static let proposalBriefToggle = "proposal-brief-toggle"
    static let offerBriefToggle = "offer-brief-toggle"
    /// In both the task row's and the tab chip's context menu.
    static let markUnreadButton = "mark-unread-button"
    /// Takes `markUnreadButton`'s place while any of its tabs is unread.
    static let markReadButton = "mark-read-button"
    static let newTabButton = "new-tab-button"
    /// One per on-screen tab; `value` is "focused" on the focused one.
    static let tabPane = "tab-pane"
    static let splitDivider = "split-divider"
    /// Splits the selected task to the right, or closes its split. The menu
    /// item reads disabled in a scratch instance, so drivers invoke this.
    static let splitToggle = "split-toggle"
    static let newChatTabMenuItem = "new-chat-tab-menu-item"
    static let newTerminalTabMenuItem = "new-terminal-tab-menu-item"
    static let newTaskCommand = "new-task-command"
    static let newTerminalTaskCommand = "new-terminal-task-command"
    /// Run File > New Agent Task and New Terminal Task; the menu items read
    /// disabled in a scratch instance, so drivers invoke these.
    static let newTaskInvoke = "new-task-invoke"
    static let newTerminalTaskInvoke = "new-terminal-task-invoke"
    static let newAndroidDeviceTabMenuItem = "new-android-device-tab-menu-item"
    /// Both show the open palette.
    static let newMarkdownTabMenuItem = "new-markdown-tab-menu-item"
    static let openMarkdownCommand = "open-markdown-command"
    /// `label` is the project root; `value` is "searching" or "ready".
    static let markdownOpenPalette = "markdown-open-palette"
    static let markdownOpenField = "markdown-open-field"
    /// Labelled with the file's path relative to the project root.
    static let markdownOpenRow = "markdown-open-row"
    /// Labelled with the path it creates; `value` starts "refused:" when the name can't be created.
    static let markdownOpenCreate = "markdown-open-create"
    /// Shows the modal open panel, which drivers can't reach.
    static let markdownOpenFolder = "markdown-open-folder"
    static let markdownOpenError = "markdown-open-error"
    static let saveCommand = "save-command"
    /// A markdown tab's text view; `value` is "dirty" while it has unsaved changes.
    static let markdownEditor = "markdown-editor"
    /// The banner over a markdown tab whose file changed or vanished; `value` is the `diskState`.
    static let markdownDiskBanner = "markdown-disk-banner"
    static let markdownReloadButton = "markdown-reload-button"
    static let markdownKeepMineButton = "markdown-keep-mine-button"
    /// An image or video tab's content, labelled with the file name; `value` is its `FileMediaDocument.Phase` word.
    static let fileMedia = "file-media"
    /// Its image, and the badge shown while zoomed. `value` is the zoom, such as `43% fitted` or `150%`.
    static let fileImageCanvas = "file-image-canvas"
    static let fileImageZoomBadge = "file-image-zoom-badge"
    static let fileMediaRevealButton = "file-media-reveal-button"
    static let fileMediaOpenButton = "file-media-open-button"
    static let markdownRevealButton = "markdown-reveal-button"
    static let markdownShowHereButton = "markdown-show-here-button"
    static let markdownSaveMenuItem = "markdown-save-menu-item"
    static let markdownRevealMenuItem = "markdown-reveal-menu-item"
    /// The dot on a markdown tab's chip while it has unsaved changes.
    static let tabChipUnsaved = "tab-chip-unsaved"
    /// A review queue tab's content; `value` counts the rows per group.
    static let reviewQueueTab = "review-queue-tab"
    static let newAndroidDeviceTabCommand = "new-android-device-tab-command"

    // MARK: Web tab

    static let newWebTabMenuItem = "new-web-tab-menu-item"
    static let newWebTabCommand = "new-web-tab-command"
    static let webBackButton = "web-back-button"
    static let webForwardButton = "web-forward-button"
    /// `value` is `reload`, or `stop` while the page loads.
    static let webReloadButton = "web-reload-button"
    /// `value` is the page's URL; `setValue` types an address and navigates.
    static let webAddressField = "web-address-field"
    static let webOpenInBrowserButton = "web-open-in-browser-button"
    /// `value` is the load progress, 0–1, while the page loads.
    static let webProgress = "web-progress"
    static let webSignInOffer = "web-sign-in-offer"
    static let webImportSignInButton = "web-import-sign-in-button"
    static let labsWebImportSignInButton = "labs-web-import-sign-in-button"
    static let labsWebClearSignInButton = "labs-web-clear-sign-in-button"
    static let labsWebConfirmClearButton = "labs-web-confirm-clear-button"
    /// The page itself; `value` is its URL.
    static let webView = "web-view"
    static let webLoadError = "web-load-error"
    static let webTryAgainButton = "web-try-again-button"
    static let webShowHereButton = "web-show-here-button"
    /// The bar's notice of a finished download; `value` is the file's name,
    /// or `failed`.
    static let webDownloadNotice = "web-download-notice"
    static let webDownloadShowInFinderButton = "web-download-show-in-finder-button"
    /// The bar asking whether to open an app or download a file the page
    /// asked for; `value` is `openApp` or `download`.
    static let webRequestBar = "web-request-bar"
    /// Open or Download.
    static let webRequestAllowButton = "web-request-allow-button"
    static let webRequestIgnoreButton = "web-request-ignore-button"
    /// The running download's progress; `value` is 0–1, absent while its
    /// size is unknown.
    static let webDownloadProgress = "web-download-progress"
    /// A page's `alert`, `confirm` or `prompt`, over the page; `value` is
    /// the kind.
    static let webDialog = "web-dialog"
    static let webDialogOKButton = "web-dialog-ok-button"
    static let webDialogCancelButton = "web-dialog-cancel-button"
    /// A `prompt`'s text; `setValue` replaces it.
    static let webDialogTextField = "web-dialog-text-field"
    static let webOpenLocationCommand = "web-open-location-command"
    static let webReloadCommand = "web-reload-command"
    static let webStopCommand = "web-stop-command"
    static let webBackCommand = "web-back-command"
    static let webForwardCommand = "web-forward-command"
    /// The Tab menu's web commands, registered by the focused web tab so a
    /// driver can invoke them without the menu.
    static let webOpenLocationInvoke = "web-open-location-invoke"
    static let webReloadInvoke = "web-reload-invoke"
    static let webStopInvoke = "web-stop-invoke"
    static let webBackInvoke = "web-back-invoke"
    static let webForwardInvoke = "web-forward-invoke"
    static let artifactLinkOpeningPicker = "artifact-link-opening-picker"
    static let settingsImageSplitToggle = "settings-image-split-toggle"
    static let settingsImageSplitCaption = "settings-image-split-caption"
    static let settingsMarkdownSplitToggle = "settings-markdown-split-toggle"
    /// A VM tab's whole content; `value` is its `VMTabPhase.label`.
    static let vmTab = "vm-tab"
    static let vmSurface = "vm-surface"
    static let vmToolbarSlot = "vm-toolbar-slot"
    static let vmToolbarState = "vm-toolbar-state"
    static let vmToolbarIP = "vm-toolbar-ip"
    static let vmToolbarHolder = "vm-toolbar-holder"
    static let vmToolbarExpiry = "vm-toolbar-expiry"
    static let vmCaptureKeysToggle = "vm-capture-keys-toggle"
    static let vmReleaseButton = "vm-release-button"
    static let vmForceReleaseConfirmButton = "vm-force-release-confirm-button"
    static let vmForceReleaseCancelButton = "vm-force-release-cancel-button"
    static let vmResetButton = "vm-reset-button"
    static let vmChangeSlotButton = "vm-change-slot-button"
    static let vmStartButton = "vm-start-button"
    static let vmRetryButton = "vm-retry-button"
    static let vmBootProgress = "vm-boot-progress"
    static let vmErrorText = "vm-error-text"
    static let vmActionError = "vm-action-error"
    /// Labelled with the slot's key, `vm:1`.
    static let vmPickerRow = "vm-picker-row"
    static let vmPickerClaimButton = "vm-picker-claim-button"
    static let vmPickerShowButton = "vm-picker-show-button"
    static let vmPickerError = "vm-picker-error"
    static let vmPickerUnsupported = "vm-picker-unsupported"
    /// A VM tab whose slot is free while Labs has VMs off.
    static let vmLabsOff = "vm-labs-off"
    static let labsVMsToggle = "labs-vms-toggle"
    static let labsReviewToggle = "labs-review-toggle"
    static let labsWebTabsToggle = "labs-web-tabs-toggle"
    /// The turn summary picker. `value` is the mode's raw value (`off`,
    /// `oneLine`, `bullets`); setting it picks one.
    static let turnSummaryPicker = "turn-summary-picker"
    static let animateTypedTextToggle = "animate-typed-text-toggle"
    static let shutDownEmulatorMenuItem = "shut-down-emulator-menu-item"
    static let deviceSurface = "device-surface"
    static let deviceBackButton = "device-back-button"
    static let deviceHomeButton = "device-home-button"
    static let deviceOverviewButton = "device-overview-button"
    static let deviceRotateLeftButton = "device-rotate-left-button"
    static let deviceRotateRightButton = "device-rotate-right-button"
    static let deviceTurnFailureNotice = "device-turn-failure-notice"
    static let deviceFoldFailureNotice = "device-fold-failure-notice"
    static let deviceReleaseFailureNotice = "device-release-failure-notice"
    static let deviceReleaseFailureRetryButton = "device-release-failure-retry-button"
    static let deviceReleaseFailureDismissButton = "device-release-failure-dismiss-button"
    static let devicePickerReservationEnded = "device-picker-reservation-ended"
    static let deviceFoldPostureButton = "device-fold-posture-button"
    static let deviceVolumeDownButton = "device-volume-down-button"
    static let deviceVolumeUpButton = "device-volume-up-button"
    static let devicePowerButton = "device-power-button"
    static let deviceMoreMenu = "device-more-menu"
    static let deviceChangeDeviceMenuItem = "device-change-device-menu-item"
    static let emulatorShutDownMenuItem = "emulator-shut-down-menu-item"
    static let emulatorShutDownConfirmButton = "emulator-shut-down-confirm-button"
    static let deviceChangeDeviceButton = "device-change-device-button"
    static let emulatorBootButton = "emulator-boot-button"
    static let deviceReconnectButton = "device-reconnect-button"
    static let deviceRetryButton = "device-retry-button"
    static let devicePickerPhysicalRow = "device-picker-physical-row"
    static let devicePickerRunningRow = "device-picker-running-row"
    static let devicePickerAvailableRow = "device-picker-available-row"
    /// Labelled with the simulator's UDID.
    static let devicePickerSimulatorRow = "device-picker-simulator-row"
    static let simulatorBootButton = "simulator-boot-button"
    static let devicePickerRetryButton = "device-picker-retry-button"
    static let devicePickerPairWifiButton = "device-picker-pair-wifi-button"
    static let wirelessPairingModePicker = "wireless-pairing-mode-picker"
    static let wirelessPairingQRCode = "wireless-pairing-qr-code"
    static let wirelessPairingAddressField = "wireless-pairing-address-field"
    static let wirelessPairingCodeField = "wireless-pairing-code-field"
    static let wirelessPairingPairButton = "wireless-pairing-pair-button"
    static let wirelessPairingConnectAddressField = "wireless-pairing-connect-address-field"
    static let wirelessPairingConnectButton = "wireless-pairing-connect-button"
    static let wirelessPairingRetryButton = "wireless-pairing-retry-button"
    static let wirelessPairingUseCodeButton = "wireless-pairing-use-code-button"
    static let wirelessPairingCancelButton = "wireless-pairing-cancel-button"
    static let wirelessPairingStatus = "wireless-pairing-status"
    static let wirelessPairingServiceRow = "wireless-pairing-service-row"
    static let wirelessPairingManualAddressButton = "wireless-pairing-manual-address-button"
    static let wirelessPairingBrowseStatus = "wireless-pairing-browse-status"
    static let deviceRotateButton = "device-rotate-button"
    static let deviceTimeLeft = "device-time-left"
    static let deviceExtendButton = "device-extend-button"
    static let deviceEndReservationButton = "device-end-reservation-button"
    static let deviceEndReservationConfirmButton = "device-end-reservation-confirm-button"
    static let deviceEndReservationMenuItem = "device-end-reservation-menu-item"
    static let deviceReserveAgainButton = "device-reserve-again-button"
    static let deviceAutoRotateMenuItem = "device-auto-rotate-menu-item"
    static let deviceStreamingMenuItem = "device-streaming-menu-item"
    static let deviceVideoQualityMenu = "device-video-quality-menu"
    static let deviceResumeStreamingButton = "device-resume-streaming-button"
    static let endReservationMenuItem = "end-reservation-menu-item"
    static let devicePickerRemoteRow = "device-picker-remote-row"
    static let devicePickerRecentMenu = "device-picker-recent-menu"
    static let devicePickerRecentRemoveItem = "device-picker-recent-remove-item"
    static let devicePickerRemoteSearch = "device-picker-remote-search"
    static let devicePickerRemoteProjectPicker = "device-picker-remote-project-picker"
    static let devicePickerRemoteSettingsButton = "device-picker-remote-settings-button"
    static let remoteDevicesInstallLink = "remote-devices-install-link"
    static let remoteDevicesSignInButton = "remote-devices-sign-in-button"
    static let remoteDevicesSignOutButton = "remote-devices-sign-out-button"
    static let remoteDevicesRefreshButton = "remote-devices-refresh-button"
    static let remoteDevicesProjectsRefreshButton = "remote-devices-projects-refresh-button"
    static let devicePickerRemoteRetryButton = "device-picker-remote-retry-button"
    static let remoteDevicesProjectPicker = "remote-devices-project-picker"

    // MARK: Composer

    static let composerField = "composer-field"
    static let composerSendButton = "composer-send-button"
    static let composerStopButton = "composer-stop-button"
    static let composerSteerButton = "composer-steer-button"
    static let composerMentionButton = "composer-mention-button"
    static let composerMentionMenu = "composer-mention-menu"
    /// One per row; `label` is the issue identifier, `#123`, or the path.
    static let composerMentionRow = "composer-mention-row"
    static let composerSlashMenu = "composer-slash-menu"
    /// One per row; `label` is the command with its prefix, `/cd`.
    static let composerSlashRow = "composer-slash-row"
    static let composerCommandModeExitButton = "composer-command-mode-exit-button"
    static let composerModelControl = "composer-model-control"
    static let composerProviderOption = "composer.provider.option"
    static let composerEffortControl = "composer-effort-control"
    static let composerPermissionModeControl = "composer-permission-mode-control"
    static let composerCollaborationModeControl = "composer-collaboration-mode-control"
    static let remoteControlToast = "remote-control-toast"

    // MARK: Statusline strip

    // The workspace segment keeps its `composer-` string, which external
    // drivers already query.
    static let composerWorkspacePicker = "composer-workspace-picker"
    static let composerSideQuestionError = "composer-side-question-error"
    static let composerAddDirectoryError = "composer-add-directory-error"
    static let composerChangeDirectoryError = "composer-change-directory-error"
    static let composerChangeDirectoryTrustQuestion = "composer-change-directory-trust-question"
    static let composerChangeDirectoryTrust = "composer-change-directory-trust"
    static let composerChangeDirectoryCancel = "composer-change-directory-cancel"
    static let composerChangeDirectoryOpenTerminal = "composer-change-directory-open-terminal"
    static let emptyStateAddFolderMenu = "empty-state-add-folder-menu"
    static let addFolderMenuRecentFolder = "add-folder-menu-recent-folder"
    static let addFolderMenuRecentProject = "add-folder-menu-recent-project"
    static let addFolderMenuChooseButton = "add-folder-menu-choose-button"
    static let emptyStateFolderChip = "empty-state-folder-chip"
    static let emptyStateFolderRemoveButton = "empty-state-folder-remove-button"
    static let statuslineFiveHourMeter = "statusline-five-hour-meter"
    static let statuslineSevenDayMeter = "statusline-seven-day-meter"
    static let statuslineContextMeter = "statusline-context-meter"
    static let statuslineUsageButton = "statusline-usage-button"
    static let statuslineCompactButton = "statusline-compact-button"
    static let statuslineUsagePopover = "statusline-usage-popover"
    static let statuslineFable = "statusline-fable"
    static let statuslineFablePopover = "statusline-fable-popover"
    static let statuslineCredit = "statusline-credit"
    static let statuslineCreditPopover = "statusline-credit-popover"
    static let statuslineUsageCredit = "statusline-usage-credit"
    static let statuslineCost = "statusline-cost"
    static let statuslineBranch = "statusline-branch"
    static let quotaAlertToggle = "quota-alert-toggle"
    static let quotaAlertCaption = "quota-alert-caption"

    // MARK: Chat start failure

    static let chatStartFailureRetry = "chat-start-failure-retry"
    static let chatTrustOpenTerminal = "chat-trust-open-terminal"
    static let chatTrustFolder = "chat-trust-folder"

    static let workspaceWorktreeMenu = "workspace-worktree-menu"
    static let workspaceSubfolderMenu = "workspace-subfolder-menu"
    static let workspaceFolderMenu = "workspace-folder-menu"
    static let workspaceResumeConversation = "workspace-resume-conversation"
    static let workspaceNewWorktreeItem = "workspace-new-worktree-item"
    static let workspaceWorktreeItem = "workspace-worktree-item"
    static let workspaceSubfolderItem = "workspace-subfolder-item"
    static let workspaceChooseFolderItem = "workspace-choose-folder-item"

    // MARK: Worktree removal dialog

    static let worktreeRemovalRemoveButton = "worktree-removal-remove-button"
    static let worktreeRemovalWithBranchButton = "worktree-removal-with-branch-button"
    static let worktreeRemovalTaskOnlyButton = "worktree-removal-task-only-button"
    static let worktreeRemovalCancelButton = "worktree-removal-cancel-button"
    static let worktreeRemovalMessage = "worktree-removal-message"

    // MARK: New worktree sheet

    static let worktreeBranchField = "worktree-branch-field"
    static let worktreeStripPrefixToggle = "worktree-strip-prefix-toggle"
    static let worktreeEditLocationButton = "worktree-edit-location-button"
    static let worktreeLocationField = "worktree-location-field"
    static let worktreeChooseLocationButton = "worktree-choose-location-button"
    static let worktreeCreateButton = "worktree-create-button"
    static let worktreeCancelButton = "worktree-cancel-button"

    // MARK: Plan overlay

    static let planApproveButton = "plan-approve-button"
    static let planRejectButton = "plan-reject-button"
    static let planFeedbackField = "plan-feedback-field"
    static let planMinimizeButton = "plan-minimize-button"
    static let planCloseButton = "plan-close-button"
    static let planExpandButton = "plan-expand-button"
    static let planTitleRow = "plan-title-row"
    static let planBackgroundDismiss = "plan-background-dismiss"
    static let planReviewButton = "plan-review-button"

    // MARK: AskUserQuestion

    static let questionOption = "question-option"
    static let questionFreeTextField = "question-free-text-field"
    static let interactiveToolSubmit = "interactive-tool-submit"

    // MARK: Permission request

    static let permissionDenialReasonField = "permission-denial-reason-field"
    static let elicitationAccept = "elicitation-accept"
    static let elicitationDecline = "elicitation-decline"
    static let elicitationCancel = "elicitation-cancel"
    static let elicitationOpenURL = "elicitation-open-url"
    static let elicitationField = "elicitation-field"
    static let elicitationIncludeField = "elicitation-include-field"
    static let elicitationOption = "elicitation-option"
    static let permissionAllowButton = "permission-allow-button"
    static let permissionDenyButton = "permission-deny-button"
    static let permissionDecisionButton = "permission-decision-button"
    static let permissionSuggestionButton = "permission-suggestion-button"
    static let refreshConversationMenuItem = "refresh-conversation-menu-item"
    static let refreshConversationConfirm = "refresh-conversation-confirm"
    static let refreshConversationCancel = "refresh-conversation-cancel"

    // MARK: Markdown

    static let mermaidExpandButton = "mermaid-expand-button"
    static let mermaidFullScreenClose = "mermaid-full-screen-close"
    /// A `<details>` section's disclosure, labeled with its summary. Value
    /// `expanded` or `collapsed`.
    static let markdownDetailsToggle = "markdown-details-toggle"
    /// An image or video, labeled with its alt text or the URL's last path
    /// component. Value `loading`, `loaded`, `failed` or `video`.
    static let markdownMedia = "markdown-media"
    static let markdownMediaOpenInBrowser = "markdown-media-open-in-browser"

    // MARK: Tool calls

    static let toolCallRow = "tool-call-row"
    static let thinkingRow = "thinking-row"
    static let injectedContentRow = "injected-content-row"
    static let toolCallArtifactLink = "tool-call-artifact-link"
    static let toolCallSubagentRow = "tool-call-subagent-row"
    static let sentFileImage = "sent-file-image"
    static let sentFileCard = "sent-file-card"
    static let sentFileReveal = "sent-file-reveal"
    static let sentFileOpenItem = "sent-file-open-menu-item"
    static let sentFileRevealItem = "sent-file-reveal-menu-item"
    static let sentFileCopyPathItem = "sent-file-copy-path-menu-item"
    static let fileLinkOpenItem = "file-link-open-menu-item"
    static let fileLinkRevealItem = "file-link-reveal-menu-item"
    static let fileLinkCopyItem = "file-link-copy-menu-item"
    static let markdownMediaOpenItem = "markdown-media-open-menu-item"
    static let markdownMediaRevealItem = "markdown-media-reveal-menu-item"

    // MARK: Subagents

    static let subagentRow = "subagent-row"
    /// A running subagent's activity line, under the row whose id it extends.
    static func subagentActivityLine(ofRow rowID: String) -> String { "\(rowID)-activity" }
    static let subagentMarkDone = "subagent-mark-done"
    static let subagentMarkInterrupted = "subagent-mark-interrupted"
    static let subagentClearOverride = "subagent-clear-override"
    static let subagentTranscriptClose = "subagent-transcript-close"

    // MARK: Background task output

    static let backgroundTaskOutput = "background-task-output"
    static let backgroundTaskOutputText = "background-task-output-text"
    static let backgroundTaskOutputClose = "background-task-output-close"
    static let backgroundTaskOutputOpenInTerminal = "background-task-output-open-in-terminal"

    // MARK: Workflow runs

    static let workflowRunToggle = "workflow-run-toggle"
    static let workflowAgentRow = "workflow-agent-row"

    // MARK: Sidebar

    static let sidebarResizeHandle = "sidebar-resize-handle"

    // MARK: Info pane

    static let infoPane = "info-pane"
    static let infoPaneCollapseButton = "info-pane-collapse-button"
    static let infoPanePill = "info-pane-pill"
    static let infoPaneFloatingDismiss = "info-pane-floating-dismiss"
    static let infoPaneResizeHandle = "info-pane-resize-handle"
    static let infoPaneSubagentsToggle = "info-pane-subagents-toggle"
    static let infoPaneCompletedToggle = "info-pane-completed-toggle"
    static let infoPaneWorkflowsToggle = "info-pane-workflows-toggle"
    static let infoPaneBackgroundTasksToggle = "info-pane-background-tasks-toggle"
    static let infoPaneBackgroundTask = "info-pane-background-task"
    static let infoPaneBackgroundTaskCounts = "info-pane-background-task-counts"
    static let infoPaneCollapsedBackgroundTaskCounts = "info-pane-collapsed-background-task-counts"
    static let infoPaneSubagentChildren = "info-pane-subagent-children"
    static let infoPaneNestedTaskGlyphs = "info-pane-nested-task-glyphs"
    static let infoPaneSessionsToggle = "info-pane-sessions-toggle"
    static let infoPaneChildSessionRow = "info-pane-child-session-row"
    static let infoPaneParentSessionRow = "info-pane-parent-session-row"
    static let infoPaneParentSessionToggle = "info-pane-parent-session-toggle"
    static let infoPaneProgressToggle = "info-pane-progress-toggle"
    static let infoPaneProgressStep = "info-pane-progress-step"
    static let composerProgressToggle = "composer-progress-toggle"
    static let composerProgressStep = "composer-progress-step"
    static let infoPanePlanRow = "info-pane-plan-row"
    static let infoPaneSideChatRow = "info-pane-side-chat-row"
    static let infoPaneRemoteControlMenu = "info-pane-remote-control-menu"
    static let infoPaneRemoteControlChildrenItem = "info-pane-remote-control-children-item"
    static let infoPanePullRequestRow = "info-pane-pull-request-row"
    static let infoPanePullRequestChecksToggle = "info-pane-pull-request-checks-toggle"
    static let infoPanePullRequestCheck = "info-pane-pull-request-check"
    static let infoPaneLinkedPullRequestRow = "info-pane-linked-pull-request-row"
    static let infoPaneLinkedPullRequestsToggle = "info-pane-linked-pull-requests-toggle"
    static let infoPaneLinkedPullRequestsCount = "info-pane-linked-pull-requests-count"
    static let infoPaneLinkedPullRequestsMentionedToggle = "info-pane-linked-pull-requests-mentioned-toggle"
    static let infoPaneLinkedPullRequestsPinnedToggle = "info-pane-linked-pull-requests-pinned-toggle"
    static let infoPaneLinkedPullRequestsEditedToggle = "info-pane-linked-pull-requests-edited-toggle"
    static let infoPaneLinkedPullRequestRowMenu = "info-pane-linked-pull-request-row-menu"
    static let infoPaneLinkedPullRequestPinButton = "info-pane-linked-pull-request-pin-button"
    static let infoPaneLinkedPullRequestUnpinButton = "info-pane-linked-pull-request-unpin-button"
    static let infoPaneLinkedPullRequestOpenInPlumeButton = "info-pane-linked-pull-request-open-in-plume-button"
    static let infoPaneLinkedPullRequestAlwaysOpenInButton = "info-pane-linked-pull-request-always-open-in-button"
    static let prShowOverviewCommand = "pr-show-overview-command"
    static let prShowFilesCommand = "pr-show-files-command"
    static let prRefreshFailureStrip = "pr-refresh-failure-strip"
    static let infoPaneLinkedPullRequestOpenButton = "info-pane-linked-pull-request-open-button"
    static let infoPaneLinkedPullRequestCopyButton = "info-pane-linked-pull-request-copy-button"
    static let infoPaneLinkedPullRequestPinAnotherButton = "info-pane-linked-pull-request-pin-another-button"
    static let infoPaneLinkedPullRequestAddButton = "info-pane-linked-pull-request-add-button"
    static let infoPaneLinkedPullRequestPinField = "info-pane-linked-pull-request-pin-field"
    static let infoPaneLinkedPullRequestPinSubmit = "info-pane-linked-pull-request-pin-submit"
    static let infoPaneLinearToggle = "info-pane-linear-toggle"
    static let infoPaneLinearCount = "info-pane-linear-count"
    static let infoPaneLinearCapToggle = "info-pane-linear-cap-toggle"
    static let infoPaneLinearMentionedToggle = "info-pane-linear-mentioned-toggle"
    static let infoPaneLinearPinnedToggle = "info-pane-linear-pinned-toggle"
    static let infoPaneLinearStartedToggle = "info-pane-linear-started-toggle"
    static let infoPaneLinearCreatedToggle = "info-pane-linear-created-toggle"
    static let infoPaneLinearIssueRow = "info-pane-linear-issue-row"
    static let infoPaneLinearCopyButton = "info-pane-linear-copy-button"
    static let infoPaneLinearCopyLinkButton = "info-pane-linear-copy-link-button"
    static let infoPaneLinearAlwaysOpenInButton = "info-pane-linear-always-open-in-button"
    static let infoPaneLinearMoveToMentionedButton = "info-pane-linear-move-to-mentioned-button"
    static let infoPaneLinearOpenButton = "info-pane-linear-open-button"
    static let infoPaneLinearLinkToConversationButton = "info-pane-linear-link-to-conversation-button"
    static let infoPaneLinearUnlinkButton = "info-pane-linear-unlink-button"
    static let infoPaneLinearRowMenu = "info-pane-linear-row-menu"
    static let infoPaneLinearAddButton = "info-pane-linear-add-button"
    static let infoPaneLinearLinkField = "info-pane-linear-link-field"
    static let infoPaneLinearLinkButton = "info-pane-linear-link-button"
    static let infoPaneLinksToggle = "info-pane-links-toggle"
    static let infoPaneLinksCount = "info-pane-links-count"
    static let infoPaneLinksRequestChip = "info-pane-links-request-chip"
    static let infoPaneLinksIndentLine = "info-pane-links-indent-line"
    static let infoPaneLinksIssueChip = "info-pane-links-issue-chip"
    static let infoPaneLinksStackLine = "info-pane-links-stack-line"
    static let infoPaneLinksOtherToggle = "info-pane-links-other-toggle"
    static let infoPaneLinksCapToggle = "info-pane-links-cap-toggle"
    static let infoPaneLinksMentionedToggle = "info-pane-links-mentioned-toggle"
    static let infoPaneLinksAddButton = "info-pane-links-add-button"
    static let infoPaneLinksField = "info-pane-links-field"
    static let infoPaneLinksSubmit = "info-pane-links-submit"
    static let infoPaneArtifactsToggle = "info-pane-artifacts-toggle"
    static let infoPaneArtifactRow = "info-pane-artifact-row"
    static let infoPaneStackToggle = "info-pane-stack-toggle"
    static let infoPaneStackRow = "info-pane-stack-row"
    static let infoPaneStackRowMenu = "info-pane-stack-row-menu"
    static let infoPaneStackFoldRow = "info-pane-stack-fold-row"
    static let infoPaneStackTrunkRow = "info-pane-stack-trunk-row"
    static let infoPaneFoldersToggle = "info-pane-folders-toggle"
    static let infoPaneFoldersAddMenu = "info-pane-folders-add-menu"
    static let infoPaneToolsToggle = "info-pane-tools-toggle"
    static let infoPaneToolRow = "info-pane-tool-row"
    static let infoPaneFolderRow = "info-pane-folder-row"
    static let infoPaneFolderRevealButton = "info-pane-folder-reveal-button"
    static let infoPaneFolderCopyButton = "info-pane-folder-copy-button"
    static let infoPaneFolderRemoveButton = "info-pane-folder-remove-button"
    static let infoPaneFolderKeepButton = "info-pane-folder-keep-button"
    static let infoPaneFoldersRestartNowButton = "info-pane-folders-restart-now-button"

    // MARK: Side questions (/btw)

    static let sideQuestionsClose = "side-questions-close"
    static let sideQuestionChip = "side-question-chip"
    static let sideQuestionCancel = "side-question-cancel"
    static let sideQuestionChipDismiss = "side-question-chip-dismiss"
    static let messageRollbackButton = "message-rollback-button"
    static let messageForkButton = "message-fork-button"
    static let rewindFailureToast = "rewind-failure-toast"
    static let chatErrorBanner = "chat-error-banner"
    static let restartRefusalToast = "restart-refusal-toast"
    static let messageForkMarker = "message-fork-marker"
    /// A child session's reply that reached its parent, labelled with the message id.
    static let messageSentToParentTag = "message-sent-to-parent-tag"
    static let chatForkFailureCloseTab = "chat-fork-failure-close-tab"
    /// The disclosure under a slash command, labelled with its piece id.
    static let slashCommandPrompt = "slash-command-prompt"
    /// The "Continue" bubble Plume sends after a usage limit or an early
    /// stop, labelled with its piece id. `value` is `collapsed` or `expanded`; invoking toggles it.
    static let limitContinueBubble = "limit-continue-bubble"

    // MARK: Turn recovery banner

    /// The banner after a usage limit, a classifier abort or an early stop.
    /// `value` is `usage-limit resets=<epoch seconds>` (`resets=unknown`
    /// without a reset time), `classifier-abort`, or `stopped-early
    /// cause=<cause>`, plus ` auto-continue=<epoch seconds>` while a continue
    /// is scheduled.
    static let turnRecoveryBanner = "turn-recovery-banner"
    static let turnRecoveryResume = "turn-recovery-resume"
    static let turnRecoveryContinueNow = "turn-recovery-continue-now"
    static let turnRecoveryCancel = "turn-recovery-cancel"
    static let turnRecoveryUseReset = "turn-recovery-use-reset"
    static let turnRecoverySwitchToManual = "turn-recovery-switch-to-manual"
    static let turnRecoveryDismiss = "turn-recovery-dismiss"
    /// The "Blocked by auto mode" tag on a tool call the classifier refused,
    /// labelled with the tool use id.
    static let toolCallAutoModeBlocked = "tool-call-auto-mode-blocked"
    static let agentMessageShowMore = "agent-message-show-more"
    static let agentMessageHide = "agent-message-hide"
    /// A long user message's fold toggle, labelled with the message id.
    static let userMessageShowMore = "user-message-show-more"
    static let userMessageHide = "user-message-hide"
    /// An image in a long user message, labelled with its place among them.
    static let userMessageImage = "user-message-image"
    /// The count of images a folded message has no room for. Opens it.
    static let userMessageMoreImages = "user-message-more-images"
    /// A turn's row, labelled with its turn key: the id of the message that
    /// opened it, which the user sent or, after the agent paused, any other
    /// user-role input such as a task notification. A finished turn's
    /// `value` reads `collapsed: Worked for 1m 34s` or `expanded: …`; a live
    /// one's reads `collapsed, live: <activity>`, with ` | latest: <activity>`
    /// while the paced label catches up. A one-line turn summary adds
    /// `, summary: <text>`. Invoking toggles it.
    /// A "Moved to" notice from `/cd`; `value` is its title, which names the path.
    static let chatDirectoryMove = "chat-directory-move"
    /// Any other transcript notice; `value` is its title.
    static let chatNotice = "chat-notice"
    static let chatTurnToggle = "chat-turn-toggle"
    /// A run of a turn's work between its text, labelled with its piece id.
    /// Its `value` reads as `chatTurnToggle`'s does.
    static let chatTurnGroup = "chat-turn-group"
    /// A collapsed turn's or group's bulleted summary, labelled with its
    /// turn key or group id.
    /// `value` is the bullets, one per line.
    static let chatTurnSummary = "chat-turn-summary"
    /// Always registered; `value` reads `shown` or `hidden`.
    static let chatJumpToBottomButton = "chat-jump-to-bottom-button"
    /// The find bar's field; `value` is the query and `setValue` types one.
    static let chatFindField = "chat-find-field"
    /// `value` reads `3 of 17`, `No results`, or empty with no query or
    /// while the query's search is still running.
    static let chatFindCount = "chat-find-count"
    static let chatFindPreviousButton = "chat-find-previous-button"
    static let chatFindNextButton = "chat-find-next-button"
    static let chatFindCloseButton = "chat-find-close-button"
    /// Debug only. `value` names the current match: `2 of 5: <piece id> 10..<14`, or `none`.
    static let chatFindCurrent = "chat-find-current"
    /// Twins of Edit ▸ Find's items, registered by the focused pane's chat.
    static let chatFindOpenInvoke = "chat-find-open-invoke"
    static let chatFindNextInvoke = "chat-find-next-invoke"
    static let chatFindPreviousInvoke = "chat-find-previous-invoke"
    /// The other agent's row beside a message between agents, labelled
    /// with its title. `value` is its status once it is found, or the
    /// relation ("To subagent") when it can't be; invoking it opens the
    /// subagent or selects the session.
    static let agentMessageRecipientRow = "agent-message-recipient-row"
    static let agentMessageSenderRow = "agent-message-sender-row"

    // MARK: Minimap

    static let chatMinimap = "chat-minimap"
    static let settingsMinimapTuningReset = "settings-minimap-tuning-reset"
    static let settingsMinimapTuningToggle = "settings-minimap-tuning-toggle"
    /// Followed by a tuning slider's key, as in `settings-minimap-tuning-snap`.
    static let settingsMinimapTuningSliderPrefix = "settings-minimap-tuning-"

    // MARK: Queued messages

    /// The user's own message waiting its turn, labelled with its text.
    static let queuedMessage = "queued-message"
    static let queuedMessageSendNowButton = "queued-message-send-now-button"
    static let queuedMessageEditButton = "queued-message-edit-button"
    static let queuedMessageRemoveButton = "queued-message-remove-button"
    static let deliveringMessage = "delivering-message"
    /// Another agent's message, or a quota alert, waiting in Plume, labelled
    /// with its text. Its value is `queued`, `held` or `held for plan`.
    static let waitingAgentMessage = "waiting-agent-message"
    /// The part of the chips' viewport that isn't faded. Its value names the
    /// edges that are.
    static let waitingMessagesFade = "waiting-messages-fade"
    /// A sent message the transcript does not carry yet, labelled with its
    /// row's message id.
    static let optimisticMessage = "optimistic-message"

    // MARK: Review

    static let newReviewTabCommand = "new-review-tab-command"
    static let nextModelCommand = "next-model-command"
    static let nextProviderCommand = "next-provider-command"
    static let toggleReviewPaneCommand = "toggle-review-pane-command"
    static let reviewTab = "review-tab"
    static let reviewFileList = "review-file-list"
    static let reviewFileRow = "review-file-row"
    static let reviewRefreshButton = "review-refresh-button"
    static let reviewDiffBody = "review-diff-body"
    static let reviewLoadAnywayButton = "review-load-anyway-button"
    static let reviewDetailPane = "review-detail-pane"
    static let reviewChangedOnlyToggle = "review-changed-only-toggle"
    static let reviewTreeRow = "review-tree-row"
    static let reviewBasePicker = "review-base-picker"
    static let reviewCommentCount = "review-comment-count"
    static let reviewCommentSendButton = "review-comment-send-button"
    static let reviewCommentCancelButton = "review-comment-cancel-button"
    static let reviewCommentDeleteButton = "review-comment-delete-button"
    static let reviewCommentField = "review-comment-field"
    static let reviewDiffGutter = "review-diff-gutter"
    static let reviewFileHeader = "review-file-header"
    static let reviewFileListToggle = "review-file-list-toggle"
    static let reviewLabOffPlaceholder = "review-lab-off-placeholder"
    static let reviewCommentEditButton = "review-comment-edit-button"
    static let reviewCommentDiscardButton = "review-comment-discard-button"
    static let reviewCommentSaveButton = "review-comment-save-button"
    static let reviewLayoutSwitch = "review-layout-switch"
    static let reviewExpander = "review-expander"
    static let reviewExpandUp = "review-expand-up"
    static let reviewExpandDown = "review-expand-down"
    static let reviewExpandAll = "review-expand-all"
    static let reviewCopyPathButton = "review-copy-path-button"
    static let reviewThread = "review-thread"
    /// A changed image, labelled with its path; `value` gives each side's
    /// pixel size or why it has none.
    static let reviewImageDiff = "review-image-diff"

    // MARK: Pull request review

    static let prTabTitle = "pr-tab-title"
    static let prModeSwitch = "pr-mode-switch"
    static let prRefreshButton = "pr-refresh-button"
    static let prMoreMenu = "pr-more-menu"
    static let prOpenOnGitHub = "pr-open-on-github"
    static let prAlwaysOpenIn = "pr-always-open-in"
    static let prFakePush = "pr-fake-push"
    static let prFakeIncomingComment = "pr-fake-incoming-comment"
    static let prFakeIncomingReview = "pr-fake-incoming-review"
    static let prFakeFailNextWrite = "pr-fake-fail-next-write"
    static let prRetryButton = "pr-retry-button"
    static let prOverview = "pr-overview"
    static let prDescription = "pr-description"
    static let prTimelineItem = "pr-timeline-item"
    static let prTimelineTruncated = "pr-timeline-truncated"
    static let prReviewCard = "pr-review-card"
    static let prThread = "pr-thread"
    static let prThreadToggle = "pr-thread-toggle"
    static let prThreadOpen = "pr-thread-open"
    static let prThreadReplyField = "pr-thread-reply-field"
    static let prThreadReplySend = "pr-thread-reply-send"
    static let prThreadResolve = "pr-thread-resolve"
    static let prCommentField = "pr-comment-field"
    static let prCommentSend = "pr-comment-send"
    static let prLabelsEdit = "pr-labels-edit"
    static let prLabelRow = "pr-label-row"
    static let prLabelSearch = "pr-label-search"
    static let prLabelPill = "pr-label-pill"
    static let prLabelsApply = "pr-labels-apply"
    static let prReviewersEdit = "pr-reviewers-edit"
    static let prAssigneesEdit = "pr-assignees-edit"
    static let prPersonSearch = "pr-person-search"
    static let prPersonRow = "pr-person-row"
    static let prReviewerRow = "pr-reviewer-row"
    static let prAssigneeRow = "pr-assignee-row"
    static let prPickerError = "pr-picker-error"
    static let prPeopleApply = "pr-people-apply"
    static let prMergeButton = "pr-merge-button"
    static let prMergeMethod = "pr-merge-method"
    static let prMergeConfirm = "pr-merge-confirm"
    static let prMergeCancel = "pr-merge-cancel"
    static let prCloseButton = "pr-close-button"
    static let prReopenButton = "pr-reopen-button"
    static let prChecksSummary = "pr-checks-summary"
    static let prCheckRow = "pr-check-row"
    static let prErrorBanner = "pr-error-banner"
    static let prErrorDismiss = "pr-error-dismiss"
    static let prCopyBranch = "pr-copy-branch"
    static let prShowFiles = "pr-show-files"
    static let prFiles = "pr-files"
    static let prFilesState = "pr-files-state"
    static let prFilesSummary = "pr-files-summary"
    static let prFilesRetry = "pr-files-retry"
    static let prFilesOpenOnGitHub = "pr-files-open-on-github"
    static let prHideResolvedToggle = "pr-hide-resolved-toggle"
    static let prNewCommitsReload = "pr-new-commits-reload"
    static let prSubmitReviewButton = "pr-submit-review-button"
    static let prReviewForm = "pr-review-form"
    static let prReviewSummaryField = "pr-review-summary-field"
    static let prReviewEvent = "pr-review-event"
    static let prReviewSubmitConfirm = "pr-review-submit-confirm"
    static let prReviewError = "pr-review-error"
    static let prStaleDrafts = "pr-stale-drafts"
    static let prStaleDraftsReveal = "pr-stale-drafts-reveal"
    static let prStaleDraft = "pr-stale-draft"
    static let prStaleDraftDelete = "pr-stale-draft-delete"
    static let prStaleDraftCopy = "pr-stale-draft-copy"
    static let prStaleDraftPost = "pr-stale-draft-post"
    static let prStaleDraftError = "pr-stale-draft-error"
    static let prNewCommitsError = "pr-new-commits-error"
    static let openPRCommand = "open-pr-command"
    static let openPRField = "open-pr-field"
    static let openPRConfirm = "open-pr-confirm"

    // MARK: Composer attachments

    static let composerAttachmentRemoveButton = "composer-attachment-remove-button"

    // MARK: Conversation search

    /// The sidebar's search field; `value` is the query and `setValue` types one.
    static let sidebarSearchField = "sidebar-search-field"
    /// What the results area says instead of, or above, results: `value`
    /// reads `indexing 12 of 300` or `no results`.
    static let sidebarSearchStatus = "sidebar-search-status"
    /// A task's header in the results, labelled with its title; `value` is
    /// `live` or `archived`.
    static let sidebarSearchGroupHeader = "sidebar-search-group-header"
    /// A hit, labelled `<task title>: <snippet>`; `value` is the message id,
    /// then `; selected`. Invoking opens it.
    static let sidebarSearchResultRow = "sidebar-search-result-row"
    /// A task's "N more" row, labelled with the task's title.
    static let sidebarSearchMoreRow = "sidebar-search-more-row"
    /// Twin of Edit ▸ Find ▸ Search All Conversations….
    static let searchConversationsInvoke = "search-conversations-invoke"

    // MARK: Resume session sheet

    static let resumeSessionSearchField = "resume-session-search-field"
    static let resumeSessionRow = "resume-session-row"
    static let resumeSessionEmptyState = "resume-session-empty-state"
    static let resumeSessionRetryButton = "resume-session-retry-button"
    static let resumeSessionCancelButton = "resume-session-cancel-button"
}
