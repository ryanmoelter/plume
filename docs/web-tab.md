# Web tabs

A web tab (`TabKind.web`) shows one web page in a `WKWebView`, mainly a claude.ai artifact beside the chat that made it. A slim bar over the page holds Back, Forward, Reload (Stop while loading), an editable address field and Open in Browser. A thin line under the bar fills while the page loads.

## Opening one

- **An artifact link.** A claude.ai artifact URL (`ReferenceTarget.artifact`) clicked from a reference chip, a plain chat link, the artifact button on a tool call or an info-pane artifact row follows Settings ▸ General ▸ Links ▸ "Open artifact links" (`AppSettings.artifactLinkOpening`): Beside the chat (the default) or In your browser. Holding ⌘ picks the other one. Every one of those routes goes through `ChatLinkOpener.open`, which asks `ArtifactLinkOpening.opensInWebTab` and then `WebTabOpening`, the per-window registry each `TaskDetailView` joins. Each passes the chat tab the link was clicked in (`chatLinkTabID` in the environment, which `chatLinkHandling(directory:tabID:)` sets), so the web tab opens opposite that chat even when it isn't the focused pane. With no task window to take it, or a surface on screen, the link opens in the browser. Every other web link opens in the browser as before.
- **The + menu's "Web Tab" and File ▸ New Web Tab** open a blank tab in that pane, with the address field focused.
- **`plume open <URL>`** opens an http(s) URL beside the calling tab (`docs/cli.md`).

A click on an artifact link ends in `TaskStore.openWebTab`. When a web tab in the task already shows the same page, it selects that tab. A tab matches on its saved URL and also on the URL it was last told to load (`WebTabPage.openedURL`, in memory only), so a tab that has moved on from its artifact, to sign in say, is still found. Two artifact URLs are the same page when they name the same artifact id, however they are spelled; other URLs match ignoring host case and an empty path. Otherwise the new tab goes in the pane opposite the chat the link came from, or opposite the focused pane when no chat is known, splitting right when the task has one pane, the way a device tab does (`deviceTabPlacement`). A user's click then selects it and focuses its pane. An agent's request (`plume open` without `--select`) leaves focus where it was.

## Where state lives

SwiftData holds only `TaskTab.webURL`, the page's last main-frame URL, and the page's title in `TaskTab.title`. Each is written only when it changes. The URL is saved when a navigation commits, and also when the page changes its URL without one (a single-page app's `pushState`), but never while a navigation is still provisional (`WebAddress.savedURL`). A URL the user types is therefore not saved until it commits, so a failed address never replaces the page the tab shows. Only an `http` or `https` URL is saved; any other keeps the last saved one, since `about:blank` names no page, a `blob:` URL dies with its page and a `data:` URL can be megabytes long. A sign-in page is never saved either: `/login` and `/sso-callback` on claude.ai, and the identity providers `auth.workos.com`, `api.workos.com`, `sso.claude.com` and `accounts.google.com`. A signed-out artifact redirects to `/login?returnTo=…`, and saving that would restore the login page after a relaunch. A same-document load (a fragment) reports no navigation, so the tab treats the load as settled once the view stops loading. The address field follows the page's URL except while the user is typing in it.

Everything else lives in `WebTabStore.shared`, one `WebTabPage` per tab ID. A page owns its `WKWebView`, created once and handed back on every mount, the way `MarkdownDocumentStore` keeps an editor. The tab unmounts while hidden, and a task switch keeps the page, its history and its scroll position. A page mirrors the view's URL, title, back and forward state, loading and progress through KVO, writing each observable only when it changes. `TaskStore.forgetTab` closes the page.

A page is created the first time its tab is shown, and it loads `webURL` then. A tab restored at launch loads nothing until the user shows it.

A web view can be in only one window. When the same tab shows in two windows, the newest mount takes it, and the other shows "Open in another window" with Show Here. A mount draws the web view while no mount holds it, so a fresh mount never flashes the placeholder. A focus claim made before the web view is in a window waits for it to arrive (`WebTabWebView.viewDidMoveToWindow`), unless the pane loses focus or the tab hides first.

## Sign-in

Every web tab shares one persistent `WKWebsiteDataStore(forIdentifier:)` with a fixed UUID, so signing in to claude.ai once signs in every tab, and the session survives a relaunch, for about four weeks. A Debug build has its own store, since WebKit keys it by bundle ID.

- **Passkeys don't work in a `WKWebView`.** Sign in with Google's "Try another way" and a password instead.
- The user agent ends in `Version/26.0 Safari/605.1.15` (`applicationNameForUserAgent`). Without it, Google refuses to sign in inside an embedded view.
- Plume never imports cookies from Safari or any other browser.

## Navigation policy

A page must never launch an app, open a browser window or write a file without the user's gesture. WebKit reports a script's `a.click()` on a link as `.linkActivated`, exactly like a real click, so `navigationType` proves nothing. The gesture signal is instead the web view's own input: `WebTabWebView` records every mouse-down, middle-click and key-down it receives as a gesture, and an action counts as the user's only within 1 second of one (`WebUserGesture`). A mouse-up keeps its click's gesture alive, since click handlers run on it, but never makes a new one, so a click is one gesture. No script can make the web view receive an `NSEvent`. A new window or a download spends the gesture, so one click starts at most one.

- Main-frame navigation stays in the tab. SSO runs entirely in the main frame (claude.ai → the identity provider → Google → back), so it needs nothing more.
- A link that asks for a new window (`target=_blank`) opens in the default browser on the user's gesture, and the tab stays where it is. Without one it is dropped. `javaScriptCanOpenWindowsAutomatically` is off, and measured in WebKit on macOS 27, WebKit then never asks for a window from `window.open` on load or on a timer, from a script's `click()` on a `target=_blank` link on load, or from `window.open` 2 seconds after a click. It asks only within a click.
- `http`, `https`, `about`, `blob` and `data` load in the tab. `file:` is always cancelled. Any other scheme (`mailto:`, `zoommtg:`) is cancelled in the tab, and the tab always asks first, click or not, the way Safari does: a quiet bar under the address bar says "This page wants to open “<app>”." with Ignore and Open. Open hands the URL to the system. When no app handles the scheme, the tab cancels it silently. A request belongs to its page, so the next committed navigation dismisses it, and a page asking again replaces it.
- A failed load shows a quiet message over the page with Try Again, never an alert. A cancelled navigation is not a failure, and neither is media playing in the main frame (WebKit error 204).
- When the page's web content process crashes, the tab reloads it once. A second crash within 10 seconds shows the failure message instead, and Try Again starts over.
- The context menu leaves out every item that opens a new window or downloads (Open Link in New Window, Download Linked File, Download Image, Open Image in New Window and their media and frame versions), found by their `WKMenuItemIdentifier…` identifiers. The pick comes too long after the right-click to count as a gesture, so they would do nothing.
- A file input opens an `NSOpenPanel`, and `alert`, `confirm` and `prompt` open an `NSAlert`, each as a sheet on the tab's window, naming the frame's host. A tab with no window, or one that isn't on screen, answers at once: no files, `false`, or no text. Closing the tab ends any sheet it shows.
- Debug builds set `isInspectable`, so Safari's Web Inspector can attach.

## Downloads

- A main-frame response the tab can't show, or one served with `Content-Disposition: attachment`, downloads (`WebAddress.responsePolicy`), and so does a link with a `download` attribute, including an artifact's `blob:` and `data:` downloads. Downloads run in the web view, so they carry its cookies. A frame of the page can't download an unshowable response.
- A download downloads straight away only when the user started it. A `download` link needs a gesture when WebKit asks about it. A response needs the navigation to have begun with one, which the tab records when WebKit asks about the navigation's action, keyed by its `WKNavigation` on macOS 27 so a redirect keeps the answer (`WebNavigationGestures`); before macOS 27 the latest main-frame action's answer stands. A response that downloads spends the gesture its navigation began with, so a click handler that navigates to several files downloads the first and asks about the rest. Otherwise the bar says "This page wants to download “<name>”." with Ignore and Download. The tab holds WebKit's policy decision until the user answers, so Download downloads the original request, with its body and its `blob:` URL intact. Stop, or a failure of the navigation the request holds, ignores the request and clears the bar.
- WebKit marks a finished download with `com.apple.quarantine` itself. If a file arrives without it, the tab adds it, naming Plume as the agent and the download's and page's web URLs (`WebDownloads.quarantine`).
- A download goes to `~/Downloads` under the name the page suggests, numbered `name 2.ext` when a file or another running download already has that name (`WebDownloads.destination`). A name longer than 255 UTF-8 bytes, the file system's limit, loses the end of its base name, on a character boundary, so the name with its number and extension fits.
- When it ends, the bar shows "Downloaded <name>" with Show in Finder, or "Download failed", for 5 seconds. There is no alert.

## Driving it from an agent

- The control server's `web.open` and `web.state` (`docs/control-server.md`).
- Every control is labelled with its tab ID, since two panes can each show a web tab: `web-back-button`, `web-forward-button`, `web-reload-button` (`value` `reload` or `stop`), `web-address-field` (`value` is the URL; `setValue` types an address and navigates), `web-open-in-browser-button`, `web-progress`, `web-view` (`value` is the URL), `web-load-error` with `web-try-again-button`, `web-show-here-button`, and the download notice `web-download-notice` (`value` is the file's name, or `failed`) with `web-download-show-in-finder-button`. The request bar is `web-request-bar` (`value` `openApp` or `download`) with `web-request-allow-button` (Open or Download) and `web-request-ignore-button`. `web.state` reports the tab's last download as `lastDownload`, and a request waiting on the user as `pendingRequest`. The + menu registers `new-web-tab-menu-item`, the File menu `new-web-tab-command`, and Settings the `artifact-link-opening-picker`.
- `plume open <URL>` from a tab.
