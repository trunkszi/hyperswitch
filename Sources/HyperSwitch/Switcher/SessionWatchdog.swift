import AppKit
import CoreGraphics

/// Whether a session can still be one a person is driving. The judgement alone, on plain
/// times and flags; ``SessionWatchdog`` supplies them.
nonisolated struct SessionVitals: Sendable {
    enum End: Sendable, Equatable {
        case idle
        case exceededLifetime
        case modifierReleased
    }

    /// Nothing at all has arrived for this long: a stuck physical key, or a session begun by
    /// a synthetic event that never had a modifier to release.
    ///
    /// Measured from the last input rather than from the start, because a wall clock cannot
    /// tell those cases from someone reading the panel: the full-size preview delay alone
    /// goes up to 5 s, so a few hovered cards would cross it.
    static let idleLimit: TimeInterval = 20
    static let latchedIdleLimit: TimeInterval = 60

    /// A ceiling no input can renew. Hover counts as input on every pointer twitch, and a
    /// stuck modifier leaves the panel sitting under the pointer.
    static let lifetimeLimit: TimeInterval = 300

    /// How long after the start the modifier is not consulted.
    ///
    /// The trigger matches the flags carried *on the event*; the watchdog reads the real HID
    /// state. A hotkey synthesised by a remapper (Karabiner-Elements, Keyboard Maestro,
    /// BetterTouchTool) carries flags for a modifier that was never physically pressed, so
    /// the two disagree from the first poll. One a human is holding is still held by then.
    static let gracePeriod: TimeInterval = 0.25

    private let started: TimeInterval
    /// Separate from `started`: renewing that on every pointer move would hold the modifier
    /// check off for the whole of a mouse browse.
    private var lastInteraction: TimeInterval
    private var misses = 0

    init(startingAt now: TimeInterval) {
        started = now
        lastInteraction = now
    }

    mutating func noteInteraction(at now: TimeInterval) { lastInteraction = now }

    mutating func examine(at now: TimeInterval, isLatched: Bool, modifierHeld: Bool) -> End? {
        if now - lastInteraction > (isLatched ? Self.latchedIdleLimit : Self.idleLimit) {
            return .idle
        }
        if now - started > Self.lifetimeLimit { return .exceededLifetime }
        guard !isLatched, now - started >= Self.gracePeriod else { return nil }
        guard !modifierHeld else {
            misses = 0
            return nil
        }
        // Two in a row. The sample is taken asynchronously from the WindowServer, and one
        // empty reading is not evidence the user let go; a genuine release stays released.
        misses += 1
        return misses >= 2 ? .modifierReleased : nil
    }
}

/// Ends a session whose modifier was released without us being told.
///
/// Swipe up with three fingers while a session is running and Mission Control takes over
/// event routing, so the `flagsChanged` that would have ended the session never arrives. The
/// session then stays open forever — and because the event tap swallows *every* key while one
/// is, the keyboard goes completely dead with nothing visible to explain why. The same hole
/// is reachable any way the event stream can be interrupted: a Space switch, the screen
/// locking, secure input starting.
///
/// So the end of a session cannot depend on receiving an event. This polls instead.
@MainActor
final class SessionWatchdog {
    struct Observation {
        let isLatched: Bool
        let modifier: ModifierCombo
        let isPanelVisible: Bool
    }

    private var timer: Timer?
    private var vitals: SessionVitals?

    /// 120 ms, and only while a session is open. An orphaned session therefore ends within
    /// roughly half a second — the grace period and two misses — which is well before a
    /// person can type a second character into the void.
    func start(observe: @escaping @MainActor () -> Observation,
               onEnd: @escaping @MainActor () -> Void) {
        stop()
        vitals = SessionVitals(startingAt: ProcessInfo.processInfo.systemUptime)

        // `.common`, not `Timer.scheduledTimer`'s `.default`: the tap goes on swallowing keys
        // inside a nested run loop, so a menu being tracked or an alert being up would stall
        // the watchdog in the two places a wedged session is most likely to be hiding.
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let reason = self.reasonToEnd(observe()) else { return }
                self.stop()
                Log.switcher.notice("ending the session: \(reason, privacy: .public)")
                onEnd()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        vitals = nil
    }

    /// Records that a person is still driving this session.
    func noteInteraction() {
        vitals?.noteInteraction(at: ProcessInfo.processInfo.systemUptime)
    }

    private func reasonToEnd(_ observation: Observation) -> String? {
        // `NSEvent.modifierFlags` reads the current hardware state rather than the last event
        // we were handed, which is the entire point. The two flag types share raw values for
        // every mask used here. An empty combo has nothing whose release could end it.
        let flags = CGEventFlags(rawValue: UInt64(NSEvent.modifierFlags.rawValue))
        let held = observation.modifier.isEmpty || observation.modifier.isSatisfied(by: flags)

        switch vitals?.examine(at: ProcessInfo.processInfo.systemUptime,
                               isLatched: observation.isLatched, modifierHeld: held) {
        case .idle: return "nothing has happened for too long"
        case .exceededLifetime: return "it exceeded its absolute lifetime"
        case .modifierReleased: return "its modifier was released without an event"
        case nil: break
        }

        // Entered while the modifier is *still held*, which the check above cannot see. The
        // panel sits above Mission Control's own overlay and takes the clicks aimed at it.
        if observation.isPanelVisible, Self.missionControlIsUp() {
            return "Mission Control appeared over the panel"
        }
        return nil
    }

    /// True while Mission Control (or Application Windows / Spaces) owns the screen.
    ///
    /// There is no notification for this and the frontmost application does not change —
    /// measured, it stayed `Finder` throughout. What does change is the Dock's own window
    /// list, since the Dock is what draws the overlay:
    ///
    ///     baseline           Dock owns only its wallpaper window (layer -2147483624)
    ///     Mission Control    …plus a full-screen window at **layer 18**, and two at 20
    ///
    /// Layer 18 is the discriminator. The Dock's ordinary strip is layer 20 and its
    /// `CGWindow` bounds are the whole display rather than the strip, so layer 20 alone
    /// cannot tell the two apart on a Mac whose Dock is not hidden.
    private static func missionControlIsUp() -> Bool {
        // `.optionOnScreenOnly` alone. Adding `.excludeDesktopElements` — which looks
        // harmless — filters the layer-18 overlay right back out again, and the check
        // silently never fires. Verified both ways.
        guard let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return false }

        let screen = CGDisplayBounds(CGMainDisplayID())
        let area = screen.width * screen.height
        guard area > 0 else { return false }

        return raw.contains { entry in
            guard (entry[kCGWindowOwnerName as String] as? String) == "Dock",
                  (entry[kCGWindowLayer as String] as? Int) == 18,
                  let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat]
            else { return false }
            return (bounds["Width"] ?? 0) * (bounds["Height"] ?? 0) / area > 0.9
        }
    }
}
