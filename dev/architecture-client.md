# Oppi client architecture

The Apple clients render and control server-owned and terminal-owned Pi sessions: they send commands and render the server's projection, never execute Pi sessions or mutate server read models. Workspace navigation is HTTP-first; WebSockets carry only live streams. The app paints with UIKit over HTTPS/WSS. Server: [Server architecture](architecture-server.md); routes: [Networking](networking.md).

## Where this is going

The app is the native client of Pi Roam through Oppi's plugins, and serves people who run an Oppi server too ([picture and rules](architecture.md#where-this-is-going)). Here that means:

- "Server" on these pages is whichever one a connection leads to. Ask what it can do (`ServerConnection+Capabilities.swift`), never which kind it is.
- Dictation, the terminal, Rex, and the document viewers work on the device alone; never make one depend on a server.
- A screen for something Roam has shows Roam's own, through a plugin, never a second version of it.

## Detail map

| Page | Covers |
| --- | --- |
| [Client blocks and shared core](architecture-client/blocks.md) | Block owners, stores, focused session, extension UI, tool inspection |
| [Media, files, and sharing](architecture-client/media-files.md) | Content access, current-file routes, file editing, Quick Session intake |
| [Renderer change map](architecture-client/change-map.md) | Adding a document renderer; cleanup targets |
| [Where to look in code](architecture-client/code-map.md) | File pointers by area |
| [Durable conversation stream](architecture-server/durable-conversation-stream.md#apple-client) | Client replica |
| [Live streams](architecture-server/live-streams.md#apple-client) | Client, player, decoder, viewer, embed |

`ServerConnection` is the facade and cross-store workflow owner; each state machine inside it has its own owner:

- `PairingApprovalList`: one server's pending pairing approvals, fencing stale list reads; `PairingApprovalController` presents them across connections.
- `RenderPreviewController`: render preview's owner: offer, refusal, draw.
- `SessionUsageMetricsReporter`: sends `AppSessionUsage` once per changed session snapshot; forgets a session with its stream.
- `ExtensionDialogQueue`: each session's sheet-backed extension dialogs (the first is `activeExtensionDialog`); `extensionToast` stays on the connection.
- `AppEventListRepair`: one app-event window's list-repair slot, epoch fence, and single follow-up budget; `ServerConnection+Refresh` runs what it decides.
- `ServerRouteController` (`connection.route`): candidates, LAN promotion and demotion, Tailnet rebuilds, transport generations, recovery; the connection installs what it commits through `ServerRouteHost`.
- `FocusedSessionStreamBinder`: the focused-session stream binding (endpoint, parked frames, external-open claim, recovery owner, deferred playback disconnects).

## UIKit and SwiftUI ownership

UIKit owns every iOS view and all app structure; `scripts/uikit-structure-guard.ts` enforces that ownership and the rules below ([Structure guard](#structure-guard)).

### Rules (iOS, `clients/apple/Oppi`)

1. **Every iOS view is UIKit.** Read `@Observable` stores in `updateProperties()`. Lists and settings use `UICollectionView` list layout with content configurations; bars use `navigationItem` items (`visibilityPriority`, `axisBehavior` where the Duo's vertical bars matter); sheets `UISheetPresentationController`; custom glass `UIGlassEffect`.
2. **SwiftUI is a framework leaf, never a screen:** a file that has to draw Swift Charts, a `RealityView`, an `ObjectCaptureView`, or a tip keeps its SwiftUI values and their one UIKit host in that same file, and no other file hosts SwiftUI.
3. **One router presents and pushes.** `SceneNavigation` drives the window, split view, stacks, and every sheet, cover, popover, and side panel through `Oppi/App/Router.swift`. Screens use `Router.present`/`Router.push` (theme and app-root trait come from the presenter) or a `RouterModalPresenter` slot set in `updateProperties()`; `ModalPresentation` picks the style. A panel is an `AttachedLeafController` leaf in regular width, a sheet in compact. A modal root that mirrors presenter state uses `RouterScreen.liveController(_:update:)`.
4. **Reuse the [shared building blocks](#shared-uikit-building-blocks)** before writing one.
5. **A list cell that changes its own layout re-measures:** session lists set `selfSizingInvalidation = .enabledIncludingConstraints` and a rearranging row invalidates its intrinsic size, or lines overlap.
6. **SwiftUI only where Apple requires it:** widgets, control widgets, Live Activities (`OppiControlWidget`, `OppiActivityExtension`), App Intents UI.
7. **A file imports SwiftUI only if the guard's `swiftUIImporters` names it, with a reason** ([the SwiftUI allow-list](#the-swiftui-allow-list)); `import Charts`, `import TipKit`, and `import struct SwiftUI.X` count too, and a new entry needs review.
8. **Observe notifications with a block on the main queue:** a `@MainActor` type uses `addObserver(forName:object:queue: .main)`, keeps the token, and removes it in `isolated deinit` or when it leaves; selector observers trap when the poster is off the main thread (`bd3b2b5d4`, `415f62e75`). A notification posted from a thread the main thread may wait on (`UserDefaults.didChangeNotification`) uses `queue: nil` and a `Task { @MainActor }` hop instead, since a main-queue block holds its poster until main runs it.

### Shared UIKit building blocks

- `EntityIcon` (`Core/Views/EntityIcon.swift`) is the one owner of entity artwork (Agent, Pi, workspace with sandbox mark, provider, model, server); `UIAction.choice(title, entity, selected:, assets:)` is the menu row carrying it. Loaded artwork (Genmoji) posts `.oppiEntityIconDidLoad`: rows key on `EntityIcon.loadGeneration` and menus build rows when they open (`UIDeferredMenuElement`), so an arrival never rebuilds an open menu. The guard counts entity artwork built elsewhere (`providerLogoAssetName(`, `providerMonogram(`, `resolvedBadgeIcon.symbolName`, entity-named `UIAction(title:)`).
- One helper each: `UIFont.scaled`/`scaledMonospaced`/`UIImage.scaledSymbol` (Dynamic Type), `WorkingSpinnerUIView` (every spinner), `JumpToBottomButton`, `InsetLabel` (pills and badges), `PlainRowButton`/`ChangedFileRow`, `TerminalMirrorIndicatorUIView`, `IconChoiceUIView`, `IconPickerViewController` (state in `IconPickerModel`), `FloatingProgressPanel`, `WorkspaceQuickActionLauncher`.
- `HostSwitcherModel` owns the server list, connection retry, and switching; `ServerSwitchMenu` (`Features/Servers/HostSwitcher.swift`) owns every menu that lists servers (`UIAction.choice(.server)` rows read when the menu opens; a gated server shows its lock and a choice passes `ScopedLockService.gate` before activation). Catalog lists reuse it (`ServerCatalogServerRowCell`, `ServerCatalogServerMenu`).
- `ChangedRows` (`SettingsStyle.swift`) reconfigures only rows whose inputs changed, so an open menu survives an unrelated pass.
- Settings kit: [Settings pages](#settings-pages). `ListScreen` keeps the row builders (`buttonRow`, `staticRow`, `stateRow`, `background`, `setBarItems`); `SettingsSelectionRowCell`, `SettingsTextViewRowCell`, and `Workspace*Cell` are kit rows. `ServerResourceDetailScreenController` (`Features/Skills`) is the shared Skill/extension page; its detail answer outranks the catalog row until a mutation settles.
- `AgentNativeEditDraft` (`Features/Agents`) owns what Edit Agent saves. `AgentCapabilityPages` reads `/server/resources/extensions?plugins=true`, `/server/resources/skills`, and `/mcp/scopes/global/servers`.
- `ThemeGalleryViewController` draws `ThemeID.palette`: built-ins are contrast-resolved (`ThemeContrast.resolve`); a custom theme keeps its JSON colours.
- `SessionListCollection` and `SessionListBottomBar` are both session lists' collection, rows, swipes, menus, search, and bottom bar; `SessionRowView` is the one row view. Lists build launch-tree threads with `SessionListEntries`, group with `SessionInboxGrouping`, and configure rows with `SessionListEntryConfiguration`; there is no thread screen or route. Their Pinned section is a `PinsSection` (`SessionListPinsSection`); `SessionListPinned` decides what it lists and takes out of the usual sections.
- `FullScreenCodeViewController` is the one full-screen document reader and owns its chrome. Each `FullScreenCodeContent` case answers what to show in `Core/Views/Reader/FullScreenCodeContent+Reader.swift` and each body answers through `ReaderBody`, so the controller has no per-kind `switch`. New reader-only bodies get one `Core/Views/Reader/` file each; a view the timeline also shows, or its thin wrapper, conforms beside the view. `BookReaderBody` owns a book's chapter, table of contents, and its saved (chapter, block, offset) position in a bounded store: the reader's viewport intent cannot name a chapter.
- `ReaderTrace` is the one live-trace type: the reader holds one observation per installed body (`ReaderBodyContext.follow`), never the body, and rebuilds the body once the trace outgrows it.
- `WorktreeGlyph` is the one worktree mark, wherever a control, row, menu, or chip means a worktree. The main checkout keeps `house`; `arrow.triangle.branch` means a branch or a fork.
- `ReviewCommentStashFloatingButton` is the one floating staged-comment button; the SSH terminal's bar draws its own (`SSHTerminalCommentsControl`). Both open `ReviewCommentStashViewController`, and `ReviewCommentsMarkdown` is the one client renderer of staged comments as text. `ReaderChunkStackLayout` is the one layout of virtualized chunk bodies.

### Alerts and confirmations

`Oppi/Core/Views` owns every error alert and confirmation; the guard counts `UIAlertController(` elsewhere.

- `ErrorAlertPresenter` (`UIViewController.errorAlerts`, one per screen): `show` for an event, `sync(title:message:clear:)` from `updateProperties()` for state, `dismiss(onlyWithPrefix:)`. A newer error replaces the shown one, never stacks. An error shows only while its screen is in front (a search controller, alert, or popover over it does not count); otherwise one is held until the screen is uncovered, with no expiry. A screen with nothing to fail (connecting, locked) drops errors. `clear` receives the message read; the owner clears only if its error still equals it.
- `Confirmation` (`ConfirmationSheet.swift`) presents from `Router.topPresenter` with a required `anchor` (the row, or nil); an anchor outside a window centres the popover, so an iPad sheet always has a source. Choice sheets anchor through `AlertAnchor.present`; `TextPrompt` is the one text-field alert.

### Navigation bar

`Oppi/App/Router.swift` alone decides whether a stack's bar is hidden. A screen that draws its own Back and actions conforms to `NavigationBarHiding`; the stack delegates (`ShellNavigationController`, `RouterNavigationController`) call `applyNavigationBar(forIncoming:animated:)` per incoming screen, and `ShellNavigationController` also calls it for a screen it is given off screen (the split's sidebar column); that form also restores state after a cancelled back swipe. A screen whose answer changes while in front calls `navigationController?.updateNavigationBar(for:animated:)` (acts only on the top screen). An embedding screen does not conform; the policy asks its children. The guard disallows `setNavigationBarHidden(` except in `FullScreenCodeViewController` (its private navigation controller).

### Load states

`Oppi/Core/Views/LoadStateContent.swift` owns every state a screen shows instead of content; the guard counts `UIContentUnavailableConfiguration.empty(`/`.loading(`/`.search(` elsewhere (empty baseline).

- A screen holds a `LoadState` (`connecting`, `loading`, `empty`, `noResults`, `failed(retry:)`) and paints it with `UIContentUnavailableConfiguration.loadState(_:palette:background:)` (a region: `UIContentUnavailableView(loadState:)`). `failed` with `retry` shows one "Retry" button (`OfflinePairedServerE2ETests` taps it); `retry: nil` shows none.
- A content-unavailable button cannot carry an identifier: put scoped ids on the view, query Retry inside it, and carry the state kind in `accessibilityValue`. A controller's own `contentUnavailableConfiguration` has no view a test can hold, so a screen with an agent-facing failure hosts its own `UIContentUnavailableView`.
- A list states itself in a row (`ListSection.state`/`ListStateRow`, `SettingsStateRowCell`). A `ListScreenController` page never writes its own loading, failed, or empty row: it names `stateSection()` and `emptyState()` and the base picks; a store-backed page uses `stateRow(hasContent:isLoading:failure:)`. A page with no rows is its state (`wholeScreenState()`), never both.

### The SwiftUI allow-list

- `swiftUIImporters` in `scripts/uikit-structure-guard.ts` pins the five app-target files allowed to import SwiftUI (`USDZRealityCanvas.swift`, `ObjectScan/ObjectCaptureCanvas.swift`, `FeatureEducationTips.swift`, `Shared/Activity/LiveActivityPresentation.swift`, `Shared/Icons/IconSymbol+SwiftUI.swift`). `USDZRealityCanvasHost` and `ObjectCaptureCanvasHost` (Scan Object's capture view) are the only `UIHostingController`s in the app; a framework leaf takes plain values (no `@Environment` or app services).

### App services

`OppiApp` publishes services as one `AppRootEnvironment` window trait (`window.traitOverrides.appRootEnvironment`, found with `AppRootEnvironment.near(_:)`); a controller embedding one server's page sets the trait on itself. The app has no SwiftUI environment value for it; never hand-write an environment list around a leaf: pass values. The App Lock cover (`AppLockCoverViewController`) paints before the root exists, so it reads only `ThemeRuntimeState` and `AppLockService`.

### Adaptive layout

One owner per layout question. `userInterfaceIdiom` is never a layout signal: the Duo is a phone with a regular-width inner display.

- Wide or compact: `AdaptiveWidth.isWide(traits)`. An attached leaf forces compact, so window-following chrome (search Cancel) asks `AdaptiveWidth.windowIsWide(view)`. The shell's split or stack (`WorkspaceNavigationPresentation.resolve`) and the Duo's rail (`SystemVerticalBar`) stay separate.
- Panes: `PaneHostController` draws `ScenePanes`' tree, which owns every pane operation: the primary and its `AttachedLeafController` companion share one cell, split leaves (`+Tree`) fit by `PanePresentation.resolve` and draw their own routes. Outside the primary, panels are sheets; `+Drop` splits edges for entries. A pane's `Router.present` queues through `PaneSheetArbiter`. Splits need a wide window: `canSplit`, `openChoices`; where an open goes: `PanePlacement` and its side per kind (`SettingsCatalog.newPaneSide`). A chat's leaf keeps its panels as tabs (`showPanel` is the one way in; `ChatTabsSwitch` gates them).
- Presentation: a control's choice panel is `ModalPresentation.popoverOrSheet` sourced there; direct presenters use `apply(to:source:)`. Never scan `connectedScenes`: `Router.presenter(near:)`, `Router.focusedScreen(in:)`.
- Content width: a full-width content column caps at `ReadableContentWidth`, by width alone; bars, backgrounds and scroll views stay full-bleed. Reader prose keeps `ReaderReadingColumn`; `PaneReadingWidth` sizes panes by the `PaneContentRole` openers name.
- Media: a box the content does not size uses `ImageViewportSizing.aspectFit` (`AspectFitMediaView` for a page).
- File Browser: the open file is the list's `AttachedLeafController` companion in the primary, a page on a split pane's own stack, else a sheet; the pane divider owns resize and collapse.

### Presentation gotchas

- A modal that edits presenter state uses `.overFullScreen`: a `.fullScreen` cover stops the presenter rendering.
- A `RouterModalPresenter` presents a run-loop turn late and only while its anchor is in the window; its owner clears state in `clear:` (runs after every dismissal, swipe-down included), not `onDismiss`.
- Search bars outlive their modal unless ended: `Router.endSearch` runs on `finish()`, swipe-down, and attached-leaf removal. A screen that searches installs `ScreenSearchController` on its own navigation item.
- A preview nothing launches is deleted, not converted; a root preview uses `PreviewHost.screenStack`. `scripts/screenshot-screen-guard.ts` fails when a test launches a screen no preview case serves.

### Icons

`Shared/Icons` owns icons as the theme owns colours. A call site names an `IconRole` (`UIImage.icon(.statusDone, configuration)`); `IconCatalog.swift` maps each role to its SF Symbol in one exhaustive switch, and `IconSet.swift` lays the Sketch symbols (`sketch-*` in `Shared/Icons/Icons.xcassets`, which the app and each icon-drawing extension bundle) over SF Symbols by symbol name. One edit there swaps an icon or set. A model carries `IconRef`: a role, or `.symbol(name)` for a server or plugin name (`ToolDisplay.icon`), resolved through the same set; the app never picks an icon by tool name. `scripts/icon-registry-guard.ts` ratchets raw symbol names outside `Shared/Icons` against `scripts/icon-registry-baseline.json` (`--update` lowers it after a migration).

Chat surfaces draw `UIImage.chatIcon` (`IconSet.chat`; undrawn names get a wrench); motion: `ChatIconMotion`.

SwiftUI surfaces draw `Icons.symbol(role).image`. Info.plist and App Intents images take only literals; tests hold them to their roles.

### Structure guard

`scripts/uikit-structure-guard.ts` scans `Oppi`, `OppiDebugHarness`, `OppiCore`, `Shared`, and `OppiShareExtension` (comments/strings stripped). Forbids SwiftUI navigation/presentation, unallowed `UIHostingController`, stack writes outside `SceneNavigation`, chats without `ChatRouteViewController`; ratchets settings theming/writes, alerts, load states, entity artwork, page loads, raw idiom/size-class checks, and stray pushes against `scripts/uikit-structure-baseline.json` (new files start at 0; lower with `--update`).

## The shell

- `SceneDelegate` owns the window. Every open (URLs, notifications, Siri and controls, links) is one `AppOpenRequest` to the window's `AppOpener`, which waits for App Lock, launch, a scoped lock, and the target server before driving `SceneNavigation`.
- `AppRootViewController` applies the theme, shows launch backdrop, onboarding, or the shell, and keeps routes through AVKit fullscreen (`WorkspaceMediaOverlayObserver`). App-wide modals are router slots (`AppRootModals`). The extension-dialog slot's id names the connection, so a server switch closes another server's dialog without answering it; `ExtensionDialogFallbackViewController` cannot be swiped away (Cancel answers). What's New covers the root full-screen and closes itself with `Router.finish`.
- `WorkspaceCreationIntake` handles shell-started creation (`oppi://workspace`, the guided first workspace), re-running per window server. `PairingApprovalPresentation` presents from `AppRootViewController.updateProperties()`; `approve`/`deny` take the presented request's id and never sign an expired request.
- `AppState` is app-wide; `SceneNavigation` is one window's: its main pane and server (`windowServerId`, set by `chooseServer`). Routes carry `serverId`; leaves read theirs. `ConnectionCoordinator.activeServerId` is only transport focus. Both shells show its `PaneStack` (place plus stack). `WorkspaceShellController` moves the one stack and pane host into each layout, so a rotation rebuilds nothing. `ShellNavigationController` shows the routes it is given, keeps moved screens, and reports pops; every leaf has one. `ShellRouteScreens` builds screens with an exhaustive `switch` over `WorkspaceStackRouteElement` and updates them without rebuilding.
- The routed `ShellNavigationController` owns the sidebar button (`MainPaneSidebarItem`), never a screen or side pane. Screens keep it through `setLeadingItems`; bar-hiding screens copy `mainPaneSidebarItem`.
- Screens open through `SceneNavigation.open(_:from:beside:)`; `PanePlacement` is the one table (`PanePlacementTests`, `PaneSideContentTests`). A terminal is a route (`TerminalNavTarget`). A page only above its opener uses `Router.push`; a push during a pop animation waits, and a pushed page whose presenter must react to its closing reports that itself.
- `PinnedServerRouteViewController` pins a page to one server (`ServerSelection.resolveVisible`). Server Settings' store, model, and closures never follow a switch: a switch closes only pages that page pushed, never a routed screen above, and a late response settles into the old page. The route tracks the selection itself because a hidden view's `updateProperties()` does not run.
- View-driven refreshes target the window's server only. Sidebar workspace counts come only from server state for live sessions: stopped sessions never count, and opening a session on the device changes nothing and reads no Pi JSONL file.
- Incognito: `ChatViewController` deletes the session once `SceneNavigation.routeContainsSession` no longer finds it (`IncognitoSessionEnd`); UIKit's moving flags miss shell route swaps and count the lock cover as a removal.
- Quick Session (`QuickSessionViewController`, `QuickSessionModel`) mounts above content while `SceneNavigation.showQuickSession` is set and makes the content inert. At regular width `QuickSessionWideBar` owns the destination controls above the composer and the order in which a crowded bar truncates them; Agent, model, and thinking sit in the composer row as `ComposerPopUpButton`s, fitted by `ComposerPopUpFit`. `ModelPickerViewController` is the one model picker.

## Server features and Experiments

- **Rule:** a server switch (`ServerFeature`: Schedules, MCP, Live Streams, Provider Sign-In) turns off server behaviour for every device; only what the server runs has one. A surface the app only shows has none: Edit Sidebar and Top Bar hide it per device. A device Experiment (Settings → Experiments) only hides an unfinished feature.
- **Host facilities:** `capabilities.host` says what the server's host offers: QEMU (`sandbox`, probed) and a login shell a device's folder terminal can reach (`shell`, from `terminal.hostShell`). `ServerConnection.sandboxAvailable` hides the Sandbox switch and Agent runtime where it is false, and `hostShellAvailable` hides the folder Terminal entry points (chat, workspace bar, New Pane) where it is false unless a saved SSH host serves the server; a server that sends no `host` has both. Sidebar Terminal and Rex stay: they dial hosts saved on this device (`SSHDial`, Rex routes), never through the server's machine.
- **Reading:** `ServerConnection.offers(_:)` is the one answer, from `ServerInfo.appCapabilities`; a key the server leaves out reads as its default. Entry points read the switch of the server they belong to.
- **Changes:** `features_changed` re-reads `/server/info`; a save from this device updates the connection at once (`liveServerAfterWrite`). The switches are toggle rows in `ServerSettingsViewController`.

## Chat composer

`ComposerBarController` is the bar and `ComposerPolicy` its decisions. Screens embed it through `ChatComposerOwner` (bar, dictation notice, busy tip, inline voice, focus, expanded composer), fed a `ChatComposerSource` read in `updateProperties()`: the chat, Quick Session, and `GuidedControlComposerController`. The SSH terminal embeds `ComposerBarController` directly. `AskStyle` holds a question's whole look; `AskAnswerStyle` says whether a tap sends or marks. The card scrolls once it fills `composerRoom`. While a question waits, the field holds its answer (`AskComposerClearingState.fieldRequestID`), never the draft. `AskDraft` keeps page, answers, and fold per request. Suggestions arrive ranked (`FileSuggestionRanker`, `ComposerAutocomplete.slashSuggestions`); the view does not re-rank.

**Guided composers** (`GuidedControlComposerController`, `GuidedControlSessionViewController`): opening, reading, and typing create nothing. Send starts a session through `EditWithSession` in a host workspace. Request and comment snapshots freeze under one key; retries resend those exact fields; success clears only comments byte-identical to the sent snapshot and takes a fresh key; a preflight failure keeps text and comments. Skill drafts key by opaque Skill id. Workspace Settings never shows the composer under the lock cover, and a send in flight when the lock engages opens nothing.

## Live Voice calls

- `LiveVoiceCallCenter` (`Features/LiveVoice/`, `AppRootEnvironment.liveVoiceCalls`) owns at most one `LiveVoiceCallController`, keyed by server and session. A call belongs to the app, not a chat: only End, the server, or a dead link end it, and removing a server ends its call. `callStart(serverId:sessionId:)` is the one new-call policy and `startCall` the one start (a second start is refused); `placeCall` never takes over a live call.
- The call's WebSocket (`ServerConnection.makeLiveVoiceWebSocketClient`) is untracked by the connection, so focus changes and server switches leave it alone.
- A live or starting call owns the microphone app-wide (`ownsMicrophone`): no dictation, composer mic, or read-aloud.
- A call is app audio, not a system call. `LiveVoiceAudioOwner` reports session interruptions; the controller holds on `began`, resumes on `ended` or activation; a refused resume fails after `ended`, keeps the hold on activation.
- Barge-in is local first (`LiveVoiceBargeInDetector`); server side: [Barge-in](architecture-server.md#barge-in).
- `WorkspaceShellController` owns the one call strip; `LiveVoiceCallStripContent.make` decides its content.

## AI sharing consent

`AISharingConsent` (`Shared/AIConsent`, also in the Share extension) alone owns this device's permission to send content to an AI service (App Review 5.1.2(i)). Send paths ask `decide(_:serverId:canAsk:)` first; Siri and Share pass `canAsk: false`. In-app sends ask through `AISharingConsentPrompt.requestModelSharing`, which also asks once about `sideModels`.

The server decides: sends carry permissions (`AISharing`), and a refusal (`ai_sharing_required`, `server/src/shared/ai-sharing.ts`) asks and resends through `AISharingGate`. Page actions (`PluginScreenStream.act`) and model switches carry them too. Never decide from a cached model list alone.

## Document editing

`DocumentEditOwner` (`Oppi/Features/DocumentEditing`) is the one owner of a document's edit entry, read, and editor. A reader hands it a `DocumentEditSubject` and shows its `barItems`; a reader never builds, presents, or dismisses an edit control.

- **Identity comes from the server.** With `ServerInfo.fileEditOrigins`, `read()` first reads at the subject's `resolutionLocation` (a followed link in its source session's context, so a sandbox stays confined) and adopts the identity the server names (`FileEditResolution`, `X-Oppi-Edit-Origin`). That one read is the base; a refusal with no subject identity is read-only. Readers compare subjects, never identities, because two ways into one file share one identity, session, and draft. An older server leaves `editIdentity` in charge.
- **Pencil** only when an edit identity exists, the server advertises that owner's editing (`ServerInfo.workspaceFileEditing`, `skillFileEditing`, `piFileEditing`, `fileEditOrigins` for `.host`) or a record's route answers, and the read is tagged exact UTF-8 within `maxBytes`. A surviving edit session is also enough (a deleted file's draft). Edit with Session lives in the "…" menu.
- `read()` is the only tagged read, so the editor's base is exactly what the reader shows. `begin()` bumps a generation a stale read checks after each await. `begin()` and `finishEditing()` hand the buffer back before the page goes; until then the session keeps the text view alive, and a second editor on the file takes the text over and closes the first. The session itself puts the disk version into the open editor (`showText`).
- While the session holds edits the server does not, each reader shows `updateReaderNote(in:themeID:showsEdits:)`, called from `updateProperties` so it follows the session's status; a tap opens the editor and its banner.
- Saves go through `WorkspaceFileEditSession` and the `WorkspaceFileWriteOutcome` contract; other documents plug in a `WorkspaceFileEditTransport` (prompts: `PromptEditTransports.swift`, record `version` as the tag, `PATCH ?expectedVersion=`). Native forms send their `version` and show `RecordVersionConflict.message` on 409.
- A creatable missing file (`X-Oppi-Creatable: 1`) gets a `.absent` base seeded with `creatableSeedText`; its first save sends `If-None-Match: *`, so another writer's file is a conflict, never overwritten. Untouched seed text is not an edit.
- **Auto-Save is one setting** (`CodeEditorPreferences.autoSaves`, `SettingsCatalog.autoSave`) for every document; no origin has its own policy. Every write passes `WorkspaceFileEditSession.send(bytes:generation:condition:origin:)`: `.automatic` runs only with Auto-Save on, `.confirmed` always. With it off, `hasUnconfirmedChanges` gates Done with a `Confirmation`. An emptied text is written only after `confirmEmptying()`, whatever the origin. Settings writes post `.codeEditorAutoSaveDidChange`, because a stored write redraws no screen.
- `ServerSkillFilePresentation.editable` decides whether a Skill file is editable (never a package Skill or symlink). Skill files open by host path (`HostFileScreen`). A Skill's file list comes from the loaded detail (`ServerResourceStore.skillDetail`), never a catalog rebuild. An extension is editable only as a single user-owned file (`ServerExtensionListPresentation.editablePath`).
- `WorkspaceFileEditPath` maps a session-reported path to the workspace path, refusing a session worktree's absolute paths and anything outside the mount. `ChatReaderViewController` owns a tool row's edit entry, re-applies `barItems` once after its read, and closes the editor through `endEditing()`; a row opened while its output streams has no pencil.
- **Reader task controls** (checkboxes, Org states/dates) gate on `DocumentEditOwner` (`makeReaderTaskEditing`), rewrite targeted lines via `TaskSourceEdit`, and save through `WorkspaceFileEditSession` (conflicts open the editor). Renderers stamp source lines (`ReaderTaskControl` / `MarkdownSourceLineMarker`); only `FileViewerViewController` wires controls and preserves viewport on remount.
- **Find** (`Core/Views/ContentFind.swift`): a view that carries a `UIFindInteraction` is `FindableContent` (text, web and PDF views with Find on; the Markdown, terminal, chunked-code and table bodies with a session of their own, the last three through `SegmentedFindSession`). A screen that shows such content is `FindHosting` (`FileViewerViewController`, `FullScreenCodeViewController`, `BrowserPaneViewController`): its bar offers Find while `findableContent` is non-nil, it takes the first responder as it appears only while nothing in the window holds it and it is (or sits in) the focused pane's screen (`claimFindFocus`), and answers Edit ▸ Find, Find Next and Find Previous only while it is in the focused pane (`isInFocusedPane`: moving pane focus leaves the first responder behind).
- **Find routing:** otherwise `AppWindow` routes Find (`LiveKeyboardCommandSurface.findTarget`): the screens in order, focused pane first, and the first that answers wins, each with its active search, then its shown content, then its search bar. Segmented bodies build their search text once per content off the main thread (`FindTextCache`), search off the main thread, and mark every match dim and the current one solid (`FindMatchStyle`). No host or bar branches on the kind of content.
- `scripts/document-edit-guard.ts` forbids editing types, capability reads, and pencil symbols outside `Features/DocumentEditing/` (outside its allowlist); runs in the architecture check and pre-push Apple lane.

## Chat bar

- `Core/BarLayout.swift` models the chat, terminal, and reader bars and the sidebar's places (`WorkspaceSidebarPlaces.arranged`). `BarCustomizeViewController` is their one Customize screen and layout writer. `BarCustomizeEntry` is every menu's `Edit`; `ReaderBarAction.available(in:hasOutline:supportsFind:)` is the reader's one availability table.
- `ChatBarItems` (`ChatViewController+Bars.swift`) owns the chat bar in both shapes (horizontal, Duo rail), drawing the chat's tabs and "+" (`ChatTabsBarView`); its capacity reads the timeline width (pane-held mid-drag).
- `ChatBarItems.runTopBarAction` is the one owner of what a button does (bar, rail, menu, and accessibility take the same path). `placement(of:)` drops what cannot be offered instead of shifting another button into its place. "+" (views) and "…" (what is shown) resolve through `UIDeferredMenuElement.uncached`, so bar passes never re-attach an open menu.
- An open panel's button shows a selection platter and selected trait: glass draws control content in one colour, so tint alone is invisible.
- **Chat views:** `ChatViewIndex` watches a durable chat's `oppi.chat` index on the shared `PluginScreenStream` while shown (`followChatViews`); `ChatViews.pills` reads it. The pills join `ExtensionSurfacePanelView`'s strip, and `ChatViewDrawerBody` hosts `PluginScreenViewController` as the chat's child. `makePanelScreen` picks a chat view or surface by `isChatView`; `PluginViewScreens` opens a `panel` link with no session.
- `GitPanelViewController` is the chat's one review surface; Files only browses. `ContextBarScoping` decides scope; touched files with no Git change cannot be selected; quick actions' paths are checked against Git. `GitStatusStore` owns each status's checkout: every Git read (chat, workspace, files) goes through `status(workspaceId:worktreeId:)`, so another checkout's status never shows, and `isAwaitingStatus` is the one "still loading" rule.

## SSH terminal

- Terminal entries end at `SSHTerminalFolderEntry.open`; `prepare(session:profile:target:)` is the one place a target and profile become a placement. A new multiplexer is one `SSHTerminalMultiplexerKind` case plus one `SSHTerminalMultiplexer` type, never a second flow. Nothing is typed into a running program: `.hostTerminal` runs only CLI calls over the side channel.
- `SSHTerminalRegistry` keys terminals by `SSHTerminalIdentity` (profile, folder; a Rex pane adds its session, never the pane). Editing or deleting a host ends all its terminals.
- **Remote commands:** the folder is never shell code. `SSHTerminalRemoteShell` owns every generated command (its comments say why values travel octal-encoded); a missing folder exits non-zero instead of opening a shell elsewhere.
- **Bar:** `SSHTerminalBarOffer` (`SSHTerminalBarPlacement.swift`) owns what the bar offers (`BarLayout` is shared with Chat). Tap, VoiceOver, and the menu all run `SSHTerminalViewController.perform(_:)`. Nothing branches on an agent name beyond `SSHTerminalAgentDetection.agents`. `SSHTerminalBarContext` hides actions as presentation only.
- **Overviews:** `SSHTerminalOverviewViewController` draws Herdr's sheet, the Rex panel, and a Rex host's screen; the bar's one overview button reads `HerdrMonitor` through `readableHerdr`.
- **Colours:** `SSHTerminalColorLoader` reads the host's Ghostty config through bounded side commands, parsing only colour keys on device; choices live in `SSHTerminalColorStore` by host id, outside `SSHTerminalProfile`, so a colour change never closes a terminal.

### Rex

- Boundary, API revisions, and the upstream watch: [Rex client](rex.md).
- Code: `Features/Rex/{Client,UI}`; Herdr: `Features/SSHTerminal/Herdr`; entry: `RexListViewController` (`RexListDedupe`, links open `SSHTerminalRexSessionsViewController`).
- `RexMonitor` subscribes via `session.attach_all`, running one `session.view` per session (dropping stale revisions; no replay, so catch-up is full resync). `RexRoutePlan` (`RexDirect.swift`) prefers direct `RexTLSStream` over Tailscale before falling back to `RexBridge` over SSH, shared per `RexDirectHost`.
- `RexSessionConnection` holds one control + per-pane data connections (`maximumLivePanes`), sequencing `session.attach` and `session.own_block`. Ownership reclaims only while visible and active, capped at `maximumReclaims` between user actions. `SSHTerminalChannel` keeps one engine per pane; `presentShownPane` alone sets `presented`.
- `SSHTerminalRexFollower` drives monitor/sign-in/background end; `RexMonitor.onFinding` is the sole writer to `SSHTerminalRexHostStore`. Tailnet Rex (`RexTailnet*.swift`) has no sign-in or side commands (`sideCommandsUnavailable`). Attachments go through `RexUpload` (`SSHTerminalAttachRoute`).

## Settings pages

A UIKit settings page subclasses `ListScreenController` (`Oppi/Features/Settings`), which pins the list at the readable form width and paints it in the theme. The guard counts a hand-built `.insetGrouped` layout in a file that paints the theme's background itself (outside the base and `settingsThemingExceptions`). A page that edits text in place passes `endsAtKeyboard: true` and `dismissesKeyboardOnDrag: true`.

**A page never owns a load task.** It declares `loadPolicy` (`.none`, `.eachAppearance`, `.onceUntilSubjectChanges`), `loadSubject()`, and `load()`, and asks with `setNeedsLoad()`. The base compares the subject every pass; a change cancels the running load, calls `subjectDidChange()`, and reloads, even while covered. A cancelled load is not a failure; `loadTrigger` tells `.appearance` from `.ask`; a page still checks `Task.isCancelled` after its own `await`; a store-owned fetch makes `load()` call the store. The guard counts `override func viewIsAppearing` and `isLoadCancellation` in base subclasses (baseline 0).

### The pieces

- `ListScreenController<Section, Item>`: `listIdentifier` is `<feature>.<page>.list` (`settings.<page>.list` in Settings); `sections()` runs inside `updateProperties()`, but the list applies the snapshot after that pass, in the layout that follows it in the same commit (a list out of the window applies it at once): a shown row that changes height inside the pass made UIKit re-lay out visible cells recursively until it asserted (iOS 27.3). A text size, bold text, or size class change runs a pass and applies it at once, before the rows take the new traits (applied later, a row the growing rows push out of view is never reconfigured); each apply's store registration replaces the last; and a page that reads what the list shows does it in `snapshotDidApply()`; a reorder stays in its section (`ListSlot`, `pageItem`); an empty section (no rows, state, header, or footer) is not drawn.
- `ScheduleListViewController` (`Features/Schedules`) uses the kit's cards (`rowStyle` `.card`) with its state row first in the card section, so a failed reload keeps the cards it has. `SchedulesViewController` (the route) embeds it or the calendar and owns bar and composer.
- A section that is not a list of rows (theme gallery cards, icon picker symbols) is laid out by the page through `layoutSection(for:environment:)`, declaring its boundary header item; the kit still fills the heading from `ListSection.header`.
- `inputs(of:)`: the default key differs every pass, so an unkeyed row cannot go stale. Key rows that hold selectable text, an open `UIMenu`, a switch in flight, or a text field; the theme is in the key.
- Colours come from `SettingsStyle` roles, painted through the base's cell provider (keeping the pressed look); a title is never `.label` or a one-off colour.
- One-control cells (index, menu, action, state) paint their own labels under an overlay `SettingsRowButton`, the only accessibility element, carrying the identifier: XCUITest types a `contentConfiguration` cell as a Cell, so `app.buttons[id]` would miss it.
- Row kinds: Navigate `SettingsIndexRowCell`; Choice `settingChoiceRow`/`SettingsMenuRowCell`; Toggle `settingToggleRow` (else `toggleRow`, which the write guard counts); Action `SettingsActionRowCell`; State `SettingsStateRowCell` ("Retry" is the one retry label); Info `content(.info)`. `SettingsSegmentedRowCell` only where the choice reshapes a live preview on the page.
- `.settingsToggle(reusing:)` keeps one `UISwitch` per cell, so a rollback never leaves a replaced switch on screen.

### Scope and saving

Every page declares its default scope; only a section whose scope differs gets its `SettingsScope` sentence (`SettingsScope.footer`, needs `footers: true`). No badges; always "this device".

A single control saves immediately. Save/Cancel drafts only for fields that validate together or heavy saves, and a draft shows why a save was refused. A server save shows the new value disabled in flight, reverts with the reason on failure, and reloads on 409.

### The catalog and the store

- One place declares a setting: anything shared by more than one page or device is a `SettingDeclaration` in `OppiCore/Settings/SettingsCatalog.swift`; `SettingsCatalogTests` keeps ids and storage unique, and a server-backed declaration must match `protocol/settings.json` (`SettingsCatalogContractTests`).
- `SettingStorage` picks the adapter and scope; only `.device` and `.server` have adapters (others read as unavailable). Scope comes from `storage.scope(serverName:workspaceName:)`, never built by hand. A device declaration reuses the existing `AppPreferenceStore` key and default.
- `SettingsStore` alone validates, saves, rolls back, and reloads. A store has one context for life: the device store (`ConnectionCoordinator.deviceSettings`) or one per server (`ConnectionCoordinator.settings(for:)`, made on first use, dropped on removal), so a result lands only in its server's store; the wrong store is an `assertionFailure`. Use the settled value `set`/`reload` return rather than re-reading after an `await`. Side effects live in `afterWrite` (`liveDevice`, `live`, `liveServerAfterWrite`, which also runs after a conflict reload), never in a page. A `revision_conflict` reloads and says so once; an older document is ignored; writes to one route run in order.
- Adapters reach routes through `SettingsServerTransport` (`APIClient+SettingsTransport.swift`), sending only the changed field with `baseRevision`. A page never calls an `APIClient` settings route or writes a settings key.
- The settings-write guard counts `AppPreferences.*.set…(`, `UserDefaults.standard.set(`, `FontPreferences.set…(`, `settingsApiWrites` calls, `toggleRow(`, and `.settingsToggle(` in `Features/**`. It sees calls by name only: review a new wrapper as a write and add a new settings route's method to `settingsApiWrites`.

### Identifiers and words

New rows use `settings|server|workspace.<page>.<row>` on the row button or control, never the cell; pinned ids and naming rules: [Identifier naming](testing/ios-accessibility-testability.md#identifier-naming).

| Thing | Use | Not |
|---|---|---|
| Paired Oppi server | server | host; computer outside setup |
| Machine before pairing | computer (Set Up a Computer) | |
| SSH saved target | host (SSH only) | |
| Network allow-list | Allowed Hosts | host pattern |
| Oppi folder thing | workspace | project (except Pi project settings, Project Trust) |
| This phone or iPad | this device | this iPhone |
| Pi | only for Pi's own files, versions, settings | a synonym for session or agent |
| Model actor, run | agent, session | |
| Skills, Extensions, MCP Servers | those names | Tools list |
| Dictation phrases | Dictation Dictionary | Dictionary |
| Terminal feature | Terminal | SSH Terminal, SSH Hosts |
| Device key | This Device's Key | This Device's SSH Identity |
| Verbs | Remove = unpair; Delete = destroy; Revoke = end a device's access; Forget = drop local trust | Forget This Workspace for a server delete |

## Timeline

- Readers open through `ChatViewController+Timeline.openTimelineReader` as a `.chatReader` route; a locked origin replaces the page with the lock cover. UIKit configures no off-screen cell, so live readers are fed by `ChatTimelineReaderTraces`, one weakly held trace per open reader; rows own no streams, and a row that leaves the timeline settles its reader.
- Replaying the event ring over a busy session: the replayed `agent_start` marks the running tool interrupted and the replayed `tool_start` revives it; canonically finished calls stay finished.

## Syntax grammars

- `tree-sitter-css`, `-javascript`, `-python` and `-yaml` are forks under the project's GitHub account: upstream's `Package.swift` adds `src/scanner.c` only if `FileManager` finds it at manifest cwd, which Xcode SPM misses (link failure). Each fork's `oppi-spm` branch is the upstream release tag plus that one-line fix, tagged `<upstream-tag>-oppi.N`, and `clients/apple/project.yml` pins it exactly. On a new upstream tag, rebase `oppi-spm` onto it and tag `<new-tag>-oppi.1`; drop the fork once upstream fixes the manifest. The weekly dependency check (`scripts/deps-check.ts`) flags a fork whose base tag trails upstream.

## Client boundary rules current code

`server/scripts/check-architecture-boundaries.ts` enforces these in server checks (`--scope all`) and the iOS build phase (`--scope ios`):

- `OppiCore/**` must not import UIKit, AppKit, SwiftUI, ActivityKit, UserNotifications, Speech, AVFoundation, WebKit, or MetricKit; `TimelineReducer.swift` and `DeltaCoalescer.swift` stay platform-neutral.
- `Oppi/Core/Views/**` and `Oppi/Features/Chat/Timeline/**` must not reference `APIClient`, `WebSocketClient`, `ServerConnection`, `ConnectionCoordinator`, `apiClient`, `wsClient`, `SessionStore`, or `WorkspaceStore` (`view-layer-connection-boundary`); they take explicit values (`SessionContentAccess`, icon cache, `openDestination`, `loadOlderPage`) and typed actions, and no forwarding object re-exposes a connection, transport, or store.
- Only `ComposerShared.swift` calls `.stopRecording(`/`.cancelRecording(` (`ios-voice-lifecycle-owner`); it owns keyboard restore, draft rollback, and capture ownership.
- `TimelineReducer.swift` may carry one `cyclomatic_complexity` disable; `ToolPresentationBuilder.swift` and `ToolTimelineRowContent.swift` none (`ios-cyclomatic-disable-budget`).
- `AppleOnDeviceVoiceProvider.swift` calls `setContext(` before `start(inputSequence:` because `SpeechAnalyzer` ignores hints set after analysis starts (`ios-speech-context-before-start`).
- iOS test targets never open files through `#filePath`/`#file`: sim-pool's prefix-mapped cache compiles them to `/^src/...`. Bundle a resource or read `OPPI_SOURCE_ROOT` (`ios-test-no-source-paths`).
- List views read `SessionStore.listProjectionSessions`, never full `SessionStore.sessions` (hot timeline updates change it without changing row data).
- Only `SessionStore` assigns a session's `.status` (`ios-session-status-writer`): rows follow the server's `state` and `session_summary`, never an event.
- `SessionStore`, `WorkspaceStore`, `ServerResourceStore`, and `OppiCore/Stores/**` must not depend on each other; cross-store work belongs in `ServerConnection` or a small service.
- iOS opens go through `AppOpener` (no NotificationCenter open bus). Only the opener waits for App Lock, launch, and server, applies the browser preference, and system-opens URLs; only it and Tailnet authentication present `InAppBrowserPresenter`. Timeline `UITextViewDelegate` conformances implement `primaryActionFor` in the same file.
- Generic extension UI must not branch on tool, extension, status, widget, or display names (including `ExtensionSurfacePanel.swift`); add protocol metadata at the producer.
- A theme token is `ThemeColor` (`UIColor`), so no theme file imports SwiftUI.
- UIKit reads colours from its palette (`palette.ui.*`, `ThemeUIKitPalette` in `Core/Theme/ThemeCatalog.swift`) where it applies its theme, never into a constant; palettes are immutable, so views that re-read in `updateProperties()` repaint on a theme switch. A palette token is already a `UIColor` (`ThemeColor`), so a UIKit call site converts nothing. A translucent colour of its own is `withAlphaComponent`; `multiplyingAlpha` is for a token derived from another token and keeps that token's own alpha.
- Production sources under `Oppi`, `OppiCore`, and `Shared` stay at or under 1,500 lines; bigger files have a budget in `scripts/file-line-budget-baseline.json` that only goes down, and fail once they grow more than 10% past it (`file-line-budget`; tests and the debug harness are reported, not enforced).
- The [structure guard](#structure-guard) and `scripts/screenshot-screen-guard.ts` (every launched `SCREENSHOT_SCREEN` has a preview case) run with this check.
