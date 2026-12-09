# The chat list

`Plume/UI/Chat/List/` holds Plume's own `NSScrollView`-based chat list. It owns layout itself, in AppKit, and every visible row is measured for real before it is placed — there is no estimator, and nothing here guesses a row's height from its neighbors.

An earlier version rendered messages in a SwiftUI `LazyVStack` instead, and hung under momentum scrolling because `LazyVStack` estimates unrealized rows from realized ones. **"History: the LazyVStack hang"** below is that investigation, kept because the findings are why this list is shaped the way it is. The `LazyVStack` engine itself is gone; nothing in the app reads a `ChatListEngine` or a per-engine setting any more.

`ChatMessageList` still builds the pieces; this document is what happens once it hands them to the list. Read it before touching `Plume/UI/Chat/List/`.

**A rebuild costs the messages that changed, not the transcript.** `ChatMessageList` rebuilds on every transcript update and every 100 ms batch of a streamed reply. `ChatPieceCache` keeps each message's finished pieces, keyed by `ChatPieceSplitter.MessageSplitKey`: the message, its live status, its hidden tool calls, its expanded agent messages, its turn and the blocks a collapsed turn hides, the spacing kind the message above ended on, whether that message ran a slash command, and the dimensions. A message is reused only if its key is equal and every chip title its links resolved to is unchanged. Titles are checked again only when the reference revision or the conversation's artifact titles change, because a later Artifact call can retitle an earlier message's chip. A new link base re-splits everything. Each message also keeps the parse of every markdown source it drew, so a re-split for a new width parses nothing again. The outline reuses each piece's weight while its content is unchanged. What remains proportional to the transcript is cheap per message: building and comparing each key, collecting the artifact titles, and the union of reference targets. `ChatPieceCacheIncrementalTests` and `ChatPieceCacheCorpusTests` compare each build against a fresh cache.

## The shape

- **`ChatLayoutModel`** (`ChatLayoutModel.swift`) is the pure layout brain: item order, per-item heights (a target and an eased display value), prefix-sum offsets, which items fall in the realized window, the slack that pins a sent prompt to the top, and the arithmetic for keeping the reader's place. No AppKit, no SwiftUI, no `ChatPiece`. A measured height stops here and never flows back into `ChatPieceSplitter` or `ChatPieceEstimate`.
- **`ChatListController`** (`ChatListController.swift`) owns the `NSScrollView`, the document view, the model, the realized hosts, and the host pool. `layoutPass()` is the only place that reads scroll geometry, resolves an offset, and writes it back; see below.
- **Hosts** are `NSHostingView<AnyView>` instances, one per realized piece, holding a `ChatListItemRoot` that wraps `ChatPieceView`.
- **`ChatListAnimator`** (`ChatListAnimator.swift`) is one `CADisplayLink` behind every height ease, arrival grow-in, composer-room ease, and programmatic scroll. One clock rather than one animation per row, so the controller applies every in-flight value in a single layout pass per frame. A 60 Hz `Timer` stands in whenever the link goes quiet for 100 ms: a display that has gone to sleep stops vsync but not the stream, and an ease that never ends leaves rows clipped mid-growth. (The overnight harness runs found this: with the display off, no ease ever finished.)
- **`ChatListView`** (`ChatListView.swift`) is the `NSViewRepresentable` bridge. It diffs `ChatListInputs` and forwards callbacks (`onOpenSubagent`, `onVisiblePieceIDs`, `onDetachedChange`) unconditionally, since a value comparison can't see a changed closure capture.

`ChatListCommands` (`ChatListController.swift`) is the handle `ChatMessageList` calls into: `jump(to:)`, `scrollToBottom(animated:)`, and `pin(pieceID:)`, each forwarding to the matching controller method. `ChatMessageList` holds one in `@State` before the representable's `makeCoordinator()` has ever run, and `makeNSView` sets `commands.controller` to the real controller once it exists.

`ChatListInputs` (top of `ChatListController.swift`) is the one value the SwiftUI side hands down each render: the pieces, the tab id, the leading inset that keeps the first message clear of the side pane (the same whether the pane is pinned or collapsed, so pinning never moves rows vertically), the side reserve the pinned side pane takes off the trailing edge (rows lay out in the width left, which re-measures them like any width change, and an additive animation on the document's layer slides them in from their old column), whether motion is on, the trailing inset the composer covers, the chat font size, when the current turn started, the `arrivals` set that marks which pieces should grow in, and the `handoffs` that say which pieces take over from an optimistic row (see Sent messages). It is `Equatable`, and `ChatListView.updateNSView` only calls `controller.update(_:)` when it actually changed, so an unrelated SwiftUI re-render costs nothing on the AppKit side.

`update(_:)` diffs the old and new inputs field by field. A change to `pieces` or `tabID`, or the leading inset appearing or going to zero, rebuilds the item list (`rebuildItems`, which also frees hosts for anything removed); a change to `trailingInset` eases the composer room; turning `animate` off snaps every in-flight ease to its target instead of leaving it stranded mid-flight; a change to `chatFontSize` or `workStartedAt` marks every realized host stale so its root gets rebuilt with the new environment. `ChatListDocumentView.layout()`, AppKit's own layout hook, is what actually calls `layoutPass()`. `update(_:)` and everything else only ever request one, through `documentView.needsLayout = true`.

## The layout pass and the single-offset-writer rule

`ChatListController.layoutPass()` is the only place the scroll offset is written. Everything else, inputs changing, a measurement arriving, an animation ticking, the clip view resizing, sets `documentView.needsLayout = true` and waits for the next pass.

Each pass resolves one **offset policy**, in this order (`resolvedOffset()`):

1. **A programmatic scroll in flight** (`easedOffset` non-nil): the animator is driving toward a target (`.bottom` or `.item(id)`), re-resolved every tick so a jump can retarget as rows below it measure.
2. **Following the bottom** (`isFollowing`): the offset is `model.maxOffset` minus `followDistance`, the gap the reader last settled at inside `ChatScrollAnchor.bottomTolerance`, so growth keeps that gap rather than snapping it shut. A landed scroll to the bottom resets the gap to zero.
3. **Preserving the reader's anchor** (`readerAnchor`): the id and distance captured the last time the reader scrolled, so a height change above them moves nothing they can see.
4. Otherwise, the scroll view's own current offset. Nothing wants to move it.

The pass writes the offset **only when the policy's answer changed** (`desired != lastResolvedOffset`, or a scroll is actively easing). This is deliberate. The scroll view's own rubber-banding past either end is real, user-driven motion that a policy which hasn't changed its answer should never fight. Re-asserting the same offset on every pass would fight that elastic bounce and make it feel dead.

## How scroll events are attributed

`clipBoundsChanged` fires on every bounds change, both the ones the controller causes and the ones a trackpad or scrollbar cause. Two guards separate them:

- `isOwnScroll` is true only for the duration of a `clip.scroll(to:)` call the controller itself makes, so its own writes never look like reader input.
- `isLayingOut` guards against reentrancy from inside `layoutPass()` itself.

Past those, a bounds change whose size still matches the model's `viewportHeight`/`measurementWidth` is a scroll; one whose size doesn't is a resize, which is geometry, not intent, and just triggers a fresh pass to re-resolve the existing policy. A bounds change that leaves the offset where the last pass placed it (`lastPlacedOffset`) moved nothing, and also just triggers a pass. AppKit posts one when SwiftUI moves the list into a window, after the content under the offset may have grown; read as a scroll, it unfollowed a chat that had just mounted, a fixed distance above the bottom. Anything left, a wheel, a momentum tail, a keyboard page, is the reader's: it cancels any in-flight programmatic scroll and pin, recomputes `isFollowing` and `readerAnchor` from the new offset, and updates `isDetached`. It also stamps `lastResolvedOffset` immediately, so the very next layout pass doesn't see a changed policy answer and yank the view back.

## Paging with Page Up and Page Down

The composer's text view and `ChatListDocumentView` both answer `scrollPageUp:` and `scrollPageDown:` by calling `ChatListController.scrollPage(up:)`, through `ChatListCommands.page(up:)`, which `ChatTabView` holds and hands to the composer as `onPageScroll`. A page is a scroll to `ChatListScrollTarget.offset`, so it goes through `layoutPass` like every other move. Landing at `maxOffset` follows the bottom again; anywhere else anchors on the topmost visible piece. `pageUp:` and `pageDown:` (Option-Page, caret movement) are left to the text view.

## The realized window

`realizeWindow(around:)` asks the model for `realizedRange(offset:)`: everything whose slot falls within the viewport plus **overscan** of half a viewport on each side, capped at `maxRealized` (120) hosts by trimming alternately from whichever end is farther from the offset. It realizes anything in that window without a host, but frees only what has left a window three times as wide. The hysteresis matters: a sustained fast scroll otherwise builds and tears down every host at the window's edge once per frame, which was the difference between 63% and 39% main-thread CPU under the synthetic wheel harness.

A pass realizes around the offset it started at, then again around the offset it resolved if the two windows differ. The second call matters when the document moves the offset, such as a long agent message collapsing: without it the rows at the new offset stayed blank, because the `needsLayout` request made from inside the pass did not bring another one. Realizing measures rows, which can move the offset again — a chat that has just mounted resolves the bottom on estimates, then measures the rows there — so the pass re-resolves and writes the offset after each realization, up to three times.

Both numbers come from measuring the real cost. Creating and measuring one host for a real piece is about 1.3 ms, and laying out 150 of them costs about 50 ms more on top of that. Half a viewport of overscan each side is enough headroom that a normal scroll never outruns realization; the 120-host cap exists so a pathological case, a huge viewport, or many tiny pieces, can't make a single pass do unbounded work.

A list with no rows realized yet, the permission dock aside, realizes its first pass around the offset its policy resolves rather than the scroll view's. The scroll view still sits at the top, and realizing there would build and measure a viewport of rows the reader never sees. This halves the rows measured on a task switch into a long chat. It also means a test can compare two mounts only by the rows on screen, not by offset: where a row sits in the document depends on which rows above it have measured.

## Measurement

A piece is measured twice, on purpose.

- **Synchronously at realization.** `realize(id:item:)` sets the host's `rootView` and reads `view.fittingSize.height` in the same call. This is correct because `sizingOptions = .intrinsicContentSize` makes `fittingSize` synchronous and accurate right after a `rootView` replacement, and after a width change too, which is what `remeasure(id:item:host:)` relies on. `sizingOptions = []` would return zero instead.
- **Asynchronously afterward, on any natural-height change.** `ContainerHeight` (`ChatListItemState.swift`) wraps the row in `.fixedSize(vertical: true)` plus `.onGeometryChange`, reporting back through `onNaturalHeight` to `ChatListController.report(id:height:width:generation:)`. `onGeometryChange` fires synchronously inside AppKit's `layoutSubtreeIfNeeded`, even for a host that starts at zero size, because the hosting view's root fixes its own width from the frame it's given.

Every report is stamped with the **generation** the row was realized at and the **width** it was measured against (`setTargetHeight` rejects a report whose generation or width no longer matches). A row freed and later re-realized bumps its generation, so a measurement that arrives late for the old incarnation is silently dropped instead of corrupting a different piece's height. Reports queue in `pendingMeasurements` and are applied at the top of the next `layoutPass()`, never inline. Measurement never re-enters layout.

**A row lays out at the list's width, capped at `Dimensions.bleedRowWidth`.** Every row's content sits in a bleed column clamped to `bleedWidth` plus its edge band, so a wider row only centers that column and its height cannot change. The controller therefore gives each host the capped width and centers it in the column the side reserve leaves (`rowWidth(in:)`, `placeHosts(column:)`). Past the cap, a resize moves rows without laying them out or measuring them again. A row that ever draws past its bleed column breaks this rule, and would be clipped at the host's edge.

**During a live resize, only the rows on screen lay out at a new width.** Each host records the width it was measured at (`Host.width`), and `remeasureStaleHosts(offset:)` re-measures the stale ones on screen at each step. The rest keep their old frame, height and width until `viewDidEndLiveResize`, so a drag pays for the visible rows rather than the whole realized window. Their stale heights only move rows off screen, because the follow and reader-anchor policies place the visible rows from the rows at and below the anchor. A stale row that scrolls into view, or whose content changes, is measured at once.

Intrinsic sizing never fights an explicit frame the controller sets afterward. A host given, say, a 20 pt frame keeps it through layout rather than snapping back to its natural size, which is what lets `layoutPass()` assign every host's `NSRect` from the model's resolved geometry without a second pass fighting it back.

**Why the height lives inside SwiftUI, not on the host's AppKit frame.** A SwiftUI root taller than the frame it's drawn into is *centered* inside that frame, not top-pinned, no matter what alignment the root itself asks for. So easing a row's height by resizing the `NSHostingView`'s own frame during the ease would center the content inside a frame that doesn't yet match its natural size: a visible jump once the ease catches up. `ChatListItemState.containerHeight` avoids that. It's read *inside* the SwiftUI tree, at the same point in `ChatPieceView`'s modifier chain where `AnimatedHeight` sits for the lazy engine, through `HeightSource` in `ChatPieceView.swift`. The wash sizes to the animated `containerHeight`, and the host's own AppKit frame only ever gets set to the model's already-resolved `displayHeight` once a pass has computed it. It never drives the animation itself.

## Pooling and state reset

Hosts are pooled. `dequeueHost()` pops a spare `NSHostingView` before creating one, and `free(_:force:)` returns a freed host to the pool (capped at 40) rather than destroying it. A pooled host's `rootView` is reset to `AnyView(EmptyView())` and its `alphaValue` to 1 before it goes back — a departing working indicator frees its host faded to zero, and a reused host still at zero draws nothing yet takes clicks and selection. The root is dropped rather than kept, because a pooled root that came back for the same id would keep its `@State`, and it holds its own view graph. A host whose subtree holds first-responder focus is kept in place instead of freed unless `force` is set (item deleted outright), so an editing text field isn't yanked out from under the reader when it scrolls out of the realized window.

`ChatListItemRoot` carries `.id(id)` on the SwiftUI root, so replacing `rootView` for the *same* id keeps `@State` (a height ease, say); a different id resets it.

## The environment a fresh root needs

A fresh `NSHostingView` root starts with none of the ambient SwiftUI environment a view mounted inside `ChatMessageList` would normally inherit. `ChatListItemRoot` (bottom of `ChatListController.swift`) puts back everything a row reads: `plumeTheme(bodySize:)`, `\.chatFontSize`, `\.chatRevealModel`, and `\.workStartedAt`. **Any new environment key a chat row starts reading has to be added here too**, or the row silently renders with SwiftUI's default for that key instead of failing loudly.

## Messages between agents

A message from another agent, or one this agent sends with `SendMessage` or Plume's `send_message`, renders as a bubble of markdown pieces plus one `agentPeer` piece for the other agent. The row's place shows where the other agent sits (`AgentPeerLink.sitsAbove`). The parent's row sits above the bubble and a child's or a subagent's below it, whichever way the message travels. Any other agent, such as a Desktop peer, has its row above a message received and below one sent. A Plume session that is neither parent nor child draws as a child, because only its tab can tell, and a piece's place can't depend on that. The connector's head points where the message goes, at the row for one sent and at the bubble for one received. A run of sends to one recipient, with nothing rendered between them, shares one row, before the first send for the parent and after the last for anyone else (`<message>/<first block>/recipient`). The run never crosses messages, because a message's pieces may depend only on its own `MessageSplitKey`. The piece stores only the other agent's id, so its key stays put as that agent's status changes; `AgentPeerRow` looks it up when it draws, through `chatSubagentOpener` and `chatSessionDirectory`. Where nothing resolves it, as inside a subagent's own transcript, the row still names the agent but opens nothing. A failed send stays a plain tool row. The row lines up with the bubble's column rather than the prose column, so its connector meets the bubble's edge at any width. Wash segments run per stretch of one wash, so a bubble inside a reply joins up on its own.

A note from another session that rode in front of the user's message is one of the user message's blocks, ahead of the user's text. It draws as it would in a wake turn: its bubble and row, or a `.other` note's one line, all outside the user's bubble (`MessageContext.isNote`). The user's text below it opens its bubble with a message's gap rather than the gap between blocks of one bubble, and it is the only prose the message copies.

## Collapsing an agent message

A long message from another agent, or to one, collapses to its first few pieces, about three lines (`AgentMessageCollapse.lineLimit`), with the last one faded (and clipped, when one block alone runs past the budget) and a "Show more" row below. Expanded, it shows every piece and the same row reads "Hide message". `ChatPieceSplitter` builds both states from the same pieces with the same ids, and the row keeps one id (`<message>/<block>/toggle`) in both, so a toggle only adds or removes rows between the faded piece and the row:

- **Expanding** inserts pieces, which grow in through the ordinary arrival path.
- **Collapsing** removes them. Realized ones leave as departures, the same fade-and-collapse a working indicator gets, keyed after the nearest piece that stays and kept in their original order. An unrealized one simply goes.
- **The reader is held on the row that changes least.** `ChatListCommands.hold(pieceID:overridingFollow:)` sets the reader anchor on a visible piece: the faded piece when expanding, so the new text opens below it even for a reader following the bottom, and the toggle row when collapsing, so closing a long message from its foot slides its title down into view instead of leaving the reader below it. A collapse leaves a reader who is following the bottom following it.
- **An anchor on a removed piece moves up** to the nearest piece that stays, at the same place on screen (`keepReaderAnchor`). Otherwise it would resolve against an id the model no longer has, and the list would jump to the top.

## Collapsing a finished turn

A turn is everything between one message the user sent and the next. Once it is finished, it opens with a "Worked for 1m 34s" row (`ChatTurnToggleRow`), and collapsed it shows only that row and what the reader still needs. `ChatTurnCollapse` (`ChatTurnCollapse.swift`) is the pure model: `plan(for:status:policy:)` groups the messages into turns and decides, per message, which blocks a collapsed turn hides.

- **What the user sent.** `ChatMessage.isSentByUser`: a user-role row with the user's prose, an image, a slash or `!` command, or an interruption marker. `InjectedContent.isSentByUser` draws the line, and the minimap's bookmarks use the same rule. Everything else the transcript records under the user's role (a skill's body, a background task reporting back, a system note, a compaction summary, another agent's message) is part of the turn it lands in. So a skill loading mid-turn does not end the turn, and a notification arriving after the reply does not collapse a turn the reader is reading. If the notification wakes the agent, its work joins that turn, which is live again until it finishes.

- **What stays.** The final reply (the last assistant message's closing run of text and images), every notice, every question or plan, which was the user's turn to answer, and every user-role line in the turn. Those draw as one-line markers, and some are the output of a local slash command or a `!` command, which the user ran to read. Everything else in the turn hides: thinking, tool calls, subagents, messages to other agents, and the text between calls. A turn with no closing text, such as one interrupted mid-call, keeps no reply. A message the user sent is never part of a turn's work, so a mid-turn message or an interruption marker splits the turn there. A turn that would hide nothing gets no row. The duration runs from the message that opened the turn to the last assistant or notice message in it.
- **When it is finished.** Nothing will write to it again: none of its messages is live, and while the task works or waits on the user, the last turn is still being written unless a message the user sent follows it. An optimistic row counts, so a prompt sent at idle finishes the turn before it at once, and a message sent into a running turn splits it there, as its transcript copy will. Status alone decides, never when the work started: answering a permission prompt restarts the tab's working clock without starting a turn. The live turn never collapses and has no row. The working indicator attaches to the newest message even if a reader's override hides every block of it.
- **When it collapses.** A finished turn starts collapsed once a later user message follows it, an optimistic row included, so it folds as the next prompt is sent. Collapsing the turn the reader is reading the moment it finishes would pull its reply up under them; folding it on send happens while the send-to-top pin is already scrolling the reader to the new prompt, and the departing rows sit above the pin, which slack keeps in place. The newest turn therefore stays open, with its row, until the next message. `AppSettings.collapsesFinishedTurns` (Settings ▸ Visuals ▸ Chat) turns this default off; every finished turn then starts expanded, and its row still folds it.
- **The row is a piece; the work is pieces after it.** The row's id is `<turn>/turn`, where the turn key is the id of the user message that opened it, and it sits before the turn's first message. Expanded, the turn's pieces follow it unchanged, with their usual ids. Collapsed, the splitter skips every message the turn hides whole, without splitting or parsing it, and splits a partly hidden one with the hidden block indices in its `MessageSplitKey`, so the reply's piece ids are the same in both states. A collapsed turn costs one row.
- **Motion.** Every piece of a turn's work carries `turnKey`. Expanding inserts pieces after the row, which grow in through the ordinary arrival path; collapsing removes them, and realized ones leave as departures while the row stays. A click holds the reader on the row in both directions (`hold(pieceID:overridingFollow: true)`), so the row stays under the pointer. Folding changes a finished message's reveal length without new text, so `ChatMessageList` settles every finished turn's messages (`Plan.finishedMessageIDs`) rather than revealing the difference.
- **State.** The reader's choices are overrides on top of the default, held per tab in memory by `ChatTurnExpansion.forTab` and never persisted, so a turn opened before a task switch is still open after it. `ChatPageList` passes no plan, so a page over the chat shows every turn whole.
- **Revealing a hidden piece.** `ChatTurnCollapse.turnKey(containing:in:)` maps a message id to its turn. `ChatListCommands.reveal(pieceID:turnKey:)` expands that turn and jumps to the piece once a rebuild brings it (`ChatListController.scrollWhenPresent`). A reader scroll before then drops the jump. Nothing calls it yet; it is there for search.

## Returning to a chat

A hidden chat tab is unmounted, so a return builds a fresh controller. `ChatReadingPositions` keeps each tab's `ChatReadingPosition` in memory, keyed by tab id and never persisted: `.bottom` for a reader following the bottom, or `.anchor(id:distance:)`, the reader anchor, for one scrolled up. `tearDown()` saves it, and so does `update(_:)` when the tab id changes on a live controller. The next controller for that tab holds it in `pendingRestore` until its pieces arrive, since `ChatMessageList` builds them after the list exists, then restores it as the follow state or the reader anchor. An anchor on a piece that is gone falls back to the bottom. Any scroll command or reader scroll before the pieces arrive drops the pending position.

## Pages over the chat

The plan panel and the subagent transcript overlay draw in this same list, through `ChatPageList` (`ChatPageList.swift`). It builds pieces from `ChatMessage`s with its own `ChatPieceCache` and hands them to `ChatListView` with no tab id, so a page gets the transcript's selection but no permission dock, no streaming reveal, and no saved reading position. A plan becomes one assistant message (`PlanDocument`), so it splits like a reply. `ChatListView.initialPosition` says where a page opens: a plan at `.top`, a subagent at `.bottom` like the main chat. A tab's list ignores it and reopens where the reader left it.

Reference chips on a page are wanted under the page's own owner id, not the tab's, because `ReferenceChipStore.want` replaces an owner's whole set.

## Send-to-top and slack

`pin(pieceID:)` is how a just-sent prompt gets pushed to the top of the viewport with room below it for the reply. `ChatListCommands.pin(pieceID:)` is called from `ChatMessageList.pinSentPrompt`. It sets the model's anchor to that piece and scrolls to `.bottom` animated.

The room below the anchor is **slack**, computed in `ChatLayoutModel.recomputeSlack()`:

```
slack = max(0, V - (C - A) - B)
```

where `C` is the content height, `A` is the anchor's own top offset less its pin inset, `V` is the viewport height, and `B` is the trailing inset (the room the floating composer covers). `C - A` is everything at or below the anchor. Subtracting that and `B` from the viewport height leaves however much of the viewport isn't yet filled below the pinned prompt: the blank space the reply grows into instead of the pinned prompt itself moving. The pin inset, passed as `setAnchor(_:inset:)`'s `inset` (`ChatListController.pinTopInset`, scaled to the chat's font size rather than measured), is what keeps a line or two of the previous message visible above the pin instead of the anchor landing flush with the viewport's top edge. It is set only alongside the anchor, never on its own, so a later `setAnchor` with no inset cannot inherit a stale one.

Slack follows the formula until it first reaches zero, then **latches at zero** until the next `setAnchor`. Below the fill line the formula rules in both directions, so a streaming block that re-wraps a line taller for one frame and then back takes nothing away from the pinned prompt; an earlier one-way cap bled slack on every such transient, which read as the list jittering and as the message above the prompt creeping into view. Once the reply has filled the viewport the reader is following the bottom, and a disclosure collapsing or the window growing keeps them there rather than snapping the prompt back to the top.

While the prompt and the pieces below it are still measuring for the first time, `notePinMeasurement` keeps calling `setAnchor(pendingPin, inset: pinTopInset)` again on every measurement at or past the anchor. This is the **calibration** window, and it clears the latch each time, so an estimate that overstated the reply cannot lock it in. `land(_:)`, called when the scroll to bottom finishes, sets `pendingPin = nil` and ends calibration for good.

Sending always jumps: `pin(pieceID:)` unconditionally scrolls, regardless of where the reader currently is.

## Sent messages

A message the user sent shows as a row before the transcript carries it. The first message of a conversation is `OptimisticFirstMessage`, held per tab in `PendingFirstMessageStore` because it has to outlive a launch that never starts. Every later one is an `OptimisticSentMessage` in its session's `sentMessages`, recorded at the moment the line leaves for the CLI: a turn starting, Codex's `turn/start` or `turn/steer`, or a Claude Code `requesting` that takes in a message sent into the running turn. A message waiting in Plume's queue shows as a queued chip instead, and a mid-turn Claude Code message keeps its delivering chip until that `requesting`, because until then it can be withdrawn. The chip and the row change over in the same session mutation, so the message is never on screen twice or not at all. Only a turn carrying what the user wrote gets a row; a host message alone renders as an event once the transcript has it.

`OptimisticChatReconciler.messages` appends the rows the transcript does not carry yet, after it. `OptimisticSentMessage.unsettled` decides which, and each transcript row settles at most one message. Rows the transport named go first: Claude Code writes a turn's prompt under the uuid Plume sent it with, a mid-turn message as an attachment whose `source_uuid` (`ChatMessage.sentID`) names it, and a Codex row's id starts with its turn id. A slash command may write no row under its uuid, so the rest settle by text, but only against user rows that were not in the transcript when the message was sent (`earlierRowIDs`). That is what keeps a second "yes" from settling on the first one's row. A Codex steer never settles against its turn's first user row, which is the prompt that started the turn. `ChatTabView`'s `OptimisticFirstMessageTracking` prunes settled messages when the transcript changes. A message whose turn has ended and that the transcript still does not carry is retired: Claude Code's session gives the transcript `sentSettleGrace` after the turn's `result` to be read, and a Codex session waits for the turn's items after `turn/completed`. Its line is then on disk in a form the match misses, or not at all, as for some slash commands, and left in place it would sit at the bottom and finish every later turn. A rewind clears them, and so does the process exiting, for any reason: with no process left, nothing can confirm the message was delivered. Putting one back in the queue would risk sending it twice, since the line may be on disk in a form a text match misses. A restarted session starts with none.

Every optimistic row's id starts with `OptimisticRow.idPrefix`. When a rebuild drops an optimistic row and adds a row the user sent, `ChatListMotion.handoffs` pairs their pieces: first by the uuid the row was sent under (the optimistic row's `sentID`, matched against the new row's id or `sentID`), then by text, and never with a row the user did not send. Pieces pair by position, and a new piece past the old row's last grows in as an arrival. The list treats each pair as one row changing hands: the new piece does not grow in, starts at the old one's height, and takes over the send-to-top pin and the reader anchor. Without this, the swap would read as a removal plus an arrival, and the pin's slack would drop to zero for a frame.

## Leading and trailing items

A non-zero leading inset is one spacer item ahead of every piece, so the room it takes scrolls away with the conversation. The one trailing item is the permission dock, which sits after the last message and above the composer, because it needs a click.

## Wheel events over a row's own scroll view

A code block's horizontal scroller is an `NSScrollView` of its own, and AppKit gives it every wheel event over it, vertical ones included, so scrolling the list from over a code block stalled. `ChatListController.routeWheel` is a local `NSEvent` monitor: for a wheel event over one of this list's rows whose nearest scroll view has no vertical room, a vertical gesture is sent to the list's scroll view and swallowed before the row sees it. The axis is decided once, when the gesture begins, and held through its momentum. A row scroller that can scroll vertically, such as a disclosed tool result, is left alone.

## Code blocks draw whole

A code block is never split — `ChatPieceSplitter` gives it one piece however long it is — and `CodeSegmentView` draws it at full height with no scroll ceiling of its own; the list's own scroll view is the only scroll. `ChatPieceEstimate` guesses a code block's initial height from its full line count for the same reason. The disclosed-body ceiling (`ChatPieceMetrics.maxDisclosedHeight`) still bounds a tool call's input and result, a thinking block, and an injected line — that one is a reading choice, not a layout one, and applies regardless of how tall the surrounding list can go.

## The streaming reveal

A streamed reply lays out everything received the moment it arrives. `ChatRevealModel` (`ChatReveal.swift`) keeps one `MessageReveal` per message: a character index on a spring toward the newest character. `WordReveal`, a `TextRenderer`, fades each word in over a fixed time from when that index reaches it. The reveal only decides opacity at draw time, so it never re-parses or re-wraps text.

- **The list holds back pieces the reveal has not reached.** `ChatMessageList.showRevealedPieces()` hands the list only reached pieces, so a piece takes room when its first word starts fading. It then arrives through the ordinary grow-in.
- **Each `Text` observes only its own span.** `MessageReveal.span(across:_:)` gives each stretch of the message an observable phase: hidden, partial or shown. A frame re-renders only the `Text`s whose phase it changes, plus the one or two mid-fade that read the per-frame position. Observing a shared coarse position instead re-rendered every `Text` in the reply each time it moved, which grew to hundreds of body runs a second on a long reply.
- **The reveal draws at 60 fps.** A new renderer value makes SwiftUI re-size the `Text`, so every reveal frame costs a small layout. At the display's 120 Hz it cost about 7 more points of main-thread CPU while streaming, with no visible gain.

`RevealTuning` holds the spring and fade constants. A debug build exposes them in Settings; a release build always uses `RevealTuning.Values.defaults`.

## Selection

Prose selection spans rows, so the list owns it, not the rows (`Plume/UI/Chat/Selection/`). SwiftUI's `.textSelection(.enabled)` makes each `Text` its own field. A selection there stops at a row's edge and is lost when the row is freed. It also draws without consulting a `TextRenderer`. Markdown pieces, from prompts and replies alike, therefore use the list's selection. Tool calls, thinking and notices keep SwiftUI's, and a drag through them skips them.

- **The selection is a model, not a view.** `ChatSelectionStore` holds anchor and focus as `ChatTextPosition`s: a piece id and a UTF-16 offset into that piece's `ChatSelectableText`. Freeing a row loses nothing, and copy serializes from the pieces, so unrealized rows copy too. When the pieces change, `ChatSelection.clamped` keeps both ends on surviving text. A piece that splits into segments, as a streaming list does, carries its ends into them.
- **Each piece observes only its own share.** The store is not observable. It hands each realized piece an `@Observable` `PieceSelection`, created in `makeRoot` and never in a `body`, so a drag re-renders only the pieces whose range it changes.
- **`ChatSelectionRenderer` draws it.** `RevealFade` attaches this `TextRenderer` to every selectable `Text`. It fills the selected glyphs' band on each line, paints inline chips (`InlineChips`: code spans and reference chips) over that, and then draws the reveal, or plain lines. Markdown outside the transcript is SwiftUI-selectable and so draws without a renderer; `InlineMarkdownText` gives its code a flat background instead.
- **Hit-testing reads recorded layouts.** `ChatSelectionRecorder` stores each `Text`'s `Text.Layout` and row-space frame in `ChatTextLayoutRegistry` from preference and geometry callbacks, never from `body` or a draw. `CharacterIndex` restarts at each paragraph, so offsets go through `WordReveal.lineStarts`. A caret takes the nearest glyph boundary. A word lookup takes the glyph under the pointer, because the boundary after a word's last letter is already outside the word.
- **The document view sets the cursor itself.** Its tracking area runs `ChatListController.updatePointer` on every move, on cursor updates and after a scroll: the I-beam over selectable text, the pointing hand over a link in it, the arrow over gaps and a markdown row away from its text. A row that keeps SwiftUI's own selection sets its own cursor; leaving text for one sets the arrow once (`ChatPointerCursor`). SwiftUI's `.pointerStyle(.horizontalText)` on the `Text` was tried and reverted: it lagged behind a move between rows, sometimes far enough to show the I-beam over the tab bar.
- **A local event monitor tracks the mouse** (`ChatSelectionTracker`), because a drag crosses rows that come and go:
  - A plain click passes through, so links open and the composer keeps the keyboard.
  - A drag past 3 pt, a double or triple click, or a shift-click takes the events.
  - The document view takes first responder on mouse-down, before any tracking starts (PLUME-106).
  - When the selection is dismissed, focus goes back to the nearest composer below the transcript.
  - A swallowed click is handed to `PaneClickProbe.observe`, or a split's pane focus would stay on the other pane.
- **Copy writes markdown and RTF.** `ChatSelectionSerializer` rebuilds markdown for partial pieces from inline intents and block kind. A selection inside one styled region (a code span, emphasis, a link's text) or one table cell copies its text without the markers or table (`enclosedPlainText`). A prompt copied with a reply becomes a blockquote. RTF carries font traits and links but no colors. Copy as Plain Text is in the context menu.

## Reference chips

A link to a Linear issue, a GitHub pull request, a GitLab merge request, a claude.ai artifact or a local file renders as a chip: an icon for its state, then its title (PLUME-101). `ReferenceTarget.classify` decides what a link names, and `ReferenceChipStore` holds each target's title and icon. A Linear Diff URL (`linear.review/<owner>/<repo>/pull/<n>`) names the same pull request as its GitHub URL, so it gets the same chip.

- **A claude.ai artifact link is a chip, and needs no lookup.** Both `claude.ai/artifact/<id>` and `claude.ai/code/artifact/<id>` classify as `.artifact(id:)`. `ChatPieceCache` takes its title from the conversation's own Artifact calls (`ArtifactChipTitles`, built from `ConversationArtifact.artifacts(in:)`), in the same build that first shows the link, so the store never resolves one. An artifact no call named still gets a chip: a labeled link shows the author's label, and a bare link shows its URL without the scheme, truncated like any other title. Its canonical label is nil, so a copied chip keeps the title it shows. The icon is `ArtifactSymbol.filled` in the link color, with no brand; the tooltip shows the URL, and a click opens it as a web link.
- **The title is written into the block text.** `ChatPieceCache` rewrites `[label](dest)` to `[\u{202F}title](dest)` when it builds pieces, with `dest` unchanged. The reveal, selection, hit-testing and copy all count characters, so they must all count the text the chip shows. Substituting the title at render time would put every one of them out of step with what is drawn.
- **A bare `https://…` link is a chip too.** `MarkdownHighlighter.bareLinkRanges` finds URLs written with no label, outside code spans and outside any `[label](url)`, with trailing sentence punctuation and a matching pair of angle brackets handled. `ChatPieceCache` looks them up like labeled links, and `ReferenceChipText.rewrite` turns one with a title into `[\u{202F}title](url)`. An unresolved bare link stays plain text. Copying a whole piece restores `[canonical](url)`, not the bare form.
- **The U+202F placeholder marks a chip.** `MarkdownCache.chippedInline` makes a reference segment from a link run that opens with one, and kerns the placeholder wide enough to hold the icons. `InlineChips` fills the chip and draws the icons into that space from the `TextRenderer`.
- **A pull request or Linear chip leads with its logo.** `ReferenceChipBrand` names the GitHub, GitLab or Linear logo, drawn in the chip's text color before the status icon; a file chip has none, and its file or folder icon takes the text color too (`ReferenceChipIcon.Tint.link`). Only a status icon has a color of its own. The brand widens the slot, so the chat's placeholder kern and the composer's trigger kern both come from `ReferenceChipMetrics`. `ReferenceChipMetrics.iconRects` centers every icon on the chip rect's vertical midpoint, never the baseline, and `ReferenceChipIconPlacementTests` checks the drawn pixels in both renderers.
- **A chat chip is as tall as all of its runs, plus padding taken from the line spacing.** The prose face has no U+202F, so the placeholder falls back to a font with a smaller ascent than the title's; measuring only the first run cut the chip into the title's ascenders. `InlineChips` pads `verticalPad` past the runs' ascent and descent, but never more than half the gap to the next line less `lineGap`, so chips on adjacent lines never touch. On a piece's first and last lines the chip draws past the `Text`'s frame, so everything around it leaves that room: both chat renderers return `InlineChips.displayPadding`, the collapsed-tail mask reaches past the piece, and each row's host reaches `ChatListItemState.overhang` above and below the frame the layout gives it. Any one of them clipping cuts the chip flat at the line's edge, which a reference title's ascenders and descenders make obvious while monospace code hides it. The composer sets no line spacing — a line is exactly its font's height — so its chips fill the line and have no room to grow.
- **Hovering a chip shows a tooltip with what its title leaves out** (`ReferenceChipTooltip`): an issue's full title, opening description lines, identifier, state, assignee and due date; a pull request's title, repository and number, state, author and review; a file's path relative to the tab directory. In the chat, `ReferenceChipToolTipOverlay` lays a `.help` region over each chip's rect from the `Text`'s layout, and that region takes the click and opens the link through `openURL`. In the composer, `ComposerReferenceToolTips` registers an AppKit tooltip rect per chip line from the decoration rects, and builds the text only when the tooltip shows. The details ride on `ReferenceChipStore.Resolution.detail`; a composer pull request no chat shows is looked up through `lookUpDetail(of:)`, so its author and review appear from the next hover.
- **Clicking a file chip reveals it in Finder.** `ChatLinkOpener` selects a file target in a Finder window rather than opening it.
- **Copy restores what was written.** A whole piece copies its `copySource`, which `ReferenceChipText.restoringCanonical` keeps as the original link. A partial selection widens to whole chips; markdown gets `[canonical](dest)`, while plain text and RTF get the title.
- **Titles land together, and settle.** The store publishes titles only at a coalesced flush, and bumps the revision `ChatMessageList` builds pieces at. A flush bumps every owner that wants a changed target, and every released owner whatever changed: a list unmounted while a lookup was in flight still shows that chip when it mounts again, and `ChatPieceCache` re-checks a reused message's titles only at a new revision. A rebuild at a new revision settles every message that is not live, so a title arriving under an old message never replays its reveal. Icons come from per-target boxes and redraw on their own, without a rebuild.
- **Lookups are per tab.** Linear issues go through `LinearStore.setWanted` under a per-tab owner. Pull requests go through `PullRequestLinkSource`, one GraphQL query per repository through `gh` or `glab`, with its misses and its answers cached for a time. For a self-managed GitLab link, Plume checks the authority, including its port, against the hosts in `glab auth status --all` before fetching details. The composer draws the same chips from `MentionResolver` instead (`ComposerReferenceChips.swift`), with the text left untouched. A Linear or pull request chip there shows its title, as the chat does: the styler hides the whole token and widens its trigger's kern to hold the title, and `ComposerDecorations` draws the title over it. A selection's edge that lands among a titled chip's hidden characters snaps to the chip's edge, so a selection takes the chip whole; a caret inside it turns the chip back into text.

In a GitLab repository with an authenticated `glab` account, the composer offers merge requests under `@`, `@mr:`, or a word-boundary `!` inside the draft. An empty query offers open requests the viewer authored, was assigned, or was asked to review. Type a title or number to search the project. Selecting a merge request inserts `!123` or, at the start of a draft, `@mr:123`. A typed leading `!` enters command mode. The draft chip and sent link both refer to the merge request in the tab’s directory.

## The `chat-list` log category

`Log.chatList` (`Plume/Support/Log.swift`, category `"chat-list"`) is this list's own logging. `logPass` writes at most one `pass` line per second, plus the state a burst settled on a second after it ends, so a run with the screen off still leaves evidence of what the list did. `land` logs where a programmatic scroll finished. Read them with `log show --predicate 'subsystem == "com.ryanmoelter.Plume" AND category == "chat-list"' --info --last 5m`:

```
pass items=<count> realized=<count> pool=<count> offset=<Int> max=<Int> total=<Int> viewport=<Int> slack=<Int> following=<Bool> detached=<Bool> animating=<Bool>
```

`items` is everything in the model; `realized` and `pool` are host counts; `offset`/`max`/`total`/`viewport` are the pass's resolved geometry; `slack` is the send-to-top room described above; `following`/`detached`/`animating` are the controller's own state flags.

## Verifying

Harness command line (DEBUG build):

`PLUME_SEED_TRANSCRIPT_PATH` points tabs of the seeded tasks at the transcripts, so it needs `PLUME_SEED_TASKS` too. Without it there is no task to seed.

```
PLUME_SEED_TASKS=1 PLUME_SEED_TRANSCRIPT_PATH=a.jsonl,b.jsonl \
PLUME_FAKE_STREAM=0.2 PLUME_CYCLE_SELECTION=5 PLUME_SCROLL_WHEEL=30 \
  <DerivedData>/Plume.app/Contents/MacOS/Plume &
```

Watch the main thread with `scripts/detect-chat-hang.sh [seconds] [pid]` alongside it; it prints `HANG` and the hottest frames if the main thread stays above 90% CPU for five seconds.

Manual checklist:

- Opens at the bottom of a transcript.
- Follows a live stream without detaching.
- Jump-to-bottom button appears once scrolled away, and returns to the bottom.
- Minimap select jumps to a piece and lands it below the leading inset; select-end jumps to the bottom.
- Composer growth (gaining a line) slides the list rather than jumping it.
- Resizing the window re-measures rather than leaving stale heights, including rows that were off screen during a live resize.
- Send-to-top with a short reply leaves visible slack below the pinned prompt.
- Sending a message while scrolled up still jumps to the pinned prompt.
- Trackpad momentum scrolling through a long thread never hangs.

## History: the `LazyVStack` hang

Before this list existed, `ChatMessageList` rendered messages in a SwiftUI `LazyVStack` and let the scroll view's own anchors follow the newest content. It hung under momentum scrolling, was diagnosed at length, and was eventually replaced by the AppKit list this document describes. The investigation below is kept for its findings, not as a description of code that still exists — no `ChatListEngine`, `lazyList`, or `LazyVStack` remains in the app.

### What the hang was

Both a spindump and a harness sample agreed, and no Plume code appeared in the loop.

The main thread sat entirely inside SwiftUI's lazy-stack placement pass: `LazySubviewPlacements.placeSubviews` → `LazyStack.place` → walking the whole `ForEach` view list, each row through the `ModifiedViewList` chain of its modifiers, ending in `ViewTraitCollection.setTagIfUnset`, which was the per-row `.id()` tag. Each pass ended in `LazyLayoutViewCache.signalPrefetch` → `NSHostingView.requestUpdate`, which scheduled the next pass. An animation was in flight throughout (`AnimatableFrameAttribute`, `KickModifier`), and `ViewTransform.nearestScrollGeometry` was consulted inside placement.

Put together: a programmatic, animated `scrollTo` targeted an anchor inside a lazy stack whose rows were still estimates. Every placement pass moved the anchor, the animation retargeted, the prefetch asked for another pass, and the content kept growing under it because a stream was appending text. There was no fixed point, and the window froze wherever the animation happened to be.

The conditions that made it reachable:

- A `ScrollViewReader` with `.id()` on every row and a bottom anchor, and `proxy.scrollTo(bottomAnchorID, anchor: .bottom)` inside `withAnimation` on every `streaming` change (many times per second while a reply streamed) and on every new message.
- A hidden tab. Every tab stayed mounted, so a background chat's list had a zero-height viewport, estimates only, and a queue of follow scrolls. Switching to it asked the stack to realize rows, place them, and honour the animation all at once.
- A long transcript (about a thousand rows), so each placement pass was expensive enough that the loop never caught up.

Removing the animation alone stopped the hang but the list then lost the stream: an un-animated `scrollTo` landed on an estimated offset and stayed there while the content grew.

### The mechanism, once isolated

`LazyVStack` estimates unrealized rows from the ones it has realized. After momentum scrolling stops near a realized or prefetch region holding items whose heights differ by a large factor (observed from about 50×), with a tall viewport, the realized set at the prefetch edge flips between two states. Each flip changes the estimate and so the reported content height. The scroll view's own offset alignment and the stack's anchor translation re-map the frozen offset onto a different row range, and prefetch schedules the next pass. No Plume state was written, and none of `.scrollPosition`, `.scrollTargetLayout()`, or `.defaultScrollAnchor(for: .sizeChanges)` took part — trials that dropped each of those in turn still hung.

A wall of small uniform rows on its own was harmless, and a single very tall row on its own was harmless; the trigger needed both a wide spread and momentum scrolling near the boundary between them. Trials that either raised the small side, lowered the tall side, or spread a tall row's height over its neighbors all removed the hang; trials with the animation replaced by plain `fixedSize`, and with every row a blank placeholder rectangle, still hung — so animation and row content were both falsified as necessary participants. Only the container's own estimation was.

### What fixed it: one item per block, not per message

`ChatPieceSplitter` turns the transcript into `ChatPiece`s — one markdown block, one thinking row, one tool call, one notice — and `ChatPieceView` draws each one, with a message's wash painted per piece so several pieces still read as one bubble. This remains true of today's list and is why `ChatPieceSplitter` splits the way it does:

- **Prose and list items take a piece each**, unconditionally: one per paragraph of a quote or a markdown paragraph, one per list item. The seam is a gap the source already has, so it costs the reader nothing.
- **A code block is never split.** It stays one piece; a taller one used to be bounded and scroll inside itself under the lazy engine's ceiling — the ceiling is gone now that nothing estimates a code block's height from its neighbors, so it draws whole (see "Code blocks draw whole" above).
- **A disclosed body is bounded.** `ThinkingRow` and `InjectedContentRow` (and `ToolCallRow`'s own sections) cap at `ChatPieceMetrics.maxDisclosedHeight` and scroll inside it — an injected line can carry a whole approved plan, and a tool result can run to tens of thousands of characters.
- **Short pieces are never packed back into larger items.** A packer cannot honour both a floor and a ceiling at once, and an item keyed by its first piece loses the `@State` of every piece that moves to a different parent when the packing shifts.
- Piece ids are deterministic from the message id and the block's original index, unique across kinds by the depth of the `/`-separated path, so a re-parse or a tool result landing keeps a row's expanded state alive, and no `ForEach` id collides — a duplicate id was found separately to thrash lazy layout into this same freeze on its own.

### The jump-back flag, addressed structurally

`ChatScrollAnchor.isDetached(distanceFromBottom:wasDetached:)` latches — past `detachThreshold` (320 pt) it turns on, back inside `reattachThreshold` (200 pt) it turns off, between the two it holds — so a distance resting near one value cannot flip the jump-to-bottom button's visibility every frame. The flag lives in an observable box (`JumpButtonVisibility` in `ChatMessageList.swift`) read only by the button itself, never by the list body, which is what keeps flipping it from invalidating the list. This mattered under the lazy engine because the list's own body built the `LazyVStack`; a value read there that depended on scroll position could re-run placement on every frame. It remains good practice under the current list for the same reason: nothing that renders the list itself should depend on the scroll position.
