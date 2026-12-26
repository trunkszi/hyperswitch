import Foundation

/// What this process is for: the app a person launched, or the shell XCTest loads into.
///
/// The unit tests are hosted by HyperSwitch.app itself, under the same bundle identifier as
/// the installed copy. Anything the host does at launch or on exit therefore lands on the
/// running app's settings and on the system ⌘Tab it is holding.
nonisolated enum HostProcess {
    static let isTestHost = isTestHost(environment: ProcessInfo.processInfo.environment)

    static func isTestHost(environment: [String: String]) -> Bool {
        ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
            .contains { environment[$0] != nil }
    }

    /// The defaults domain this process owns. A test host gets its own, so no test can read
    /// or write the settings of the copy the user is running.
    static let defaultsDomain: String = {
        let installed = "com.hyperswitch.HyperSwitch"
        return isTestHost ? installed + ".tests" : installed
    }()

    /// `UserDefaults` is documented thread-safe but is not annotated `Sendable`.
    nonisolated(unsafe) static let defaults: UserDefaults = {
        guard isTestHost else { return .standard }
        guard let suite = UserDefaults(suiteName: defaultsDomain) else {
            preconditionFailure("could not open the isolated test defaults domain")
        }
        return suite
    }()
}
