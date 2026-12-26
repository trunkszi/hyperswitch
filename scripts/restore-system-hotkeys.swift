#!/usr/bin/env swift

// Hands back the system hotkeys HyperSwitch was holding when it was killed.
//
// The app restores them itself when it quits and at its next launch. This is for when neither
// happens. Quit HyperSwitch first: a running copy takes them straight back.
//
//   restore-system-hotkeys.swift            put back what the app recorded
//   restore-system-hotkeys.swift --force    nothing recorded, but switch ⌘Tab on anyway
//
// It acts on the app's own record (`SymbolicHotKeyClaims`) and removes only that record.
// Someone who had ⌘Tab switched off before installing HyperSwitch gets it back off.

import CoreGraphics
import Foundation

typealias SetFn = @convention(c) (Int32, DarwinBoolean) -> Int32
typealias IsEnabledFn = @convention(c) (Int32) -> DarwinBoolean

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let everywhere = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
guard let setSymbol = dlsym(everywhere, "CGSSetSymbolicHotKeyEnabled"),
      let isSymbol = dlsym(everywhere, "CGSIsSymbolicHotKeyEnabled")
else { fail("CGS symbolic hot key SPI unavailable") }

let setEnabled = unsafeBitCast(setSymbol, to: SetFn.self)
let isEnabled = unsafeBitCast(isSymbol, to: IsEnabledFn.self)

guard let store = UserDefaults(suiteName: "com.hyperswitch.HyperSwitch") else {
    fail("could not open HyperSwitch's settings")
}

let claimsKey = "symbolicHotKeyClaims"
let legacySuppressedKey = "systemCommandTabSuppressed" // 1.0.1 and earlier
let legacyWasEnabledKey = "systemCommandTabWasEnabled"

var originals: [Int32: Bool] = [:]
for (key, value) in store.dictionary(forKey: claimsKey) ?? [:] {
    if let id = Int32(key), let enabled = value as? Bool { originals[id] = enabled }
}
if originals.isEmpty, store.bool(forKey: legacySuppressedKey) {
    let wasEnabled = store.object(forKey: legacyWasEnabledKey) as? Bool ?? true
    originals = [1: wasEnabled, 2: wasEnabled]
}
if originals.isEmpty, CommandLine.arguments.contains("--force") {
    originals = [1: true, 2: true]
}

guard !originals.isEmpty else {
    print("HyperSwitch is not holding any system hotkeys; nothing to restore "
          + "(⌘Tab \(isEnabled(1).boolValue ? "on" : "off"); --force switches it on)")
    exit(0)
}

for (id, enabled) in originals where isEnabled(id).boolValue != enabled {
    _ = setEnabled(id, DarwinBoolean(enabled))
}
let refused = originals.filter { isEnabled($0.key).boolValue != $0.value }.keys.sorted()
// The record stays when something could not be put back, for the next attempt.
guard refused.isEmpty else { fail("the system refused to restore hotkeys \(refused)") }

for key in [claimsKey, legacySuppressedKey, legacyWasEnabledKey] { store.removeObject(forKey: key) }
store.synchronize()
print("restored system hotkeys \(originals.keys.sorted()); ⌘Tab is \(isEnabled(1).boolValue ? "on" : "off")")
