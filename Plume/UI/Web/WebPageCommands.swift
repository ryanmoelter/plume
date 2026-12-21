import SwiftUI

/// What a web tab's bar and menu commands can do right now.
nonisolated struct WebNavigationState: Equatable {
    var hasPage: Bool
    var isLoading: Bool
    var hasError: Bool
    /// A download request holds WebKit's decision on a navigation, which
    /// keeps the view loading while nothing loads.
    var isWaitingOnRequest: Bool
    var canGoBack: Bool
    var canGoForward: Bool

    var showsLoading: Bool { isLoading && !isWaitingOnRequest }
    var canStop: Bool { showsLoading }
    var canReload: Bool { hasPage || hasError }
}

/// The Tab menu's web commands, published only by the focused pane's web tab.
struct WebPageCommands {
    let state: WebNavigationState
    let openLocation: () -> Void
    let reload: () -> Void
    let stop: () -> Void
    let goBack: () -> Void
    let goForward: () -> Void
}

extension FocusedValues {
    @Entry var webPageCommands: WebPageCommands?
}
