import AppKit
import CoreGraphics

/// What keystrokes mean to a session. The tap thread has already decided whether to swallow
/// each one; everything here runs afterwards, on the main actor.
extension SwitcherController {

    /// Performs what the tap thread decided a keystroke means.
    ///
    /// The split is the point: deciding happens inside the tap's one-second budget on a
    /// thread nothing else can stall, and *doing* happens here, whenever the main actor gets
    /// round to it. Everything below is therefore written to tolerate arriving late — the
    /// session it was meant for may already have ended by the time it runs.
    func perform(_ action: HotKeyAction) {
        switch action {
        case .begin(let mode, let modifier, let backwards):
            begin(mode: mode, modifier: modifier, backwards: backwards)

        case .sessionKey(let keyCode, let flags, let text, let isRepeat):
            handleSessionKey(keyCode, flags: flags, text: text, isRepeat: isRepeat)

        case .commitAndClearModifier(let modifier):
            commit()
            clearModifierState(forFrontmostApplication: modifier)

        case .clearModifier(let modifier):
            clearModifierState(forFrontmostApplication: modifier)

        case .cancel:
            if isActive { cancel() }

        case .calibrationTrigger(let timestamp):
            SwitcherDelayCalibrationSession.shared.registerTrigger(timestamp: timestamp)

        case .calibrationRelease(let timestamp, let modifier):
            SwitcherDelayCalibrationSession.shared.registerRelease(timestamp: timestamp)
            clearModifierState(forFrontmostApplication: modifier)
        }

        // `toggleLatch`, a search that opened, a `cancel` the watchdog got to first — none
        // of those are visible to the tap until this runs.
        HotKeyState.shared.finishedPerforming(session: hotKeySession)
    }

    private var hotKeySession: HotKeyState.Session {
        (isActive: isActive, modifier: activeModifier, isLatched: isLatched)
    }

    /// Mirrors the session state the tap thread decides with, for the changes no keystroke
    /// asked for: a click, the watchdog, a Space change.
    func publishHotKeyState() {
        HotKeyState.shared.publish(session: hotKeySession)
    }

    /// What a key means while the panel is up.
    ///
    /// The two cases that decide *whether* to swallow — a modifier that went missing, and
    /// ⌘Tab arriving during someone else's session — are settled on the tap thread, because
    /// they change what the frontmost application receives and so cannot wait. What is left
    /// is the meaning, and that only ever affects our own panel.
    private func handleSessionKey(_ keyCode: CGKeyCode,
                                  flags: CGEventFlags,
                                  text: String,
                                  isRepeat: Bool) {
        // The session can have ended between the decision and this call — the watchdog
        // cancels, a Space change cancels, a commit may already have run. Acting anyway
        // would step a selection in a panel that is fading out.
        guard isActive else { return }

        // The key bound to the current-app switcher is the one the user *taps to cycle*, so
        // it can never also be the key that destroys what is highlighted. W and Q are both
        // offered by that picker, and as plain cases they won the match: cycling with W
        // closed each window in turn, cycling with Q terminated the application.
        //
        // Only these two yield. Escape and Return stay unconditional — losing the cancel key
        // in every session, including ⌥Tab and ⌘Tab ones, is a worse failure than losing
        // "close window" on one unusual binding.
        let cycleKey = Preferences.shared.currentAppSwitcherKeyCode

        // Ahead of every branch below, so that what a key *does* when held is decided in
        // one place rather than case by case. See ``SessionKeyRepeat``.
        if isRepeat,
           !SessionKeyRepeat.honours(keyCode: keyCode, cycleKey: cycleKey,
                                     isSearching: isSearching) {
            return
        }

        if keyCode == KeyCodes.space, !isSearching {
            toggleLatch()
            return
        }

        if isLatched {
            if keyCode == KeyCodes.delete, isSearching {
                deleteSearchCharacter()
                return
            }
            if keyCode == KeyCodes.slash, !isSearching, beginSearch(explicit: true) {
                return
            }
            if !text.isEmpty, handleSearchText(text) {
                return
            }
        }

        switch keyCode {
        case KeyCodes.tab:
            // Shift always reverses *within* a session, independent of
            // shiftCyclesBackwards: that preference governs how the session opens, and
            // ⇧Tab is the universal "go back" once it is open.
            step(flags.contains(.maskShift) ? -1 : 1)
        case KeyCodes.leftArrow:
            step(-1)
        case KeyCodes.rightArrow:
            step(1)
        case KeyCodes.upArrow:
            moveRow(-1)
        case KeyCodes.downArrow:
            moveRow(1)
        case KeyCodes.escape:
            handleEscape()
        case KeyCodes.returnKey:
            commit()
        case KeyCodes.w where Int(keyCode) != cycleKey:
            closeSelected()
        case KeyCodes.q where Int(keyCode) != cycleKey:
            quitSelected()
        default:
            // The current-app key advances the selection too, so holding ⌥ and tapping `§`
            // repeatedly walks the application's windows the way ⌥Tab walks all of them.
            // It is configurable, so it cannot be a literal case above — and when it *is*
            // W or Q the two cases above decline, leaving the step to this arm.
            //
            // Shift reverses it for the same reason it reverses Tab: inside a session ⇧ is
            // the universal "go back". This arm used to step forwards unconditionally, so
            // ⌥⇧` walked the same way as ⌥` — and with no shifted key that steps, a
            // current-app session could only ever go round one way.
            if Int(keyCode) == cycleKey {
                step(flags.contains(.maskShift) ? -1 : 1)
            }
        }
    }

    /// Tells the front application that no modifier is held any more.
    ///
    /// The problem it solves: the modifier goes down *before* the trigger key, so at that
    /// instant there is no session and the press passes through. Swallowing only the release
    /// therefore leaves everything downstream holding a key-down that never gets its key-up.
    /// Anything translating host `flagsChanged` into state of its own — Parallels, Windows
    /// App, Citrix and the rest turn them into guest scancodes — goes on believing ⌥ is
    /// held, and every later keystroke reaches the guest modified until the user presses and
    /// releases the key by hand.
    ///
    /// But simply passing the real release through is not the fix. The Tab in between was
    /// swallowed, so what the world then sees is a bare modifier tapped and released with
    /// nothing between — which is precisely the gesture that opens the menu bar in a Windows
    /// guest, in Qt and Java Swing, and under Wine. That trades a stuck modifier for a menu
    /// bar appearing out of nowhere.
    ///
    /// Posting to the pid gets the state correction without the system-wide gesture:
    /// `postToPid` bypasses session-level taps, so no other process — and not our own tap —
    /// ever sees it.
    private func clearModifierState(forFrontmostApplication modifier: ModifierCombo) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let source = CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(keyboardEventSource: source,
                                  virtualKey: Self.modifierKeyCode(for: modifier),
                                  keyDown: false)
        else { return }
        event.type = .flagsChanged
        event.flags = []
        event.postToPid(pid)
    }

    /// The physical key a combo's release should be attributed to.
    ///
    /// A `flagsChanged` carries a key code, and an application that maps host modifiers to
    /// guest scancodes reads it. Reporting the left-hand key of whichever modifier opened
    /// the session is right in every case that matters; a combo of several is vanishingly
    /// rare here because the pickers offer one at a time.
    private nonisolated static func modifierKeyCode(for modifier: ModifierCombo) -> CGKeyCode {
        if modifier.contains(.option) { return 58 }     // kVK_Option
        if modifier.contains(.control) { return 59 }    // kVK_Control
        if modifier.contains(.command) { return 55 }    // kVK_Command
        if modifier.contains(.shift) { return 56 }      // kVK_Shift
        return 63                                       // kVK_Function
    }
}
