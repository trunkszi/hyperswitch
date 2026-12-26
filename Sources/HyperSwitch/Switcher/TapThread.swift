import Foundation

/// A thread whose only job is to own a run loop the event tap can live on.
///
/// `Thread` rather than a `DispatchQueue`: a `CGEventTap` needs a `CFRunLoop`, and a queue
/// has none of its own that outlives a single block.
nonisolated final class TapThread: Thread, @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private let loopLock = NSLock()
    private var storedLoop: CFRunLoop?

    /// The loop, once the thread has published it. Read from the main actor.
    var loop: CFRunLoop? {
        loopLock.withLock { storedLoop }
    }

    override init() {
        super.init()
        // It answers for every keystroke on the system, and callers wait on it to start.
        qualityOfService = .userInteractive
    }

    override func main() {
        Thread.current.name = "com.hyperswitch.HyperSwitch.hotkey-tap"
        let current = CFRunLoopGetCurrent()

        // A run loop with nothing in it does not wait, it returns. The tap's own source is
        // absent before the installer adds it, after it is removed, and from the moment the
        // system invalidates the port because Accessibility was revoked; this one, which
        // never fires, is what makes the thread sleep through all three.
        var context = CFRunLoopSourceContext()
        context.perform = { _ in }
        let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
        CFRunLoopAddSource(current, keepAlive, .commonModes)

        loopLock.withLock { storedLoop = current }
        ready.signal()
        CFRunLoopRun()
    }

    /// Blocks until the thread has a run loop to hand out. Called once, from the installer.
    func waitUntilReady() -> CFRunLoop? {
        // 2 seconds is a formality — the thread publishes its loop almost at once — but it
        // means a scheduler pathology degrades to "no hotkeys" rather than to a permanently
        // blocked launch.
        guard ready.wait(timeout: .now() + 2) == .success else { return nil }
        return loop
    }

    /// Ends the thread.
    ///
    /// Queued onto the loop rather than calling `CFRunLoopStop` from here, which is lost if
    /// the loop has published itself but not begun to run.
    func stop() {
        guard let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) {
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
        CFRunLoopWakeUp(loop)
    }
}
