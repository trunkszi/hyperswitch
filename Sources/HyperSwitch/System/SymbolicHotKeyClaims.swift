import Foundation

/// The system's symbolic hotkeys, reduced to the two operations a claim needs.
nonisolated protocol SymbolicHotKeyTable: Sendable {
    func isEnabled(_ id: Int32) -> Bool
    func setEnabled(_ id: Int32, _ enabled: Bool)
}

/// Every system hotkey this app is holding away from the user's own setting, and what that
/// setting was.
///
/// A hotkey's state lives in the WindowServer and outlasts this process, so a change that is
/// not undone stays with the user after the app is gone. The rule that makes a crash
/// survivable is the order: the original is on disk **before** the hotkey is touched, and
/// leaves the disk only **after** it has been put back. Dying at any point in between leaves
/// a record the next launch can act on, and acting on it twice is harmless.
nonisolated final class SymbolicHotKeyClaims: @unchecked Sendable {
    static let storeKey = "symbolicHotKeyClaims"

    /// What versions before the claims record wrote for ⌘Tab and ⇧⌘Tab together.
    private static let legacySuppressedKey = "systemCommandTabSuppressed"
    private static let legacyWasEnabledKey = "systemCommandTabWasEnabled"

    private let lock = NSLock()
    private let table: any SymbolicHotKeyTable
    private let store: UserDefaults

    /// The user's own setting for each hotkey held, keyed by identifier.
    private var originals: [Int32: Bool] = [:]
    /// Open borrows per hotkey. Two overlapping switches to one desktop share a claim.
    private var borrows: [Int32: Int] = [:]
    private var refused: Set<Int32> = []

    init(table: any SymbolicHotKeyTable, store: UserDefaults) {
        self.table = table
        self.store = store
        for (key, value) in store.dictionary(forKey: Self.storeKey) ?? [:] {
            guard let id = Int32(key), let enabled = value as? Bool else { continue }
            originals[id] = enabled
        }
        importLegacyClaim()
    }

    var isEmpty: Bool {
        lock.withLock { originals.isEmpty }
    }

    /// Brings hotkeys to a state and keeps the claim until ``release(_:)``. Safe to call
    /// repeatedly: only a hotkey that differs is written.
    ///
    /// Returns false when the system did not take the change.
    @discardableResult
    func hold(_ ids: [Int32], enabled: Bool) -> Bool {
        lock.withLock { holdLocked(ids, enabled: enabled) }
    }

    /// Puts hotkeys back to the user's setting. Those never claimed are left alone.
    func release(_ ids: [Int32]) {
        lock.withLock { releaseLocked(ids) }
    }

    func releaseAll() {
        lock.withLock {
            borrows = [:]
            releaseLocked(Array(originals.keys))
        }
    }

    /// Enables a hotkey for as long as at least one borrower needs it.
    func borrow(_ id: Int32) {
        lock.withLock {
            borrows[id, default: 0] += 1
            holdLocked([id], enabled: true)
        }
    }

    func giveBack(_ id: Int32) {
        lock.withLock {
            // Absent after `releaseAll`, which has already put the hotkey back.
            guard let count = borrows[id] else { return }
            borrows[id] = count > 1 ? count - 1 : nil
            if count == 1 { releaseLocked([id]) }
        }
    }

    // MARK: - Under the lock

    @discardableResult
    private func holdLocked(_ ids: [Int32], enabled: Bool) -> Bool {
        let unclaimed = ids.filter { originals[$0] == nil }
        if !unclaimed.isEmpty {
            for id in unclaimed { originals[id] = table.isEnabled(id) }
            persist()
        }
        return ids.map { write($0, enabled) }.allSatisfy { $0 }
    }

    private func releaseLocked(_ ids: [Int32]) {
        let claimed = ids.filter { originals[$0] != nil }
        guard !claimed.isEmpty else { return }
        for id in claimed {
            // A hotkey the system would not put back stays on record, to be tried again.
            if let original = originals[id], write(id, original) { originals[id] = nil }
        }
        if claimed.contains(where: { originals[$0] == nil }) { persist() }
    }

    /// Writes only what differs and reads it back, because the setter's own result does not
    /// say whether the change took.
    private func write(_ id: Int32, _ enabled: Bool) -> Bool {
        guard table.isEnabled(id) != enabled else { return true }
        table.setEnabled(id, enabled)
        guard table.isEnabled(id) != enabled else {
            refused.remove(id)
            return true
        }
        // Once per outage: the health check comes through here four times a second.
        if refused.insert(id).inserted {
            Log.hotkeys.error("the system refused to set hotkey \(id) to \(enabled)")
        }
        return false
    }

    private func persist() {
        if originals.isEmpty {
            store.removeObject(forKey: Self.storeKey)
        } else {
            store.set(Dictionary(uniqueKeysWithValues: originals.map { (String($0.key), $0.value) }),
                      forKey: Self.storeKey)
        }
        // `set` alone hands the value to cfprefsd asynchronously; a process killed right
        // after it could change a hotkey and leave no record of having done so.
        store.synchronize()
    }

    private func importLegacyClaim() {
        guard store.object(forKey: Self.legacySuppressedKey) != nil else { return }
        if store.bool(forKey: Self.legacySuppressedKey) {
            let wasEnabled = store.object(forKey: Self.legacyWasEnabledKey) as? Bool ?? true
            for id in SystemHotKeys.commandTabPair where originals[id] == nil {
                originals[id] = wasEnabled
            }
            persist()
        }
        store.removeObject(forKey: Self.legacySuppressedKey)
        store.removeObject(forKey: Self.legacyWasEnabledKey)
    }
}
