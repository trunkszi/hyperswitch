import AppKit
import XCTest
@testable import HyperSwitch

/// The tests run inside HyperSwitch.app under the installed copy's bundle identifier, so
/// everything here is about that host leaving the installed copy alone.
nonisolated final class HostProcessTests: XCTestCase {

    func testRecognisesTheTestHostByAnyOfXCTestsVariables() {
        XCTAssertTrue(HostProcess.isTestHost(environment: ["XCTestConfigurationFilePath": ""]))
        XCTAssertTrue(HostProcess.isTestHost(environment: ["XCTestBundlePath": "x"]))
        XCTAssertTrue(HostProcess.isTestHost(environment: ["XCTestSessionIdentifier": "x"]))
        XCTAssertFalse(HostProcess.isTestHost(environment: ["PATH": "/usr/bin"]))
    }

    /// No delegate means no launch work and no termination work: nothing restores ⌘Tab,
    /// installs a tap or shows a window.
    @MainActor func testTheHostRunsWithoutTheApplicationDelegate() {
        XCTAssertTrue(HostProcess.isTestHost)
        XCTAssertNil(NSApp.delegate)
        XCTAssertNil(NSApp.mainMenu)
    }

    @MainActor func testSettingsWrittenHereNeverReachTheInstalledCopysDomain() {
        let real = "com.hyperswitch.HyperSwitch"
        XCTAssertNotEqual(HostProcess.defaultsDomain, real)
        let before = UserDefaults.standard.persistentDomain(forName: real) as NSDictionary?
        let preferences = Preferences.shared
        let old = preferences.showUsageHints
        preferences.showUsageHints.toggle()
        XCTAssertEqual(preferences.showUsageHints, !old)
        let after = UserDefaults.standard.persistentDomain(forName: real) as NSDictionary?
        XCTAssertEqual(before, after)
        HostProcess.defaults.removePersistentDomain(forName: HostProcess.defaultsDomain)
    }
}
