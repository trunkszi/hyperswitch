import AppKit

/// What a finished session asked to switch to.
nonisolated enum SwitchTarget: Sendable {
    case window(WindowInfo)
    /// So many steps along a list that had not arrived yet. A nil pid means every window on
    /// the system, and only the all-windows switcher may leave it nil.
    case offset(Int, pid: pid_t?, query: WindowQuery)
    case application(AppEntry, highlighted: WindowInfo?, openDefaultWindow: Bool)
}

/// Carries out switches after the session that chose them is over.
///
/// A switch outlives its session by a long way. `AXCore.raise` hunts for the window for up to
/// 12 × 60 ms and then re-asserts `kAXFrontmost` over three rounds of ~320 ms, so it goes on
/// writing for roughly 1.6 s. Switch twice inside that window and the first one pulls its
/// target back over the second — "the app I just picked loses focus a second later". Hence
/// one task, replaced by each new switch, and a token checked before every fallback.
@MainActor
final class WindowCommitter {
    private var task: Task<Void, Never>?
    private var token = 0

    /// Replaces whatever switch is still in progress. Nil replaces it with nothing, which is
    /// what releasing the modifier over an empty panel means.
    func commit(_ target: SwitchTarget?) {
        task?.cancel()
        token &+= 1
        let token = token

        switch target {
        case nil:
            task = nil
        case .window(let window):
            task = Task { await self.raise(window, token: token) }
        case .application(let app, let window, let openDefaultWindow):
            commitApplication(app, window: window,
                              openDefaultWindow: openDefaultWindow, token: token)
        case .offset(let offset, let pid, let query):
            task = Task {
                let windows = if let pid {
                    await WindowIndex.shared.windows(forPID: pid, query)
                } else {
                    await WindowIndex.shared.allWindows(query)
                }
                guard self.isCurrent(token), !windows.isEmpty else { return }
                await self.raise(windows[wrappedIndex(offset, count: windows.count)], token: token)
            }
        }
    }

    /// Shows a window that is only being browsed past, without leaving its Space.
    func preview(_ window: WindowInfo) {
        task?.cancel()
        task = Task {
            _ = await AXCore.shared.raise(window: window.id, pid: window.pid, crossSpaces: false)
        }
    }

    /// A new session has started. The switch in progress may finish what it is doing, but
    /// must not start on a fallback underneath the new panel.
    func sessionDidBegin() { token &+= 1 }

    private func isCurrent(_ token: Int) -> Bool {
        token == self.token && !Task.isCancelled
    }

    /// Commits a choice made on the ⌘Tab application row.
    ///
    /// **Raising one of the application's windows, not merely activating the application.**
    /// The two are not interchangeable, and the difference is a Space:
    /// `WindowActions.activate` ends at `AXCore.activate`, which sets `kAXFrontmost` and
    /// waits to see whether the front changed. That is all it does — it has no notion of
    /// Spaces. So for an application whose windows are *all* on another desktop, setting
    /// the attribute moves nothing, the display stays where it is, and ~960 ms later the
    /// log records `activate: pid … stayed behind …` while the user, who let go of ⌘ over
    /// the right icon, watches nothing happen.
    ///
    /// Measured on the report that prompted this: WeChat owned thirteen windows, the one
    /// on screen was on Space 3, the user was on Space 4, and ⌘Tab to it did nothing every
    /// time. It also explains why the bug looked intermittent — with a window on the
    /// current Space, `kAXFrontmost` is enough and the switch works.
    ///
    /// `AXCore.raise` is the path that already handles this: it re-asserts `kAXFrontmost`
    /// to move the display, then keeps looking for the window across twelve attempts while
    /// the Space animates, and falls back to activating the application if it never becomes
    /// reachable. Raising the application's front window is also what the system's own ⌘Tab
    /// does, so this is closer to the expected behaviour rather than a workaround for it.
    private func commitApplication(_ app: AppEntry,
                                   window: WindowInfo?,
                                   openDefaultWindow: Bool,
                                   token: Int) {
        // The window row under the selected icon *is* this application's windows, so
        // whatever is highlighted there is the one to come forward.
        //
        // The pid is checked rather than assumed. Moving along the icon row refills the
        // window row asynchronously, so a commit that lands mid-refill can still be holding
        // the *previous* application's selection — raising that would switch to an
        // application the user had already moved past.
        if let window, window.pid == app.pid {
            Log.switcher.debug("""
                commit app \(app.name, privacy: .public): raising window \(window.id) \
                on desktop \(window.spaceNumber ?? -1)
                """)
            task = Task { await self.raise(window, token: token) }
            return
        }

        // Nothing usable on the row: either it had not arrived yet, or — far more often —
        // the user's filters removed every window this application owns.
        //
        // That second case is the whole bug. `includeOtherSpaces` defaults to **false**, so
        // an application whose windows all live on another desktop has an empty window row,
        // and the empty row used to mean "fall back to activating the application" — which
        // cannot cross Spaces and therefore did nothing at all. Measured on WeChat: one
        // on-screen window, on Space 3, user on Space 4, ⌘Tab to it a no-op every time.
        //
        // Choosing the icon means "switch to this application", and where its windows
        // happen to be is not part of that sentence. So this query deliberately ignores all
        // three filters: they exist to decide what the panel *shows*, not what committing
        // is allowed to reach.
        task = Task {
            let windows = await WindowIndex.shared.windows(forPID: app.pid,
                                                           Self.unfilteredQuery)
            guard self.isCurrent(token) else { return }
            guard let target = windows.first else {
                // Genuinely windowless — a menu-bar agent, or an application whose last
                // window was closed. Activation is the whole of what can be done, and
                // `openDefaultWindow` decides whether it is also asked for a new one.
                WindowActions.activate(pid: app.pid, openDefaultWindow: openDefaultWindow)
                return
            }
            Log.switcher.debug("""
                commit app \(app.name, privacy: .public): row was empty, \
                raising window \(target.id) on desktop \(target.spaceNumber ?? -1)
                """)
            await self.raise(target, token: token)
        }
    }

    /// Every window an application owns, wherever it is. See ``commitApplication``.
    private static let unfilteredQuery = WindowQuery(
        includeOtherSpaces: true,
        includeOtherScreens: true,
        includeMinimized: true,
        screenFrame: nil
    )

    /// Brings one window forward, falling back to its application.
    ///
    /// AX can refuse for an application that never answers its own accessibility requests.
    /// Bringing the application forward is a worse answer than raising the exact window,
    /// but it is a far better one than nothing happening.
    private func raise(_ window: WindowInfo, token: Int) async {
        // Before the raise, not as a fallback after it. Accessibility cannot see a window
        // on a Space that is not showing — `kAXWindowsAttribute` is filtered to the current
        // one — so a raise attempted from the wrong desktop spends its twelve attempts
        // asking a question that cannot be answered. Crossing first is what makes the raise
        // reachable at all; when no crossing is needed this returns immediately.
        let started = ProcessInfo.processInfo.systemUptime
        let reached = await SpaceSwitcher.reach(window: window.id, pid: window.pid)
        guard isCurrent(token) else { return }
        defer {
            Log.switcher.debug("""
                switch to window \(window.id) took \
                \(Int((ProcessInfo.processInfo.systemUptime - started) * 1000)) ms
                """)
        }
        if !reached {
            Log.switcher.error("""
                could not reach the desktop holding window \(window.id); \
                activating pid \(window.pid) instead
                """)
            WindowActions.activate(pid: window.pid, openDefaultWindow: false)
            return
        }

        // Asked *after* crossing, never before: Accessibility only vends the windows of the
        // Space currently showing, so an application read from the wrong desktop looks like
        // it vends nothing and every cross-Space switch would take the fallback.
        //
        // An application that still vends nothing from the right desktop is one this raise
        // cannot touch — twelve attempts at finding a window it does not publish, then a
        // fallback. Go there directly.
        guard await AXCore.shared.vendsAnyWindow(pid: window.pid) else {
            guard isCurrent(token) else { return }
            Log.switcher.debug("""
                window \(window.id)'s application vends nothing to Accessibility; \
                activating pid \(window.pid) instead
                """)
            WindowActions.activate(pid: window.pid, openDefaultWindow: false)
            return
        }

        let raised = await AXCore.shared.raise(window: window.id, pid: window.pid)
        // A raise takes up to ~1.6 s, which is long enough for the user to have started
        // and finished another switch. Falling back now would activate the application
        // they just left, on top of the one they just chose.
        guard isCurrent(token) else { return }
        guard !raised else { return }
        Log.switcher.debug("raise failed for window \(window.id); activating pid \(window.pid)")
        WindowActions.activate(pid: window.pid, openDefaultWindow: false)
    }
}
