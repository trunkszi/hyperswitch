import AppKit
import CoreGraphics
import Foundation
import Observation

/// The switcher's session state machine.
///
/// One session runs from the hotkey going down to the modifier coming up. Everything that
/// makes that feel instant lives here, and all of it exists because of one measurement:
/// enumerating windows is asynchronous (an actor hop plus `CGWindowListCopyWindowInfo`),
/// while the user's second Tab can arrive within a few milliseconds of the first.
///
/// So the session is split in two. **Selection advances immediately**, against an offset
/// that is allowed to be out of range because nothing knows the range yet; the window list
/// is folded in when it lands and the offset is wrapped into it then. And **presentation is
/// delayed** by the user's chosen number of milliseconds, so releasing the modifier inside
/// that window is a "quick switch" that acts without ever drawing anything — which is the
/// entire meaning of the original's `window_switcher_delay = 80`.
///
/// Every asynchronous continuation is guarded by `session`, a counter bumped on both
/// `begin` and end. A capture, a window query or an auto-activation belonging to a session
/// the user has already left must not touch the model, and comparing tokens is cheaper and
/// harder to get wrong than trying to cancel every task individually.
@MainActor
final class SwitcherController {
    static let shared = SwitcherController()

    /// One model for the app's lifetime; sessions reset it rather than replace it, so the
    /// panel's hosting view never has to be rebuilt.
    let model = SwitcherModel()

    private lazy var panel = SwitcherPanel(model: model)

    private(set) var isActive = false
    private(set) var activeModifier: ModifierCombo = []

    private var session = 0

    /// When the previous session ended, for the app switcher's first/subsequent delays.
    private var lastSessionEnded: Date?

    /// The screen this session is drawn on. Resolved once at `begin`, because the
    /// preference can name "the screen with the mouse" and the pointer must not be able to
    /// move the panel out from under itself mid-session.
    private var currentScreen: NSScreen?

    /// True once the window row's contents are known. Until then `step` accumulates into
    /// `pendingOffset` instead of moving a selection through an array that is still empty.
    private var windowsLoaded = false
    private var pendingOffset = 0

    /// The unfiltered window set for the current row/session.
    private var sourceWindows: [WindowInfo] = []
    /// The app switcher's all-window search source. Kept separate so clearing a query can
    /// restore the selected application's ordinary preview row without another query.
    private var searchWindows: [WindowInfo] = []
    private var interaction = SwitcherInteractionState()
    private var quitConfirmation = QuitConfirmationState()
    private var searchSourceLoaded = false

    /// True between a `relayout()` request and the coalesced pass that satisfies it.
    private var relayoutScheduled = false

    /// Whether *this* session has drawn the panel yet.
    ///
    /// Deliberately not `panel.isVisible`: the previous session's 0.12 s fade leaves that
    /// true, so a new session whose window list happened to arrive early would relayout —
    /// and therefore order the panel back in — before its own activation delay had run,
    /// making every quick switch that followed another one flash a panel it never asked
    /// for. It also stops a late relayout resurrecting a panel that is on its way out.
    private var hasPresented = false

    /// Enough to re-run this session's window query after the session has ended.
    ///
    /// The quick switch — press and release inside the activation delay, which at the
    /// shipping 80 ms is the *common* case rather than an edge one — commits before the
    /// list has arrived. Without these, `commit` found an empty array and did nothing at
    /// all: measured, a 250 ms press left the front window exactly where it was.
    private var pendingQuery: WindowQuery?
    private var pendingPID: pid_t?

    private var showTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var autoActivateTask: Task<Void, Never>?
    private var hintTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var searchApplyTask: Task<Void, Never>?
    private var quitConfirmationTask: Task<Void, Never>?

    private let committer = WindowCommitter()
    private let watchdog = SessionWatchdog()
    private lazy var hover = HoverPreview(model: model)

    private var spaceObserver: (any NSObjectProtocol)?

    /// Watches for a click anywhere outside the panel while the session is latched.
    ///
    /// A latched session has, by design, no modifier whose release can end it, and the
    /// event tap goes on swallowing every key for as long as it is open. Its exits were
    /// Escape, Return, a Space change and the 60 s idle backstop — none of which is what
    /// a person does when they simply walk away from the panel and click into another
    /// application, or into the Dock. The panel then sat there and ate everything they
    /// typed for up to a minute.
    ///
    /// A global monitor is exactly the right shape: it is told about events bound for
    /// *other* processes only, so a click on one of our own cards — which is how the
    /// pointer picks a window — never reaches it. Only while latched, because an unlatched
    /// session is held open by a modifier the user is pressing and ends when they let go.
    ///
    /// Clicks rather than activation changes: this app's own actions activate other
    /// applications mid-session — the auto-activate preview, quitting the selected
    /// application — and reacting to those would close the panel under the very key that
    /// was meant to keep it open.
    private var outsideClickMonitor: Any?

    private init() {
        // Mission Control and a Space switch both end the session outright rather than
        // committing it: we may have missed keystrokes in between, and raising a window
        // the user did not choose is worse than doing nothing.
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                guard SwitcherController.shared.isActive else { return }
                Log.switcher.debug("space changed while a session was open; cancelling")
                SwitcherController.shared.cancel()
            }
        }
    }

    var isLatched: Bool { interaction.isLatched }
    var isSearching: Bool { interaction.isSearching }

    // MARK: - Session

    /// Starts a session. Returns immediately; the panel appears later, or never.
    func begin(mode: SwitcherMode, modifier: ModifierCombo, backwards: Bool) {
        // Two hotkeys can overlap — ⌥Tab held while ⌘Tab is pressed. Retiring the old
        // session rather than ignoring the new one keeps the panel showing whatever the
        // user last asked for, and `.none` because a fade between two live sessions reads
        // as a glitch rather than as an animation.
        if isActive { endSession(animation: .none) }

        session &+= 1
        committer.sessionDidBegin()
        let token = session
        isActive = true
        activeModifier = modifier
        windowsLoaded = false
        hasPresented = false
        sourceWindows = []
        searchWindows = []
        interaction.reset()
        quitConfirmation.reset()
        searchSourceLoaded = mode != .appSwitcher

        // No display at all — a clamshell closing mid-hotkey, a dock dropping out, screen
        // sharing tearing down. There is nowhere to draw and nothing to switch between, so
        // the session is abandoned rather than started against a fabricated screen. It
        // must also not be left half-open: `isActive` is already true by this point and
        // would otherwise have the event tap swallowing every key.
        guard let screen = Preferences.shared.switcherScreen.screen else {
            Log.switcher.error("no screen available; abandoning the session")
            isActive = false
            activeModifier = []
            return
        }
        currentScreen = screen

        model.reset()
        model.mode = mode
        model.appearance = SwitcherAppearance.current(screen: screen)

        switch mode {
        case .appSwitcher:
            beginAppSwitcher(token: token, backwards: backwards, screen: screen)
        case .allWindows, .currentApp:
            beginWindowSwitcher(mode: mode, token: token, backwards: backwards, screen: screen)
        }

        scheduleShow(mode: mode, token: token)
        scheduleAutoActivate()
        hover.begin(on: screen,
                    onInteraction: { [self] in noteInteraction() },
                    onResize: { [self] in relayout() })
        startWatchdog()
        publishHotKeyState()

        Log.switcher.debug("begin mode=\(mode.rawValue, privacy: .public) backwards=\(backwards)")
    }

    private func beginWindowSwitcher(mode: SwitcherMode,
                                     token: Int,
                                     backwards: Bool,
                                     screen: NSScreen) {
        model.focusRow = .windows

        // The advance happens now, on the keypress, not when the list arrives. Index 1 is
        // "the window after the frontmost one", which is what a single Tab means; -1 wraps
        // to the last once the count is known.
        pendingOffset = backwards ? -1 : 1
        model.selectedWindow = pendingOffset

        let query = WindowQuery.current(screen: screen)
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier

        // There is no current application to ask about. `frontmostApplication` is
        // documented to go nil while the front application terminates and nothing has
        // replaced it yet, so ⌘Q followed immediately by ⌥` lands in exactly that gap.
        //
        // Leaving `pendingQuery` set here is what made that gap dangerous: it handed
        // `commit`'s unresolved branch a non-nil query with a nil pid, and that pair is
        // precisely how `.allWindows` is encoded. The release then resolved the offset
        // against *every window on the system* and raised one the user had never seen,
        // under a panel that was reading "No Windows". Clearing both is the same rule
        // `loadWindowsForSelectedApp` already applies to an empty row.
        guard mode != .currentApp || frontmost != nil else {
            Log.switcher.debug("current-app switcher: no frontmost application")
            pendingQuery = nil
            pendingPID = nil
            // Known-empty rather than still loading, so `commit` takes the resolved path
            // and finds nothing to raise. It changes nothing on screen: `windowsLoaded` is
            // private to the controller and the panel draws its empty row off
            // `model.windows` either way.
            windowsLoaded = true
            loadTask?.cancel(); loadTask = nil
            return
        }

        // nil means "every window on the system", which is what `.allWindows` wants. The
        // load below branches on this same value rather than on `mode`, so what was stored
        // for `commit` and what was actually enumerated cannot drift apart.
        let pid: pid_t? = mode == .currentApp ? frontmost : nil
        pendingQuery = query
        pendingPID = pid

        loadTask?.cancel()
        loadTask = Task {
            let windows: [WindowInfo]
            if let pid {
                windows = await WindowIndex.shared.windows(forPID: pid, query)
            } else {
                windows = await WindowIndex.shared.allWindows(query)
            }
            guard !Task.isCancelled, self.session == token, self.isActive else { return }
            self.adopt(windows: windows)
        }
    }

    private func beginAppSwitcher(token: Int, backwards: Bool, screen: NSScreen) {
        // The application row is available synchronously — `AppList` keeps it in MRU order
        // from workspace notifications — so ⌘Tab draws its top row with no latency at all
        // and only the previews below it wait on anything.
        let apps = AppList.shared.switcherApps()
        model.apps = apps
        model.focusRow = .apps
        model.selectedApp = apps.isEmpty
            ? -1
            : (backwards ? apps.count - 1 : min(1, apps.count - 1))

        let query = WindowQuery.current(screen: screen)
        Task {
            let counts = await WindowIndex.shared.windowCounts(query)
            guard self.session == token, self.isActive else { return }
            // `switcherApps()` cannot know the counts: they depend on the include-other-
            // Spaces / other-screens preferences, which are a window-index question.
            self.model.apps = self.model.apps.map { entry in
                AppEntry(pid: entry.pid,
                         name: entry.name,
                         bundleIdentifier: entry.bundleIdentifier,
                         windowCount: counts[entry.pid] ?? 0)
            }
        }

        loadWindowsForSelectedApp(token: token)
    }

    // MARK: - Content

    /// Folds a freshly enumerated window list into the model and resolves the selection
    /// that was made before the list existed.
    private func adopt(windows: [WindowInfo]) {
        sourceWindows = windows
        let candidates = interaction.isSearching
            && model.mode == .appSwitcher
            && searchSourceLoaded
            ? searchWindows
            : windows
        let visible = interaction.isSearching
            ? SwitcherSearch.filter(candidates, query: interaction.query)
            : windows
        model.windows = visible
        model.selectedWindow = wrappedIndex(pendingOffset, count: visible.count)
        windowsLoaded = true
        refreshDerivedContent()

        // `hasPresented`, not `panel.isVisible`: the latter is still true throughout the
        // previous session's fade, and capturing plus relaying out then would put the
        // panel on screen ahead of this session's activation delay — the delay whose
        // whole purpose is that a quick switch draws nothing at all.
        if hasPresented {
            captureThumbnails()
            relayout()
        }
    }

    /// Refills the lower row with the currently selected application's windows.
    ///
    /// Runs on every move along the application row: the row *is* "the selected app's
    /// windows", so keeping a previous app's previews under a new icon would be a lie.
    private func loadWindowsForSelectedApp(token: Int) {
        // Every move along the application row starts the lower row over at its first
        // window, so ↓ always lands on something predictable.
        pendingOffset = 0

        guard let app = model.selectedAppEntry else {
            sourceWindows = []
            model.windows = []
            model.selectedWindow = -1
            refreshDerivedContent()
            windowsLoaded = true
            // Nothing for `commit` to re-run: this row is known to be empty, and leaving a
            // previous application's pid behind would have it resolve against that.
            pendingQuery = nil
            pendingPID = nil
            return
        }

        windowsLoaded = false
        // `currentScreen` was pinned at `begin`, which refuses to start without one, so
        // this can only be nil for a session that no longer exists.
        guard let screen = currentScreen else { return }
        let query = WindowQuery.current(screen: screen)

        // What `commit` re-runs when the modifier is released before this lands. ⌘Tab
        // never recorded them, so a release taken while the row was still refilling fell
        // back to `model.selectedWindowInfo` — which at that instant still holds the
        // *previous* application's windows, and raised one of those instead.
        pendingQuery = query
        pendingPID = app.pid

        loadTask?.cancel()
        loadTask = Task {
            let windows = await WindowIndex.shared.windows(forPID: app.pid, query)
            guard !Task.isCancelled, self.session == token, self.isActive,
                  self.model.selectedAppEntry?.pid == app.pid
            else { return }
            self.adopt(windows: windows)
        }
    }

    private func captureThumbnails() {
        let range = model.visibleWindowRange.clamped(to: model.windows.indices)
        let windows = Array(model.windows[range])
        guard !windows.isEmpty else { return }

        let token = session
        // Points to pixels for the display the panel is actually on. On a mixed-density
        // setup — a Retina laptop beside a 1× external — using the wrong screen's scale
        // gives either a soft thumbnail or twice the pixels needed.
        let scale = (currentScreen ?? NSScreen.main)?.backingScaleFactor ?? 2
        let width = model.appearance.thumbnailWidth * scale
        let quality = Preferences.shared.thumbnailQuality

        thumbnailTask?.cancel()
        thumbnailTask = Task { [self] in
            await ThumbnailEngine.shared.capture(windows, targetWidth: width, quality: quality) { id, thumbnail in
                // `onReady` is called from the capture actor, four captures in flight, and
                // is deliberately not isolated — hopping here is what keeps the model
                // single-threaded while tiles still fill in one by one instead of all at
                // the end.
                Task { @MainActor in
                    guard self.session == token,
                          self.model.windows.contains(where: { $0.id == id })
                    else { return }
                    self.model.thumbnails[id] = thumbnail
                }
            }
        }
    }

    // MARK: - Presentation

    private func scheduleShow(mode: SwitcherMode, token: Int) {
        let delay = displayDelay(for: mode)

        showTask?.cancel()
        showTask = Task {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            // Released inside the delay: the session is already over and this is exactly
            // the quick switch the delay exists to allow. Drawing now would flash a panel
            // after the switch has happened.
            guard !Task.isCancelled, self.session == token, self.isActive else { return }
            self.present()
        }
    }

    private func displayDelay(for mode: SwitcherMode) -> Int {
        let preferences = Preferences.shared
        guard mode == .appSwitcher else {
            return max(0, preferences.windowSwitcherDelay)
        }
        // "Subsequent" means the user is evidently browsing rather than flicking between
        // two applications. 1.5 s is the same window the original used to decide that.
        let recent = lastSessionEnded.map { Date().timeIntervalSince($0) < 1.5 } ?? false
        return max(0, recent ? preferences.appSwitcherDelaySubsequent
                             : preferences.appSwitcherDelayFirst)
    }

    // MARK: - Watchdog

    private func startWatchdog() {
        watchdog.start(
            observe: { [self] in
                hover.releasePointerIfMoved()
                return .init(isLatched: isLatched, modifier: activeModifier,
                             isPanelVisible: panel.isVisible)
            },
            // Cancel rather than commit: whatever swallowed the release may have swallowed
            // keystrokes too, so the selection is not reliably the one the user last chose.
            onEnd: { [self] in cancel() }
        )
    }

    private func noteInteraction() { watchdog.noteInteraction() }

    private func present() {
        guard let screen = currentScreen else { return }
        hasPresented = true
        model.isVisible = true
        interaction.markPresented(at: ProcessInfo.processInfo.systemUptime)
        projectInteractionState()
        scheduleUsageHints(token: session)
        refreshDerivedContent()
        panel.show(on: screen)
        captureThumbnails()
    }

    /// Re-measures and re-centres the panel after the content changed shape — a window
    /// closed out of the row, a different application selected, the full-size preview
    /// appearing. Without it the panel keeps its old frame and the content is either
    /// clipped or floating in a hole.
    ///
    /// Gated on `hasPresented` and not on `panel.isVisible` alone, because `show(on:)`
    /// supersedes a hide that is still fading: a relayout arriving from a session that has
    /// not presented — or after this one ended — would order the dying panel back in at
    /// full opacity, and nothing left in the system would ever take it down again.
    /// Coalesced to one per run-loop turn.
    ///
    /// A single `step` asks for three: `keyboardTookOver` drops the preview, then
    /// `selectionDidChange` moves the highlight, then the window list lands in `adopt`.
    /// Each one used to run a full synchronous `layoutSubtreeIfNeeded` + `fittingSize`
    /// through `SwitcherPanel.show`, so holding Tab down paid for the panel's entire layout
    /// three times per keystroke — with an ~8 MB preview image in the tree for two of them.
    ///
    /// Deferring is safe because the alternative is not "the panel updates sooner", it is
    /// "the panel is measured against a model that is about to change again". The first
    /// appearance is unaffected: `present()` calls `panel.show` directly.
    private func relayout() {
        guard hasPresented, panel.isVisible, currentScreen != nil else { return }
        guard !relayoutScheduled else { return }
        relayoutScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.relayoutScheduled = false
                // Re-checked rather than captured: between scheduling and running, the
                // session can have ended and the panel started fading. Ordering it back in
                // here is the "permanently visible, permanently unresponsive rectangle"
                // that `hasPresented` exists to prevent.
                guard self.hasPresented, self.panel.isVisible,
                      let screen = self.currentScreen else { return }
                self.panel.show(on: screen)
            }
        }
    }

    // MARK: - Interaction features

    /// Mirrors the pure interaction reducer into observable view state.
    private func projectInteractionState() {
        model.isLatched = interaction.isLatched
        model.isSearching = interaction.isSearching
        model.query = interaction.query
        model.showsUsageHints = interaction.showsUsageHints
    }

    private func scheduleUsageHints(token: Int) {
        hintTask?.cancel()
        guard model.appearance.showUsageHints else { return }
        hintTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, self.session == token, self.isActive,
                  self.hasPresented else { return }
            self.interaction.refreshHints(
                at: ProcessInfo.processInfo.systemUptime,
                enabled: self.model.appearance.showUsageHints
            )
            self.projectInteractionState()
            self.relayout()
        }
    }

    /// Recomputes only what the current panel frame draws.
    private func refreshDerivedContent() {
        let count = model.windows.count
        let capacity = model.appearance.visibleWindowCapacity
        if model.appearance.keepSelectionCentered {
            model.visibleWindowRange = CenteredSlice.range(
                count: count,
                selected: model.selectedWindow,
                capacity: capacity
            )
        } else if count > 0 {
            let selected = min(max(model.selectedWindow, 0), count - 1)
            let pageStart = (selected / capacity) * capacity
            model.visibleWindowRange = pageStart..<min(pageStart + capacity, count)
        } else {
            model.visibleWindowRange = 0..<0
        }

        let range = model.visibleWindowRange.clamped(to: model.windows.indices)
        let visible = Array(model.windows[range])
        let shouldGroup = model.appearance.groupLongLists
            && !interaction.isSearching
            && model.windows.count >= model.appearance.searchThreshold
        model.windowGroups = WindowGrouping.groups(
            visible,
            threshold: shouldGroup ? 1 : .max
        )
    }

    @discardableResult
    func toggleLatch() -> Bool {
        guard isActive else { return false }
        noteInteraction()
        hover.keyboardTookOver()
        clearQuitConfirmation()

        let latched = interaction.toggleLatch(allowed: model.appearance.latchedModeEnabled)
        projectInteractionState()
        if latched { watchForOutsideClicks() } else { stopWatchingOutsideClicks() }
        if latched, !hasPresented { present() }
        if !latched {
            let currentFlags = CGEventFlags(rawValue: UInt64(NSEvent.modifierFlags.rawValue))
            if !activeModifier.isEmpty, !activeModifier.isSatisfied(by: currentFlags) {
                cancel()
                return false
            }
        }
        relayout()
        return latched
    }

    private func watchForOutsideClicks() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { _ in
            MainActor.assumeIsolated {
                let controller = SwitcherController.shared
                guard controller.isActive, controller.isLatched else { return }
                Log.switcher.debug("clicked outside a latched panel; cancelling")
                controller.cancel()
            }
        }
    }

    private func stopWatchingOutsideClicks() {
        guard let outsideClickMonitor else { return }
        NSEvent.removeMonitor(outsideClickMonitor)
        self.outsideClickMonitor = nil
    }

    /// Printable text is meaningful only after the session has been pinned.
    @discardableResult
    func handleSearchText(_ text: String) -> Bool {
        guard isActive else { return false }
        let candidateCount = max(
            sourceWindows.count,
            max(model.apps.count, model.apps.reduce(0) { $0 + $1.windowCount })
        )
        guard interaction.appendSearchText(
            text,
            candidateCount: candidateCount,
            threshold: model.appearance.searchThreshold
        ) else { return false }

        noteInteraction()
        hover.keyboardTookOver()
        clearQuitConfirmation()
        projectInteractionState()
        prepareSearchSourceIfNeeded()
        scheduleSearchResults()
        return true
    }

    @discardableResult
    func beginSearch(explicit: Bool = false) -> Bool {
        guard isActive else { return false }
        let candidateCount = max(
            sourceWindows.count,
            max(model.apps.count, model.apps.reduce(0) { $0 + $1.windowCount })
        )
        guard interaction.beginSearch(
            candidateCount: candidateCount,
            threshold: model.appearance.searchThreshold,
            explicit: explicit
        ) else { return false }
        noteInteraction()
        clearQuitConfirmation()
        projectInteractionState()
        prepareSearchSourceIfNeeded()
        scheduleSearchResults()
        return true
    }

    func deleteSearchCharacter() {
        guard isActive, interaction.isSearching else { return }
        noteInteraction()
        clearQuitConfirmation()
        interaction.deleteSearchCharacter()
        projectInteractionState()
        if interaction.isSearching {
            scheduleSearchResults()
        } else {
            restoreNormalContentAfterSearch()
        }
    }

    func handleEscape() {
        guard isActive else { return }
        noteInteraction()
        clearQuitConfirmation()
        switch interaction.escape() {
        case .clearedSearch:
            projectInteractionState()
            restoreNormalContentAfterSearch()
        case .cancelSession:
            cancel()
        }
    }

    private func prepareSearchSourceIfNeeded() {
        guard model.mode == .appSwitcher, !searchSourceLoaded,
              searchTask == nil, let screen = currentScreen else { return }
        let token = session
        let query = WindowQuery.current(screen: screen)
        model.isSearchLoading = true
        searchTask = Task {
            let windows = await WindowIndex.shared.allWindows(query)
            guard !Task.isCancelled, self.session == token, self.isActive,
                  self.interaction.isSearching else { return }
            self.searchWindows = windows
            self.searchSourceLoaded = true
            self.model.isSearchLoading = false
            self.searchTask = nil
            self.scheduleSearchResults()
        }
    }

    /// Coalesces typing and keeps the linear filter out of the event-tap callback. The
    /// detached task receives only immutable, Sendable values; session and query checks
    /// prevent a late result from changing a newer search or a closed switcher.
    private func scheduleSearchResults() {
        guard interaction.isSearching else { return }
        searchApplyTask?.cancel()
        let token = session
        let query = interaction.query
        let candidates = model.mode == .appSwitcher && searchSourceLoaded
            ? searchWindows
            : sourceWindows
        searchApplyTask = Task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            let filtered = await Task.detached(priority: .userInitiated) {
                SwitcherSearch.filter(candidates, query: query)
            }.value
            guard !Task.isCancelled, self.session == token, self.isActive,
                  self.interaction.isSearching, self.interaction.query == query
            else { return }
            self.searchApplyTask = nil
            self.applySearchResults(filtered)
        }
    }

    private func applySearchResults(_ filtered: [WindowInfo]) {
        guard interaction.isSearching else { return }
        let selectedID = model.selectedWindowInfo?.id
        model.windows = filtered
        model.focusRow = .windows
        if let selectedID,
           let preserved = model.windows.firstIndex(where: { $0.id == selectedID }) {
            model.selectedWindow = preserved
        } else {
            model.selectedWindow = model.windows.isEmpty ? -1 : 0
        }
        windowsLoaded = true
        refreshDerivedContent()
        if hasPresented {
            captureThumbnails()
            relayout()
        }
    }

    /// Leaves search without discarding either source. In app-switcher mode this restores
    /// the two-row app view immediately; a later character can reuse an already-loaded
    /// all-window source, while an unfinished search load is cancelled and restarted only
    /// if the user searches again.
    private func restoreNormalContentAfterSearch() {
        searchApplyTask?.cancel()
        searchApplyTask = nil
        if !searchSourceLoaded {
            searchTask?.cancel()
            searchTask = nil
            searchWindows = []
        }
        model.isSearchLoading = false

        let selectedID = model.selectedWindowInfo?.id
        model.windows = sourceWindows
        if model.mode == .appSwitcher {
            model.focusRow = .apps
        } else {
            model.focusRow = .windows
        }
        if let selectedID,
           let preserved = model.windows.firstIndex(where: { $0.id == selectedID }) {
            model.selectedWindow = preserved
        } else {
            model.selectedWindow = model.windows.isEmpty ? -1 : 0
        }
        windowsLoaded = true
        refreshDerivedContent()
        if hasPresented {
            captureThumbnails()
            relayout()
        }
    }

    private func selectionDidChange() {
        scheduleAutoActivate()
        let clearedStatus = clearQuitConfirmation()
        refreshDerivedContent()
        if hasPresented {
            captureThumbnails()
            if clearedStatus { relayout() }
        }
    }

    @discardableResult
    private func clearQuitConfirmation() -> Bool {
        let clearedStatus = model.statusMessage != nil
        quitConfirmation.reset()
        quitConfirmationTask?.cancel()
        quitConfirmationTask = nil
        model.statusMessage = nil
        return clearedStatus
    }

    // MARK: - Navigation

    func step(_ delta: Int) {
        guard isActive else { return }
        noteInteraction()

        // The pointer and the keyboard must not disagree about what is selected, and the
        // keyboard is what just spoke.
        hover.keyboardTookOver()

        if model.mode == .appSwitcher, model.focusRow == .apps {
            clearQuitConfirmation()
            model.step(delta)
            // The lower row *is* "the selected application's windows"; leaving the previous
            // application's previews under a new icon would be a lie. The panel re-fits
            // itself when they land, not now — resizing twice per keypress reads as a
            // stutter.
            loadWindowsForSelectedApp(token: session)
            scheduleAutoActivate()
            return
        }

        if windowsLoaded {
            model.step(delta)
            selectionDidChange()
        } else {
            // Still waiting on the enumeration. Accumulating here is what makes three fast
            // Tabs land three windows along instead of one.
            pendingOffset += delta
            model.selectedWindow = pendingOffset
        }
    }

    func moveRow(_ delta: Int) {
        guard isActive, model.mode == .appSwitcher else { return }
        if interaction.isSearching {
            step(delta)
            return
        }
        noteInteraction()
        hover.keyboardTookOver()
        // No clamping afterwards: `SwitcherModel.moveRow` refuses to land on an empty row
        // and seeds the index itself when it does move.
        model.moveRow(delta)
        selectionDidChange()
    }

    /// Picks a card with the pointer.
    ///
    /// A click on a switcher means "this one", so it moves the selection and commits in one
    /// go rather than merely highlighting — a switcher that needed a click *and* a Return
    /// would be slower than the keyboard it replaces.
    func select(window: WindowInfo) {
        guard isActive, let index = model.windows.firstIndex(where: { $0.id == window.id })
        else { return }
        model.focusRow = .windows
        model.selectedWindow = index
        clearQuitConfirmation()
        commit()
    }

    func select(app: AppEntry) {
        guard isActive, let index = model.apps.firstIndex(where: { $0.pid == app.pid })
        else { return }
        model.focusRow = .apps
        model.selectedApp = index
        clearQuitConfirmation()
        commit()
    }

    // MARK: - Commit

    func commit() {
        guard isActive else { return }

        // Read before ending the session, which clears everything this is built from.
        let onApplicationRow = model.mode == .appSwitcher
            && model.focusRow == .apps
            && !interaction.isSearching
        let app = model.selectedAppEntry
        let window = model.selectedWindowInfo
        let openDefaultWindow = Preferences.shared.openDefaultWindow

        let target: SwitchTarget?
        if onApplicationRow {
            target = app.map { .application($0, highlighted: window,
                                            openDefaultWindow: openDefaultWindow) }
        } else if !windowsLoaded, let pendingQuery {
            // Released before the list arrived. The selection is known — so many steps from
            // the front — so it is resolved after the session rather than dropped.
            target = .offset(pendingOffset, pid: pendingPID, query: pendingQuery)
        } else {
            target = window.map { .window($0) }
        }

        endSession(animation: Preferences.shared.hideAnimation)

        committer.commit(target)
    }

    func cancel() {
        guard isActive else { return }
        endSession(animation: Preferences.shared.hideAnimation)
    }

    private func endSession(animation: HideAnimation) {
        // Bumping first retires every continuation still in flight in one move.
        session &+= 1
        let token = session
        isActive = false
        activeModifier = []
        windowsLoaded = false
        hasPresented = false
        pendingQuery = nil
        pendingPID = nil
        watchdog.stop()
        pendingOffset = 0
        hover.end()
        stopWatchingOutsideClicks()

        showTask?.cancel(); showTask = nil
        loadTask?.cancel(); loadTask = nil
        thumbnailTask?.cancel(); thumbnailTask = nil
        autoActivateTask?.cancel(); autoActivateTask = nil
        hintTask?.cancel(); hintTask = nil
        searchTask?.cancel(); searchTask = nil
        searchApplyTask?.cancel(); searchApplyTask = nil
        quitConfirmationTask?.cancel(); quitConfirmationTask = nil
        interaction.reset()
        quitConfirmation.reset()
        sourceWindows = []
        searchWindows = []
        searchSourceLoaded = false

        model.isVisible = false
        model.hoveredWindow = nil
        model.fullSizeWindow = nil
        // Unlike the thumbnails — see the note at the end of this method — the full-size
        // capture is released now. It is megabytes on its own, and the line above has
        // already taken the preview off screen, so there is nothing left for it to draw
        // during the fade. Reaching commit with the pointer still resting on a card is the
        // ordinary way of using the mouse, and that path never goes through
        // `HoverPreview`'s clear branch.
        model.fullSizeImage = nil
        model.isLatched = false
        model.isSearching = false
        model.isSearchLoading = false
        model.showsUsageHints = false
        model.statusMessage = nil

        panel.hide(animation: animation)
        lastSessionEnded = Date()
        publishHotKeyState()

        // The engine's cache is only a fallback for a capture that fails mid-flight — the
        // panel reads from the model, and every session captures afresh — so bounding it to
        // the session that just ended costs nothing and stops it growing for the lifetime
        // of the process.
        //
        // Carrying the token matters because `live` describes *that* session and nothing
        // else. The prune is an actor hop away, and by the time it would run the user may
        // already have opened another session and cached thumbnails of its own; those are
        // not in `live`, so an untokened prune deletes them as "windows that no longer
        // exist" and leaves the next failed capture with nothing to fall back to.
        let live = Set(model.windows.map(\.id))
        Task {
            guard self.session == token else { return }
            await ThumbnailEngine.shared.prune(keeping: live)
        }

        // The model keeps its windows and images until the next `begin` calls `reset`:
        // clearing them here would blank the tiles halfway through the hide animation.
    }

    // MARK: - Auto activation

    /// Brings the highlighted application forward *without* ending the session, so the user
    /// can see what they are pointing at while still browsing. Restarted by every move, so
    /// what comes forward is what the user has settled on.
    private func scheduleAutoActivate() {
        autoActivateTask?.cancel()

        // ⌘Tab only, because that is where the setting lives. The App Switcher pane greys
        // its whole group out with `appSwitcherPreviewsEnabled`, yet this fired for ⌥Tab
        // and ⌥` as well — so a user who turned previews off still had windows yanked to
        // the front mid-browse, with the one control that would stop it disabled. A
        // setting the user cannot reach must not keep acting.
        guard model.mode == .appSwitcher, Preferences.shared.autoActivateEnabled else { return }

        let token = session
        let delay = Preferences.shared.autoActivateDelay
        autoActivateTask = Task {
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled, self.session == token, self.isActive else { return }
            self.activateSelectionInPlace()
        }
    }

    private func activateSelectionInPlace() {
        if model.mode == .appSwitcher, model.focusRow == .apps, let app = model.selectedAppEntry {
            // `openDefaultWindow: false` regardless of the preference: this is a preview,
            // not a commitment, and spawning a document window in an application the user
            // is merely scrolling past is not something they can undo.
            WindowActions.activate(pid: app.pid, openDefaultWindow: false)
        } else if let window = model.selectedWindowInfo {
            committer.preview(window)
        }
    }

    // MARK: - Destructive actions

    /// Closes the highlighted window and reflows the row. The panel stays up: closing
    /// several windows in a row is the point of having the key at all.
    func closeSelected() {
        guard isActive else { return }
        guard model.mode != .appSwitcher || model.focusRow == .windows else { return }
        guard let window = model.selectedWindowInfo else { return }
        // The panel deliberately stays up here, so this is an input the idle backstop has
        // to see: closing several windows in a row is otherwise a browse with no keystroke
        // the watchdog recognises.
        noteInteraction()

        let token = session
        Task {
            let closed = await AXCore.shared.close(window: window.id, pid: window.pid)
            guard self.session == token, self.isActive else { return }
            guard closed else {
                Log.switcher.debug("close refused for window \(window.id)")
                return
            }
            await WindowIndex.shared.noteClosed(window.id)
            // Re-checked after *this* await too, not only after the first. `noteClosed` is
            // a second actor hop and the modifier can be released across it — and `remove`
            // ends in `relayout`, which re-orders the panel in. Done to a session that has
            // already committed, that resurrects a panel mid-fade into a permanently
            // visible, permanently unresponsive rectangle: the hide is finished, so
            // nothing will ever take it down again.
            guard self.session == token, self.isActive else { return }
            self.remove(windowIDs: [window.id])
        }
    }

    /// Quits the highlighted application and takes it out of the switcher.
    ///
    /// Removal is optimistic — an application with unsaved work can put up a sheet and
    /// stay running — but leaving its tiles behind is worse: the user would be offered
    /// windows that are on their way out, and picking one raises a dying process.
    func quitSelected() {
        guard isActive else { return }

        let onApplicationRow = model.mode == .appSwitcher
            && model.focusRow == .apps
            && !interaction.isSearching
        guard let pid = onApplicationRow ? model.selectedAppEntry?.pid
                                         : model.selectedWindowInfo?.pid
        else { return }
        // Like `closeSelected`, this leaves the session open, so the idle backstop must
        // count it as input.
        noteInteraction()

        if model.appearance.quitProtectionEnabled {
            let now = ProcessInfo.processInfo.systemUptime
            guard quitConfirmation.request(targetPID: pid, time: now) else {
                model.statusMessage = Localization.string("Press Q again to quit the selected app")
                let token = session
                quitConfirmationTask?.cancel()
                quitConfirmationTask = Task {
                    try? await Task.sleep(for: .milliseconds(900))
                    guard !Task.isCancelled, self.session == token, self.isActive else { return }
                    if self.clearQuitConfirmation() { self.relayout() }
                }
                relayout()
                return
            }
        }
        clearQuitConfirmation()

        WindowActions.quit(pid: pid)
        // Drop the cached accessibility element too: the pid can be reused by a later
        // process, and a stale `AXUIElement` for it answers for the wrong application.
        AXCore.shared.forget(pid: pid)

        sourceWindows.removeAll { $0.pid == pid }
        searchWindows.removeAll { $0.pid == pid }
        if model.mode == .appSwitcher && !interaction.isSearching {
            // Same reasoning as `remove(windowIDs:)`: the model clamps `selectedApp` on
            // read, so dropping the entry is enough and the selection lands on the
            // application that took its place.
            model.apps.removeAll { $0.pid == pid }
            loadWindowsForSelectedApp(token: session)
            relayout()
        } else {
            remove(windowIDs: Set(model.windows.filter { $0.pid == pid }.map(\.id)))
        }
    }

    private func remove(windowIDs ids: Set<CGWindowID>) {
        guard !ids.isEmpty else { return }

        sourceWindows.removeAll { ids.contains($0.id) }
        searchWindows.removeAll { ids.contains($0.id) }
        if interaction.isSearching {
            scheduleSearchResults()
            return
        }

        model.windows.removeAll { ids.contains($0.id) }
        for id in ids { model.thumbnails[id] = nil }

        // The index is deliberately left alone: `SwitcherModel` resolves it on read, so the
        // selection stays on the same *slot* and therefore slides onto whatever moved up
        // into it — the window after the one just closed. Re-assigning it here would be
        // duplicating that rule in a second place, which is how the two end up disagreeing.
        if let hovered = model.hoveredWindow, ids.contains(hovered) { model.hoveredWindow = nil }
        if let full = model.fullSizeWindow, ids.contains(full) { model.fullSizeWindow = nil }
        // Keyed on the slot's own id rather than on `fullSizeWindow`, so closing the
        // window that is blown up releases its capture instead of stranding megabytes that
        // nothing can draw any more.
        if let slot = model.fullSizeImage, ids.contains(slot.id) { model.fullSizeImage = nil }

        refreshDerivedContent()
        captureThumbnails()
        relayout()
    }
}
