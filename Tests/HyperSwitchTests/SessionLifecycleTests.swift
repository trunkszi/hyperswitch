import CoreGraphics
import XCTest
@testable import HyperSwitch

/// What happens between the tap thread, the main actor and a session that has ended.
nonisolated final class SessionLifecycleTests: XCTestCase {

    private let begin = HotKeyDecision(swallow: true,
                                       action: .begin(mode: .appSwitcher, modifier: .command,
                                                      backwards: false),
                                       edit: .beginSession(.command))
    private let commit = HotKeyDecision(swallow: true, action: .commitAndClearModifier(.command),
                                        edit: .endSession)
    private let open: HotKeyState.Session = (true, .command, false)
    private let closed: HotKeyState.Session = (false, [], false)

    // MARK: - Ordering

    /// ⌘Tab, release, ⌘Tab again before the main actor has run once. Its reports about the
    /// first session arrive after the second has begun.
    func testALateReportCannotEndANewerSession() {
        let state = HotKeyState()
        _ = state.decide { _ in begin }
        _ = state.decide { _ in commit }
        _ = state.decide { _ in begin }

        state.publish(session: open)
        state.finishedPerforming(session: open)
        state.publish(session: closed)
        state.finishedPerforming(session: closed)
        XCTAssertTrue(state.current.isActive, "the second session was forgotten")

        state.finishedPerforming(session: open)
        XCTAssertTrue(state.current.isActive)
        XCTAssertEqual(state.current.activeModifier, .command)
    }

    func testALateReportCannotReviveAFinishedSession() {
        let state = HotKeyState()
        _ = state.decide { _ in begin }
        _ = state.decide { _ in commit }
        state.finishedPerforming(session: open)
        XCTAssertFalse(state.current.isActive)
        state.finishedPerforming(session: closed)
        XCTAssertFalse(state.current.isActive)
    }

    func testOnceCaughtUpTheMainActorIsAuthoritative() {
        let state = HotKeyState()
        _ = state.decide { _ in begin }
        state.finishedPerforming(session: (true, .command, true))
        XCTAssertTrue(state.current.isLatched)
        state.publish(session: closed)
        XCTAssertFalse(state.current.isActive)
    }

    // MARK: - Watchdog

    func testAMissingReleaseEndsTheSessionAfterTwoMisses() {
        var vitals = SessionVitals(startingAt: 0)
        XCTAssertNil(vitals.examine(at: 0.12, isLatched: false, modifierHeld: false))
        XCTAssertNil(vitals.examine(at: 0.36, isLatched: false, modifierHeld: false))
        XCTAssertNil(vitals.examine(at: 0.48, isLatched: false, modifierHeld: true))
        XCTAssertNil(vitals.examine(at: 0.60, isLatched: false, modifierHeld: false))
        XCTAssertEqual(vitals.examine(at: 0.72, isLatched: false, modifierHeld: false),
                       .modifierReleased)
    }

    func testInputRenewsTheIdleLimitButNotTheLifetime() {
        var vitals = SessionVitals(startingAt: 0)
        XCTAssertEqual(vitals.examine(at: 21, isLatched: false, modifierHeld: true), .idle)
        XCTAssertNil(vitals.examine(at: 21, isLatched: true, modifierHeld: false))
        vitals.noteInteraction(at: 295)
        XCTAssertNil(vitals.examine(at: 299, isLatched: false, modifierHeld: true))
        XCTAssertEqual(vitals.examine(at: 301, isLatched: false, modifierHeld: true),
                       .exceededLifetime)
    }

    // MARK: - Tap thread

    /// The state the tap leaves its thread in when Accessibility is revoked: a run loop with
    /// no tap in it. It has to sleep, and still has to be stoppable.
    func testTheTapThreadSleepsWithNothingInstalledAndStops() throws {
        let thread = TapThread()
        thread.start()
        XCTAssertNotNil(thread.waitUntilReady())
        let before = processorTime()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertLessThan(processorTime() - before, 0.1, "the thread is spinning")

        thread.stop()
        let deadline = Date().addingTimeInterval(1)
        while !thread.isFinished, Date() < deadline { usleep(1_000) }
        XCTAssertTrue(thread.isFinished)
    }

    private func processorTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }

    // MARK: - Cancelled switches

    @MainActor func testACancelledSwitchStopsPollingAtOnce() async {
        let checks = Counter()
        let task = Task { @MainActor in
            await SpaceSwitcher.poll(every: .milliseconds(20), within: .milliseconds(300)) {
                checks.value += 1
                return false
            }
        }
        task.cancel()
        let reached = await task.value
        XCTAssertFalse(reached)
        XCTAssertLessThanOrEqual(checks.value, 1)
    }

    @MainActor func testPollingSucceedsAsSoonAsTheConditionHolds() async {
        let checks = Counter()
        let reached = await SpaceSwitcher.poll(every: .milliseconds(1), within: .seconds(1)) {
            checks.value += 1
            return checks.value == 3
        }
        XCTAssertTrue(reached)
        XCTAssertEqual(checks.value, 3)
    }

    @MainActor private final class Counter { var value = 0 }

    // MARK: - One copy at a time

    func testASecondCopyIsTurnedAwayUntilTheFirstIsGone() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString).appending(path: "instance.lock")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        guard case .acquired(let first) = InstanceLock.acquire(at: url) else {
            return XCTFail("the first copy could not take the lock")
        }
        guard case .heldByAnotherInstance = InstanceLock.acquire(at: url) else {
            return XCTFail("a second copy was let in")
        }
        first.release()
        guard case .acquired(let second) = InstanceLock.acquire(at: url) else {
            return XCTFail("the lock outlived its owner")
        }
        second.release()
    }
}
