import Foundation

/// Lets exactly one copy of the app own the state every copy shares.
///
/// The settings domain and the system hotkeys are per user, not per process. A second copy
/// reads the first one's hotkey claims as the leftovers of a crash, hands ⌘Tab back while
/// the first is still using it, and may then record "off" as the state to restore.
///
/// `flock` rather than a search for running applications: taking it is atomic, so two
/// copies launched together cannot both win, and the kernel drops it however the owner dies.
nonisolated struct InstanceLock {
    enum Outcome {
        case acquired(InstanceLock)
        case heldByAnotherInstance
        case unavailable(errno: Int32)
    }

    /// Never closed. Closing it, or letting the process end, is what releases the lock.
    private let descriptor: Int32

    static func acquire(at url: URL) -> Outcome {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return .unavailable(errno: errno) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let reason = errno
            close(descriptor)
            return reason == EWOULDBLOCK ? .heldByAnotherInstance : .unavailable(errno: reason)
        }
        return .acquired(InstanceLock(descriptor: descriptor))
    }

    func release() { close(descriptor) }

    static var defaultURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "HyperSwitch", directoryHint: .isDirectory)
            .appending(path: "instance.lock")
    }
}
