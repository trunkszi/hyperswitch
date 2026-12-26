import AppKit
import XCTest
@testable import HyperSwitch

/// Values no settings pane can produce but the defaults domain can hold.
nonisolated final class StoredSettingsTests: XCTestCase {
    private let suite = "com.hyperswitch.HyperSwitch.tests.settings"

    override func tearDown() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    @MainActor private func preferences(_ values: [String: Any]) -> Preferences {
        let store = UserDefaults(suiteName: suite)!
        store.removePersistentDomain(forName: suite)
        for (key, value) in values { store.set(value, forKey: key) }
        return Preferences(store: store)
    }

    /// An unknown bit maps to no event flag, so every plain Tab satisfied the binding.
    @MainActor func testAnUnknownModifierDoesNotTurnPlainTabIntoAHotkey() {
        for raw: UInt in [0, 32, 1 << 20, 32 | 2, ModifierCombo.shift.rawValue] {
            let snapshot = preferences(["windowSwitcherModifier": raw]).hotKeySnapshot
            XCTAssertEqual(snapshot.windowSwitcherModifier, .option, "raw \(raw)")

            var state = HotKeySnapshot()
            state.windowSwitcherModifier = snapshot.windowSwitcherModifier
            let decision = HotKeyPolicy.decide(type: .keyDown, keyCode: KeyCodes.tab, flags: [],
                                               text: "", timestamp: 0, state: state)
            XCTAssertEqual(decision, .pass, "raw \(raw)")
        }
        let combo: ModifierCombo = [.control, .option]
        XCTAssertEqual(preferences(["windowSwitcherModifier": combo.rawValue]).windowSwitcherModifier,
                       combo)
    }

    @MainActor func testNumbersOutsideTheirRangeFallBackToTheDefault() {
        let broken = preferences(["thumbnailSize": Double.nan, "windowSwitcherDelay": -5,
                                  "autoActivateDelay": 99_999_999,
                                  "backgroundColor": [Double.infinity, 0, 0, 1]])
        XCTAssertEqual(broken.thumbnailSize, 185)
        XCTAssertEqual(broken.windowSwitcherDelay, 80)
        XCTAssertEqual(broken.autoActivateDelay, 500)
        XCTAssertEqual(broken.backgroundColor, Preferences.defaultBackgroundColor)

        let valid = preferences(["thumbnailSize": 360.0, "windowSwitcherDelay": 5_000])
        XCTAssertEqual(valid.thumbnailSize, 360)
        XCTAssertEqual(valid.windowSwitcherDelay, 5_000)
    }
}
