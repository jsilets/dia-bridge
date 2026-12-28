# Dia internals

These notes record what we measured in Dia 1.63 and how the core finds Dia's private types. The risky tests ran in lab copies of Dia, never in a user's Dia.

## What we measured

- A Dia menu on screen always brings Dia's window to the front. This is AppKit behavior: a plain test app does the same. A menu item run from code shows no menu.
- Popovers, such as the icon picker, do not bring the window to the front.
- Dia's sidebar ignores background left clicks. It accepts a background right-click on a group header.
- Dia 1.63 draws the sidebar as one flat collection view. An open group is one tall cell, and its tabs are cells laid over it. Only rows on screen have views.
- Dia builds a group's menu in `rightMouseDown:` and shows it at once. A tab row's `rightMouseDown:` shows a real menu through AppKit's own path, so the core never sends one to a tab row.
- A menu item holds its menu weakly. The menu must stay alive while the item runs, or the run does nothing.
- SwiftUI builds the accessibility elements of a hosting view only when the view's `accessibilityEnabled` flag is on. An outside accessibility client turns it on. In a freshly launched Dia the icon picker has no buttons for the core to find. The core sets the flag on the picker's own hosting views, so no outside client is necessary.
- `chrome.tabGroups` is flat. It cannot nest groups or set an icon ("Unexpected property: 'icon'").
- Dia fires no `chrome.tabGroups.onRemoved` when a group goes away, for example by "Separate Tabs" or an ungroup.
- A Chromium window with no Dia window (0 by 0, left by a tab that Dia dropped) makes `tabGroups.query({})` and `tabGroups.get` hang. `tabGroups.query({windowId})` for a real window answers. Measured in the lab, 2026-12-24.

## Spaces and tab identity

- Dia's scripting model lists every tab in every space with a stable id. In-process, the tweak reads it through `NSApp.appleScriptWindows`, `appleScriptProfiles` and `appleScriptTabs`. The extension sees only loaded tabs: 8 of 135 in one test.
- An agent can read and click a loaded tab in another space while the user stays in their own space.
- The scripting `move` command moves a tab to another space without a space switch. The tab gets a new id, and it is asleep afterward.
- `make new tab` in another space switches the window to that space.
- `focus` brings Dia's window to the front. Dia's own definition says so: "bringing its window forward if needed". Never use it, except for a handoff.
- Setting a sleeping tab's `URL` from a script does nothing. `execute` needs the `--enable-applescript-javascript` launch flag.
- Each Dia space uses one Chromium profile, and several spaces can share one profile. The extension runs in every profile.
- Each Dia window keeps its own tab list per space. A cross-window `move` fails with "Dia couldn't move the tab to the requested profile".
- A Chromium tab id links to Dia's tab id exactly. Each content pane of a Dia tab has a `tabSessionID`, and it equals the extension's `chrome.tabs` id. Measured in lab2 on 4 of 4 tabs: 2 in the shown space, 1 woken in a hidden space, and 1 new in a hidden space. The pane id also equals the `contentID` that `tabstate` reports.
- The core command `diatab {chromeTabId}` uses that link. It asks every controller of every window for each tab that the scripting model lists, drawn or not, with `TabQueryUtilities._tab`. It reads typed fields only and destroys each `TabModel` copy. It works outside the lab when the `findtab` probe passes (see [Dia updates](#dia-updates)). The daemon finds rows only this way: no URL match and no title. A row command (`nest`, `run`, `items`, `icon`, `iconnames`) gets `id:<Dia tab id>`. When `diatab` finds no tab, the daemon refuses.
- A wake by a short space switch in your window does not pass. Measured: it showed the other space for about 300 ms and brought Dia to the front, also with screen updates disabled.

How `open_in_space` works:

1. `space_tabs` reads the scripting model. It gives each tab's Dia id, space and url. Titles come only when asked.
2. With `diaTabId`, the agent gets your own tab, in any space. When the tab's content pane already has a `tabSessionID` and the extension knows that tab, the agent uses it. A sleeping tab wakes in place through Dia's own tab store, with no space switch:
   1. `bgtab` makes a carrier tab with the same URL, with `.loadInBackground`, next to the tab. Dia loads its page, also in a hidden space.
   2. The daemon waits until the carrier's pane has a `tabSessionID` that the extension knows (at most 10 s).
   3. `movecontent` moves that pane into your tab, and closes the carrier through `_closeTabs` in the same main-queue turn. The space keeps one row and its selection.
   4. `closepanes` closes the old sleeping pane with `.preserve`. `flushtabs` writes the change.
   The tab keeps its Dia id and its place. The returned `tabId` is the pane's `tabSessionID`.
3. With `space` and `url`, the agent makes a new tab. In the space that your window shows, the extension makes it in the agent's group. In another space, `bgtab` makes Dia's own background tab at the end of that space's Recents. That tab gets no Chrome group: Dia keeps Chrome groups in the shown space, so `tabs.group` moves a tab out of a hidden space (measured on Dia 1.63). For the same reason, your own tab in a hidden space stays out of any group while an agent works in it.
   The core picks the window by `window` (from `spacetabs`) and the profile's controller by `forTab` (a tab that the controller holds). A space with no tab fails, because the daemon cannot find its controller.
4. With `background`, the page opens in the hidden agent window instead. That window is a real Dia window, kept at alpha 0, behind all windows, and deaf to the mouse. Pinned tabs and favorites show in it too, so an agent can load one there, and your click takes over the live page.

The earlier "covered switch" showed the other space under a still picture of your window. It was a screen trick and not a real load, so the code is removed.

## What makes Dia load a page (lab results)

The risky tests run in a second Dia copy, the lab, never in your Dia. See "The lab" below.

- Dia loads a sleeping tab with `-[ArcBrowser createWebContents:]`, from a Swift task. The call carries no tab id. Swift attaches the page to the tab later.
- A new Chromium tab, from the extension or from `createWebContents:` plus Dia's own `browser:didCreateNewWebContents:isActive:`, reaches the same hook in both cases. Dia adds it to the shown space. For a space that the window does not show, Dia drops it: the page stays alive, but no tab row holds it. Measured in the lab, 2026-12-23.
- That hook only puts an event on an internal Swift event stream. The code that picks the space reads that stream.
- The scripting `focus` calls `AppleScriptController` with a window id and a tab id. A tab id from another window does nothing.
- Dia's own agent tools (`browser_use`, `read_tabs`) work only in "this session's window and browser context", per their schema.

So a sleeping tab, or a new tab, in a space that your window does not show needs a call into Dia's Swift code (`ADKClient.ensureWebContentsCreated`, `BrowserUtilities.restoreWebContent`). That work is open.

## The lab

`~/DiaLab/Dia.app` is a clone of the patched Dia with the bundle id `company.thebrowser.dia.lab`, signed ad hoc. It runs with its own home (`CFFIXED_USER_HOME`), its own profile folder, `--use-mock-keychain`, the tweak switches in `com.diapatches.lab`, and its own daemon on port 8766. The core commands `labquiet` and `labdo` work only when the bundle id ends in `.lab`. `labquiet` keeps every lab window at alpha 0 and stops the lab Dia from activating.

Pinned tabs and favorites belong to the space and show in every window. Everyday tabs belong to one window. Dia's tab menu item "Pin" makes a favorite.

The agent window and a relaunch: Dia restores the agent window at relaunch as a plain visible window. The core keeps the window's identifier in `agent-window.txt`, hides that window when it loads, and closes it before Dia quits.

Start the lab with `open -n -g` and these environment values: `HOME` and `CFFIXED_USER_HOME` set to `~/DiaLab/home`, `DIATWEAKS_DOMAIN=com.diapatches.lab`, and `DIAPATCH_FORCE_INIT=1`. Without `DIAPATCH_FORCE_INIT`, DiaTweaks skips any bundle id other than Dia's own, and AgentHost does not load. Do not set `DIAPATCH_HOME`: with it, AgentHost does not load either. Pass `--user-data-dir`, `--use-mock-keychain` and `--enable-applescript-javascript` as arguments. DiaTweaks keeps its safe-mode state next to its dylib, so the lab and the real Dia share `safe-mode.plist`.

A lab started with `open -j` is a hidden app, and Dia then lists no windows. Send `labquiet` with `unhide: true`: the lab app unhides without activation, and every window stays at alpha 0.

The lab-only core command `panesnap {tab, path, background?, raw?}` renders the content pane with the agent hand, without a screen capture. Chromium draws the web page outside AppKit, so the render shows no page: give a page screenshot as `background`.

The lab extension must point at port 8766 in both `sw-<version>.js` and `manifest.json`.

## A new extension version needs a new worker file name

Dia keeps running the service worker script it registered for a URL. A new extension version with the same script URL does not replace it, and Dia relaunches do not help. Measured in the lab, with a fresh profile: 1.1.0 ran, then the 1.2.0 files went in as `sw.js`, and two relaunches still ran the 1.1.0 code. Dia stored no new script, and `service_worker_registration_info.version` in `Secure Preferences` stayed at 1.1.0. The same 1.2.0 code under a new file name ran at the first relaunch.

The pref decides only whether Dia registers at all. Dia registers when the pref differs from the manifest version. Dia writes the pref only at a first registration, so it stayed at 1.1.0 while the 1.2.0 code ran. A profile whose pref already equals the manifest version registers nothing. Measured in the lab: such a profile ran no worker at all, and a version change made it register at the next launch.

So the worker is `extension/sw-<version>.js`, and the manifest names it. A test checks that the file name, the manifest version and `VERSION` agree. Bump all three together. Do not delete the profile's `Service Worker` folder to fix a stale worker.

A worker that calls `self.registration.update()` itself stops in Dia and does not start again (measured), so the worker does not check for updates on its own.

An unencodable reply (an `NSUUID`, an `ArcSessionID`) once crashed Dia, because `NSJSONSerialization` throws and Dia aborts on an uncaught exception. The core now converts every reply to plain JSON. The host checks the reply too, from host 0.5.

## The second lab (lab2) and the hidden-space results, 2026-12-24

`~/DiaLab2/Dia.app` is a second lab, separate from `~/DiaLab`. Its bundle id is `company.thebrowser.dia.lab2`, its home is `~/DiaLab2/home`, and its daemon listens on port 8767. The scripts are in `tools/lab2/`. The scripts use only lab2. `tools/readme-scene/stage` puts lab2 into the state of the README pictures.

How lab2 starts with nothing on screen:

- `tools/labguard.m` is a small dylib that `DYLD_INSERT_LIBRARIES` loads first. It keeps every window at alpha 0, blocks activation, and forces the accessory policy. It acts only for a bundle id that starts with `company.thebrowser.dia.lab`.
- `tools/lab2/launch.sh` starts the app with `open -g`. A plain exec from a shell made the test app the front app, even with the guard.
- `tools/labwatch.swift` prints the front app and every visible lab2 window. Each lab2 launch and test printed `seen=0`, and the front app never became lab2.
- DiaTweaks runs only for the bundle id `company.thebrowser.dia` unless `DIAPATCH_FORCE_INIT=1` is set.
- DiaTweaks keeps its crash state (`safe-mode.plist`) next to `DiaPatches.dylib`. That folder is shared with the real Dia. So lab2 loads its own copy, `~/DiaLab2/DiaPatches/DiaPatches.dylib`, through `install_name_tool -change`.
- After a crash, the next launch waits on a hidden Sentry alert. Set `crashedLastLaunch` to false in `home/Library/Caches/SentryCrash/Dia/Data/CrashState.json` before you relaunch.
- At each lab2 launch, Dia makes a new window and Chromium restores the old window of each profile with size 0. No Dia window owns that window. While it is open, every `tabGroups` call in that profile never returns, so `tab_open` and `groups_list` time out. `tools/lab2/launch.sh` removes Chromium's saved session (`Sessions`) before the launch, so Chromium restores nothing. Measured on 2026-12-28: `tabGroups.query` took 30 s (timeout) with such a window and 0 s without it. The real Dia did not show this after a relaunch.
- Quit lab2 with `tools/lab2/quit`. It asks the core to quit Dia cleanly.
- With `--use-mock-keychain`, Dia cannot read its encrypted tab store after a relaunch, so every tab is lost. `tools/lab2/setup-tabs` makes the test tabs again: 4 tabs in the shown space, then the scripting `move` puts 3 in the other space, where they sleep.
- The core accepts the `.lab2` bundle id (`DPIsLab()`).

Native entry points found (Dia 1.63, unslid addresses):

- The live `ADKClient` struct (2192 bytes of closures) sits in the shared `Dependencies.CachedValues` cache (`ApplicationController.integrator` + 16). Dia strips the Dependencies symbols, so the core reads the cache directly (`DPLabCachedDependency`).
- `ADKClient._ensureWebContentsCreated` is at offset 176. Its type is `(WebContentFrameIdentifier, WindowID, BrowserContextID, TabSessionID?, WebContentConfiguration) -> AnyPublisher<WebContentCreationResult, Never>`. The live closure is `0x108270590` with an `ADKClientLive` context. Registers: x0,x1 frame id String; x2,x3 window id String; x4 pointer to a 40-byte `BrowserContextID`; x5 session id and w6 its nil tag; x7 pointer to a 36-byte `WebContentConfiguration`; x20 the context.
- The publisher is `Deferred<Future>`, so nothing happens until a subscriber comes. The core subscribes with Combine's own `sink` (`DPSinkCreationResult`).
- `allBrowserContextIDs` gives the 40-byte context ids. A named profile holds its folder name and id; Default holds zeros.
- `getWebContents(frame)` gives the `ArcWebContents`. Its `navigationController` answers `load:initiatorOrigin:`.
- `TabQueryUtilities._tab` (offset 144) reads a `TabModel`. `Identifier<TabModel>` wraps a String, not a UUID: a UUID passed as two words crashed lab2 in `String.hash`.
- Each `WindowBrowserContextController` (one for each space context of a window, also for a hidden space) holds `tabQueryUtilities`, `tabStoreUtilities` (with `_createTab(TabModel, InsertionLocation)`), `contentPaneControllers` and `contentTabBindingControllers`. A hidden space has no content pane controllers.

Goal 2, a new tab with a real Recents row in a hidden space: works.

- The lab command `createtab` calls `TabStoreUtilities._createTab` (offset 16) on the hidden space's `WindowBrowserContextController`. It gives a `TabModel` with new String ids, and an `InsertionLocation` of `.container(.window(spaceID, windowID))` at `.fromStart(index)`. Both go by pointer (x0, x1), with the closure context in x20.
- Dia adds the tab to the Recents of the hidden space. The space stays hidden, and `labwatch` printed `seen=0`. Dia's own `_tab` query returns the new model.
- Dia builds row views only for the shown space. To make a PNG, the lab showed Second in the invisible lab window (alpha 0) and drew the tab strip with `cacheDisplayInRect`. The new tab is the first row. This step is verification only.
- `URL._unconditionallyBridgeFromObjectiveC` returns the URL (object, `_URLProtocol` witness table) through an indirect result in x8. A plain C call let it write through a random x8, and lab2 crashed later in unrelated code. Use `DPSwiftURL`.

Goal 1, load a sleeping tab of a hidden space in place: works.

- `WindowTabUtilities._createTab(TabCreationOptions)` (offset 80) with `selectionOptions = .loadInBackground` and a `location` in the hidden space makes a new tab. Dia makes a content pane controller for it in the hidden space's controller and loads the page. The space stays hidden. The pane's `tabSessionID` is the loaded Chromium tab.
- The lab gets `WindowTabUtilities` through the controller's `_windowTabUtilities` (`DynamicDependency`): its `accessor` takes the controller's `dynamicDependencyProvider` as a class-bound existential. The core reads the protocol descriptor from the existential metadata and gets the witness table with `swift_conformsToProtocol`.
- `tools/lab2/wake-hidden TAB_ID` then puts that page in the sleeping tab. `TabStoreUtilities._moveContent` (offset 128) moves the loaded pane into the sleeping tab. In the same main-queue turn, `WindowTabUtilities._closeTabs` (offset 160, `.close`) closes the emptied carrier tab. Then `WindowTabUtilities._closeContentPanes` (offset 208, `.preserve`, `.programmatic`) closes the old sleeping pane.
- Result: the tab keeps its id and its place, and has one pane with the live session and the page title. The hidden controller holds the content pane controller. When the space shows, Dia uses that page and does not make a new one. `labwatch` printed `seen=0` for each step.
- `.loadInBackground` makes the carrier tab the selected tab of the hidden space. In the first version, Dia removed the empty carrier tab at the store level, and the space then showed it as an extra "Untitled" row. The carrier tab is still in the store right after the move. So `_closeTabs` can close it through the window, and Dia then updates the selection. `tools/lab2/showcheck` renders the space after it shows: no extra row.

Persistence after a lab relaunch: the tabs survive in Dia's tab store.

- The mock keychain does not block it. Dia opens the same `tabs.db` at each launch and writes to it.
- Each lab2 launch makes a new window id and does not restore the old window. Every tab is in a `.window(spaceID, windowID)` container, so the old tabs stay in the store under the old window id. This is true for Dia's own tabs too.
- After a clean quit and a relaunch, `storewindows` lists the 5 tab ids of the old window. `tabpanes` reads the woken tab with its pane and title, and the `createtab` tab with its pane.
- `moveitems` (`TabStoreUtilities._moveItems`, offset 96) moves those tabs into the space of the new window. The render shows them with no extra row.
- The live page of a woken tab does not survive a relaunch. The tab keeps its stored title and sleeps, as Dia's own tabs do.

## Dia updates

Dia updates often, and the core uses Dia's private Swift types. The core does not check the Dia version, and it has no fixed offsets. It probes each feature at first use instead.

- Each feature names the fields it needs by owner type, field name and exact Swift type. An example is `W._dismissTab` with type `@Swift.MainActor @Sendable (ARCFoundationBase.Identifier<TabModels.TabModel>) -> ()`.
- The core finds each field in Swift's reflection metadata, checks the type, and keeps the offset. A field that moves in a Dia update is found at its new offset.
- Some values the core builds or reads by hand, such as an enum tag or the `InsertionLocation` of a new tab. For those, the core also compares a hash of the type's layout with the hash it was tested on (`DPLayoutFingerprints` in `core/Core.m`).
- A feature with any miss turns off alone. Its command fails with an error that names the miss. The other features keep working.

To see the state, ask the core or the MCP `status` tool:

```sh
printf '{"cmd":"capabilities"}\n' | nc -U -w 5 ~/Library/Application\ Support/dia-browser-use/host.sock
```

When a Dia update turns a feature off:

1. Run `{"cmd":"capabilities","layouts":true}` for the new hashes, and `{"cmd":"capabilities","layout":"<key>"}` for the text that a hash covers.
2. Compare the text with the old Dia to see what changed. Fix the code if a field or case that the core writes moved.
3. Test the feature in the lab Dia. Then record the new hash in `DPLayoutFingerprints`.
