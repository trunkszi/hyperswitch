import XCTest
@testable import HyperSwitch

/// The system hotkeys outlive the process, so these drive the claims record against a fake
/// WindowServer and cut the process off at the worst moments.
nonisolated final class SymbolicHotKeyClaimsTests: XCTestCase {

    private final class FakeTable: SymbolicHotKeyTable, @unchecked Sendable {
        var enabled: [Int32: Bool]
        var refuses = false
        var writes = 0
        var beforeWrite: () -> Void = {}
        init(_ enabled: [Int32: Bool]) { self.enabled = enabled }
        func isEnabled(_ id: Int32) -> Bool { enabled[id] ?? false }
        func setEnabled(_ id: Int32, _ value: Bool) {
            beforeWrite()
            writes += 1
            if !refuses { enabled[id] = value }
        }
    }

    private let suite = "com.hyperswitch.HyperSwitch.tests.claims"
    private func store() -> UserDefaults { UserDefaults(suiteName: suite)! }

    override func setUp() { store().removePersistentDomain(forName: suite) }
    override func tearDown() { store().removePersistentDomain(forName: suite) }

    /// The crash window: by the time the system is changed, the original is already on disk.
    func testTheOriginalIsRecordedBeforeTheSystemIsTouched() {
        let table = FakeTable([1: true, 2: true])
        let store = store()
        var recorded: [String: Bool]?
        table.beforeWrite = {
            recorded = recorded ?? store.dictionary(forKey: SymbolicHotKeyClaims.storeKey) as? [String: Bool]
        }
        SymbolicHotKeyClaims(table: table, store: store).hold([1, 2], enabled: false)
        XCTAssertEqual(recorded, ["1": true, "2": true])
    }

    func testANewProcessRestoresWhatAKilledOneWasHolding() {
        let table = FakeTable([1: true, 2: true])
        SymbolicHotKeyClaims(table: table, store: store()).hold([1, 2], enabled: false)
        XCTAssertEqual(table.enabled, [1: false, 2: false])

        let next = SymbolicHotKeyClaims(table: table, store: store())
        XCTAssertFalse(next.isEmpty)
        next.releaseAll()
        XCTAssertEqual(table.enabled, [1: true, 2: true])
        XCTAssertTrue(SymbolicHotKeyClaims(table: table, store: store()).isEmpty)
    }

    func testEachHotkeyReturnsToItsOwnSetting() {
        let table = FakeTable([1: false, 2: true])
        let claims = SymbolicHotKeyClaims(table: table, store: store())
        claims.hold([1, 2], enabled: false)
        claims.hold([1, 2], enabled: false)
        claims.release([1, 2])
        XCTAssertEqual(table.enabled, [1: false, 2: true])
    }

    func testHoldingAgainWritesOnlyWhenSomethingChanged() {
        let table = FakeTable([1: true, 2: true])
        let claims = SymbolicHotKeyClaims(table: table, store: store())
        for _ in 0..<5 { claims.hold([1, 2], enabled: false) }
        XCTAssertEqual(table.writes, 2)
        table.enabled[1] = true
        claims.hold([1, 2], enabled: false)
        claims.release([1, 2])
        XCTAssertEqual(table.enabled, [1: true, 2: true])
    }

    func testReleasingWhatWasNeverClaimedLeavesTheUsersSettingAlone() {
        let table = FakeTable([1: false, 2: false])
        SymbolicHotKeyClaims(table: table, store: store()).release([1, 2])
        XCTAssertEqual(table.writes, 0)
    }

    /// Two switches to one desktop: the first to finish must not take the hotkey away from
    /// the second, and the second must not mistake the first's borrow for the user's setting.
    func testOverlappingBorrowsShareOneClaim() {
        let table = FakeTable([118: false])
        let claims = SymbolicHotKeyClaims(table: table, store: store())
        claims.borrow(118)
        claims.borrow(118)
        claims.giveBack(118)
        XCTAssertEqual(table.enabled[118], true)
        claims.giveBack(118)
        XCTAssertEqual(table.enabled[118], false)
        XCTAssertTrue(claims.isEmpty)
    }

    func testQuittingDuringABorrowReturnsItOnce() {
        let table = FakeTable([118: false])
        let claims = SymbolicHotKeyClaims(table: table, store: store())
        claims.borrow(118)
        claims.releaseAll()
        XCTAssertEqual(table.enabled[118], false)
        claims.giveBack(118)
        XCTAssertEqual(table.enabled[118], false)
    }

    func testARefusedRestoreStaysOnRecord() {
        let table = FakeTable([1: true])
        let claims = SymbolicHotKeyClaims(table: table, store: store())
        claims.hold([1], enabled: false)
        table.refuses = true
        claims.release([1])
        XCTAssertFalse(claims.isEmpty)
        table.refuses = false
        claims.release([1])
        XCTAssertEqual(table.enabled[1], true)
        XCTAssertTrue(claims.isEmpty)
    }

    /// Upgrading over a 1.0.1 that was killed while holding ⌘Tab.
    func testAClaimLeftByAnOlderVersionIsHonouredOnce() {
        let store = store()
        store.set(true, forKey: "systemCommandTabSuppressed")
        store.set(true, forKey: "systemCommandTabWasEnabled")
        let table = FakeTable([1: false, 2: false])
        SymbolicHotKeyClaims(table: table, store: store).releaseAll()
        XCTAssertEqual(table.enabled, [1: true, 2: true])
        XCTAssertNil(store.object(forKey: "systemCommandTabSuppressed"))
        XCTAssertTrue(SymbolicHotKeyClaims(table: table, store: store).isEmpty)
    }
}
