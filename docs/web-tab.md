# Web tabs

A web tab (`TabKind.web`) shows one web page in a `WKWebView`, mainly a claude.ai artifact beside the chat that made it. A slim bar over the page holds Back, Forward, Reload (Stop while loading), an editable address field and Open in Browser. A thin line under the bar fills while the page loads.

## Opening one

- **An artifact link.** A claude.ai artifact URL (`ReferenceTarget.artifact`) clicked from a reference chip, a plain chat link, the artifact button on a tool call or an info-pane artifact row follows Settings ▸ General ▸ Links ▸ "Open artifact links" (`AppSettings.artifactLinkOpening`): Beside the chat (the default) or In your browser. Holding ⌘ picks the other one. Every one of those routes goes through `ChatLinkOpener.open`, which asks `ArtifactLinkOpening.opensInWebTab` and then `WebTabOpening`, the per-window registry each `TaskDetailView` joins. Each passes the chat tab the link was clicked in (`chatLinkTabID` in the environment, which `chatLinkHandling(directory:tabID:)` sets), so the web tab opens opposite that chat even when it isn't the focused pane. With no task window to take it, or a surface on screen, the link opens in the browser. Every other web link opens in the browser as before.
- **The + menu's "Web Tab" and File ▸ New Web Tab** open a blank tab in that pane, with the address field focused.
- **`plume open <URL>`** opens an http(s) URL beside the calling tab (`docs/cli.md`).

A click on an artifact link ends in `TaskStore.openWebTab`. When a web tab in the task already shows the same page, it selects that tab. Two artifact URLs are the same page when they name the same artifact id, however they are spelled; other URLs match ignoring host case and an empty path. Otherwise the new tab goes in the pane opposite the chat the link came from, or opposite the focused pane when no chat is known, splitting right when the task has one pane, the way a device tab does (`deviceTabPlacement`). A user's click then selects it and focuses its pane. An agent's request (`plume open` without `--select`) leaves focus where it was.

## Where state lives

SwiftData holds only `TaskTab.webURL`, the page's last main-frame URL, and the page's title in `TaskTab.title`. Each is written only when it changes. The URL is saved when a navigation commits, and also when the page changes its URL without one (a single-page app's `pushState`), but never while a navigation is still provisional (`WebAddress.savedURL`). A URL the user types is therefore not saved until it commits, so a failed address never replaces the page the tab shows. Only an `http` or `https` URL is saved; any other keeps the last saved one, since `about:blank` names no page, a `blob:` URL dies with its page and a `data:` URL can be megabytes long. The address field follows the page's URL except while the user is typing in it.

Everything else lives in `WebTabStore.shared`, one `WebTabPage` per tab ID. A page owns its `WKWebView`, created once and handed back on every mount, the way `MarkdownDocumentStore` keeps an editor. The tab unmounts while hidden, and a task switch keeps the page, its history and its scroll position. A page mirrors the view's URL, title, back and forward state, loading and progress through KVO, writing each observable only when it changes. `TaskStore.forgetTab` closes the page.

A page is created the first time its tab is shown, and it loads `webURL` then. A tab restored at launch loads nothing until the user shows it.

A web view can be in only one window. When the same tab shows in two windows, the newest mount takes it, and the other shows "Open in another window" with Show Here.

## Sign-in

Every web tab shares one persistent `WKWebsiteDataStore(forIdentifier:)` with a fixed UUID, so signing in to claude.ai once signs in every tab, and the session survives a relaunch, for about four weeks. A Debug build has its own store, since WebKit keys it by bundle ID.

- **Passkeys don't work in a `WKWebView`.** Sign in with Google's "Try another way" and a password instead.
- The user agent ends in `Version/26.0 Safari/605.1.15` (`applicationNameForUserAgent`). Without it, Google refuses to sign in inside an embedded view.
- Plume never imports cookies from Safari or any other browser.

## Navigation policy

- Main-frame navigation stays in the tab. SSO runs entirely in the main frame (claude.ai → the identity provider → Google → back), so it needs nothing more.
- A link that asks for a new window (`target=_blank`) opens in the default browser, and the tab stays where it is. `javaScriptCanOpenWindowsAutomatically` is off, so WebKit passes on a script's `window.open` only during a click, and Plume opens at most one such window a second, so a page can't flood the browser.
- `http`, `https`, `about`, `blob` and `data` load in the tab. Any other scheme (`mailto:`, an app's own) goes to the system and is cancelled in the tab. A subframe can hand one off only from a click.
- A failed load shows a quiet message over the page with Try Again, never an alert. A cancelled navigation is not a failure, and neither is media playing in the main frame (WebKit error 204).
- When the page's web content process crashes, the tab reloads it once. A second crash within 10 seconds shows the failure message instead, and Try Again starts over.
- Debug builds set `isInspectable`, so Safari's Web Inspector can attach.

## Downloads

- A main-frame response the tab can't show, or one served with `Content-Disposition: attachment`, downloads (`WebAddress.responsePolicy`), and so does a link with a `download` attribute, including an artifact's `blob:` and `data:` downloads. Downloads run in the web view, so they carry its cookies. A frame of the page can't download an unshowable response, and it can start a `download` link only from a click.
- A download goes to `~/Downloads` under the name the page suggests, numbered `name 2.ext` when a file or another running download already has that name (`WebDownloads.destination`).
- When it ends, the bar shows "Downloaded <name>" with Show in Finder, or "Download failed", for 5 seconds. There is no alert.

## Driving it from an agent

- The control server's `web.open` and `web.state` (`docs/control-server.md`).
- Every control is labelled with its tab ID, since two panes can each show a web tab: `web-back-button`, `web-forward-button`, `web-reload-button` (`value` `reload` or `stop`), `web-address-field` (`value` is the URL; `setValue` types an address and navigates), `web-open-in-browser-button`, `web-progress`, `web-view` (`value` is the URL), `web-load-error` with `web-try-again-button`, `web-show-here-button`, and the download notice `web-download-notice` (`value` is the file's name, or `failed`) with `web-download-show-in-finder-button`. `web.state` reports the tab's last download as `lastDownload`. The + menu registers `new-web-tab-menu-item`, the File menu `new-web-tab-command`, and Settings the `artifact-link-opening-picker`.
- `plume open <URL>` from a tab.
