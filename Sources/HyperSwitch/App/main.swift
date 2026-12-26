import AppKit

// Top-level code is only legal in a file named `main.swift`, which is the whole reason
// this one exists separately from `HyperSwitchApp.swift`. See the note there for why the
// app does not use a SwiftUI `App`/`Scene` at all.

let application = NSApplication.shared
let delegate = AppDelegate()

if HostProcess.isTestHost {
    // No delegate: launching and terminating are exactly the side effects a test host must
    // not have. See ``HostProcess``.
    application.setActivationPolicy(.prohibited)
} else {
    switch InstanceLock.acquire(at: InstanceLock.defaultURL) {
    case .acquired:
        break
    case .heldByAnotherInstance:
        // `exit`, not `terminate`: the delegate's teardown gives back hotkeys that belong
        // to the copy that is still running.
        Log.app.error("another copy of HyperSwitch is already running; exiting")
        exit(EXIT_SUCCESS)
    case .unavailable(let code):
        Log.app.error("could not take the instance lock (errno \(code)); continuing without it")
    }
    application.delegate = delegate
}
application.run()
