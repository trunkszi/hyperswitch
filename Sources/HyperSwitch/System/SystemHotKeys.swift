import CoreGraphics
import Foundation

/// The system's own ⌘Tab, switched off at the source rather than swallowed.
///
/// Swallowing is what the event tap does, and it is not the same thing. A tap only has to
/// miss one keystroke — the WindowServer disables any tap that overruns its budget, and it
/// does so *silently* — for the native switcher to appear over ours. Observed in practice:
/// with the pointer resting on the panel, four or five ⌘Tab presses in a row were enough,
/// and the unified log showed the tap being re-enabled by the health check nineteen times
/// in six minutes. Every one of those was a window in which ⌘Tab reached the Dock.
///
/// So the tap is the mechanism and this is the backstop. With the shortcut genuinely off,
/// the worst a dead tap can do is nothing at all, which is a far better failure than the
/// system switcher appearing on top of a switcher the user installed to replace it.
///
/// **The identifiers were measured, not looked up.** Walking `CGSGetSymbolicHotKeyValue`
/// over every identifier and keeping those whose virtual key code is 48 (Tab) returns
/// exactly two on macOS 26: **1** for ⌘Tab and **2** for ⇧⌘Tab. The 71/72 pair that several
/// open-source switchers use is something else here — both already read back *disabled* on
/// a machine whose ⌘Tab works perfectly, so writing to them would have changed nothing and
/// looked like the fix.
///
/// `nonisolated` so the tap's health check can call it from wherever it runs.
nonisolated enum SystemHotKeys {

    // MARK: - Symbols

    /// `RTLD_DEFAULT`. Same reasoning as ``CGS``: resolve at runtime so a macOS that
    /// renames the symbol loses the backstop instead of preventing launch.
    private nonisolated(unsafe) static let handle = UnsafeMutableRawPointer(bitPattern: -2)

    private static func resolve<T>(_ name: String, as type: T.Type) -> T? {
        guard let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    private static let _setEnabled =
        resolve("CGSSetSymbolicHotKeyEnabled",
                as: (@convention(c) (Int32, DarwinBoolean) -> Int32).self)

    private static let _isEnabled =
        resolve("CGSIsSymbolicHotKeyEnabled",
                as: (@convention(c) (Int32) -> DarwinBoolean).self)

    private static let _hotKeyValue = resolve(
        "CGSGetSymbolicHotKeyValue",
        as: (@convention(c) (Int32, UnsafeMutablePointer<unichar>,
                             UnsafeMutablePointer<unichar>,
                             UnsafeMutablePointer<Int32>) -> Int32).self)

    /// ⌘Tab and ⇧⌘Tab. Separate identifiers that have to be taken together: with one left
    /// on, "previous application" would open the native switcher while "next" opened ours.
    static let commandTabPair: [Int32] = [1, 2]

    // MARK: - "Switch to Desktop N"

    /// The identifier of the system's own "Switch to Desktop *n*" shortcut.
    ///
    /// These exist for every desktop whether or not the user has bound one in System
    /// Settings — 117 + n, for n in 1…16, which is as many as macOS defines. Posting one is
    /// the only route to another Space that leaves the Dock's own model consistent; see
    /// ``SpaceSwitcher``.
    static func desktopHotKey(number: Int) -> Int32? {
        guard (1...16).contains(number) else { return nil }
        return Int32(117 + number)
    }

    /// The key combination a symbolic hotkey is bound to, so it can be posted.
    static func binding(for id: Int32) -> (key: CGKeyCode, flags: CGEventFlags)? {
        guard let (key, modifiers) = rawBinding(for: id) else { return nil }

        // Carbon modifier masks, the same ones `SystemShortcutReader` decodes.
        var flags = CGEventFlags()
        if modifiers & 0x0002_0000 != 0 { flags.insert(.maskShift) }
        if modifiers & 0x0004_0000 != 0 { flags.insert(.maskControl) }
        if modifiers & 0x0008_0000 != 0 { flags.insert(.maskAlternate) }
        if modifiers & 0x0010_0000 != 0 { flags.insert(.maskCommand) }
        return (key, flags)
    }

    /// The binding as the table stores it, Carbon modifier mask and all.
    ///
    /// For readers that need the bits ``binding(for:)`` drops — the fn bit above all,
    /// which macOS 26 uses for a whole family of shortcuts of its own.
    static func rawBinding(for id: Int32) -> (key: CGKeyCode, carbonModifiers: Int32)? {
        guard let value = _hotKeyValue else { return nil }
        var equivalent: unichar = 0
        var virtualKey: unichar = 0
        var modifiers: Int32 = 0
        guard value(id, &equivalent, &virtualKey, &modifiers) == 0 else { return nil }
        // 0xFFFF is the table's "no key": the identifier exists but nothing is bound to it.
        guard virtualKey != 0xFFFF else { return nil }
        return (CGKeyCode(virtualKey), modifiers)
    }

    static func isEnabled(_ id: Int32) -> Bool {
        _isEnabled?(id).boolValue ?? false
    }

    /// True when the SPI is present at all. False makes every other call here a no-op.
    static var isAvailable: Bool { _setEnabled != nil && _isEnabled != nil }

    // MARK: - Control

    private struct WindowServerTable: SymbolicHotKeyTable {
        func isEnabled(_ id: Int32) -> Bool { SystemHotKeys.isEnabled(id) }
        func setEnabled(_ id: Int32, _ enabled: Bool) {
            _ = SystemHotKeys._setEnabled?(id, DarwinBoolean(enabled))
        }
    }

    /// The only writer of system hotkeys in the app. See ``SymbolicHotKeyClaims``.
    static let claims = SymbolicHotKeyClaims(table: WindowServerTable(),
                                             store: HostProcess.defaults)

    /// Keeps the system switcher off.
    ///
    /// Called from a quarter-second health check, and writes only when something differs.
    static func suppressCommandTab() {
        guard isAvailable else { return }
        claims.hold(commandTabPair, enabled: false)
    }

    /// Gives ⌘Tab back in the state the user had it, and only if this app took it.
    ///
    /// Someone who had switched it off themselves in System Settings gets it back off.
    static func restoreCommandTab() {
        guard isAvailable else { return }
        claims.release(commandTabPair)
    }

    /// Gives back everything held, ⌘Tab and borrowed desktop hotkeys alike. For quitting.
    static func restoreAll() {
        guard isAvailable else { return }
        claims.releaseAll()
    }

    /// Hands back whatever a previous run died holding.
    ///
    /// Called once at launch, before anything can claim again. ``InstanceLock`` is what
    /// makes "a claim on disk at launch" mean "a crash" rather than "another running copy".
    static func restoreAfterUnexpectedExit() {
        guard isAvailable, !claims.isEmpty else { return }
        Log.hotkeys.error("previous run exited while holding system hotkeys; restoring them")
        claims.releaseAll()
    }
}
