import AppKit
import Observation

/// The pointer's side of a session: which card it rests on, and the full-size preview that
/// follows once it has settled.
///
/// Also owns the rule that keeps pointer and keyboard from driving each other. The keyboard
/// clearing a preview re-fits the panel, which slides the cards out from under a pointer that
/// has not moved; its hovers are then an artefact of our own relayout and are ignored until
/// the pointer actually goes somewhere. See ``SwitcherModel/ignoresPointer``.
@MainActor
final class HoverPreview {
    private let model: SwitcherModel
    private var task: Task<Void, Never>?
    /// Bumped at both ends of a session, so a capture that outlives one cannot touch the next.
    private var token = 0

    private var screen: NSScreen?
    private var onInteraction: () -> Void = {}
    private var onResize: () -> Void = {}

    /// Where the pointer was when the keyboard last took over.
    private var pointerAnchor: CGPoint?

    /// The same 6 pt as the settling radius in ``HoverIntentTracker``: below that, a reading
    /// is hand tremor rather than an intention to look at something.
    private static let pointerWakeDistance: CGFloat = 6

    init(model: SwitcherModel) {
        self.model = model
    }

    func begin(on screen: NSScreen,
               onInteraction: @escaping () -> Void,
               onResize: @escaping () -> Void) {
        end()
        self.screen = screen
        self.onInteraction = onInteraction
        self.onResize = onResize
        watch(token: token)
    }

    func end() {
        token &+= 1
        task?.cancel()
        task = nil
        pointerAnchor = nil
    }

    /// Takes the preview down and stops listening to the pointer until it moves.
    func keyboardTookOver() {
        task?.cancel()
        model.ignoresPointer = true
        pointerAnchor = NSEvent.mouseLocation
        model.hoveredWindow = nil
        clearPreview()
    }

    /// Polled rather than driven by an event because the question is "has the mouse moved?",
    /// and the events that would answer it are exactly the ones that cannot be trusted here —
    /// `onHover` fires from our own relayout.
    func releasePointerIfMoved() {
        guard model.ignoresPointer, let anchor = pointerAnchor,
              PointerSuppression.shouldRelease(anchor: anchor,
                                               current: NSEvent.mouseLocation,
                                               beyond: Self.pointerWakeDistance)
        else { return }
        model.ignoresPointer = false
        pointerAnchor = nil
    }

    private func clearPreview() {
        // Unconditionally: this is the megabyte-sized capture, and nothing will draw it again
        // whatever `fullSizeWindow` says.
        model.fullSizeImage = nil
        guard model.fullSizeWindow != nil else { return }
        model.fullSizeWindow = nil
        onResize()
    }

    /// Follows `model.hoveredWindow` for as long as the session lasts.
    ///
    /// `withObservationTracking` fires once per change, so the re-arm at the end is not
    /// optional. The hop into a `Task` is what lets the new value be read: `onChange` runs
    /// *before* the mutation is committed.
    ///
    /// The tracking is unconditional and only the preview sits behind the preference:
    /// sweeping the pointer across the cards produces no keystrokes, so it has to count as
    /// input whether or not previews are on.
    private func watch(token: Int) {
        withObservationTracking {
            _ = model.hoveredWindow
        } onChange: {
            Task { @MainActor in
                guard self.token == token else { return }
                self.onInteraction()
                if self.model.appearance.showFullSizePreviewOnHover { self.hoverChanged() }
                self.watch(token: token)
            }
        }
    }

    private func hoverChanged() {
        task?.cancel()

        guard let id = model.hoveredWindow,
              let window = model.windows.first(where: { $0.id == id })
        else {
            clearPreview()
            return
        }
        guard let screen else { return }

        // Asked for at the size the view will draw it, in pixels: `FullSizePreview` owns
        // that sum, so calling it here is what stops a capture arriving at the wrong
        // resolution when the cap changes.
        let targetWidth = FullSizePreview.size(forAspectRatio: window.aspectRatio,
                                               on: screen).width * screen.backingScaleFactor
        let token = token
        var intent = HoverIntentTracker.preview(
            delayMilliseconds: model.appearance.fullSizePreviewDelay)

        task = Task {
            settling: while true {
                guard !Task.isCancelled, self.token == token,
                      self.model.hoveredWindow == id else { return }
                switch intent.update(candidate: id, point: NSEvent.mouseLocation,
                                     time: ProcessInfo.processInfo.systemUptime) {
                case .waiting: try? await Task.sleep(for: .milliseconds(50))
                case .ready: break settling
                case .abandoned: return
                }
            }

            // Captured before the panel grows, not after: presenting first and awaiting the
            // image afterwards is what made HyperDock's equivalent flash the *previous*
            // window's picture for a frame.
            let thumbnail = await ThumbnailEngine.shared.fullSize(window, targetWidth: targetWidth)
            guard !Task.isCancelled, self.token == token, self.model.hoveredWindow == id else { return }

            // Its own slot, not the tile's image. Written into `model.thumbnails` this
            // capture outlived every use it had: at `min(visibleFrame.width * 0.5, 900)`
            // pt × 2 it is roughly 1800×1126 BGRA, ~8 MB, and that dictionary is only ever
            // emptied by the next `begin` — so one hover-browse left one of these per card
            // hanging until the user opened the switcher again, or until the process died
            // if they never did. The engine's own prune cannot reach them either;
            // `ThumbnailEngine.fullSize` deliberately does not cache. Overwriting the tile
            // saved a ~340 KB copy of the small image and paid megabytes for it.
            //
            // The id travels with the image because `fullSizeWindow` is assigned even when
            // the capture came back nil; without it the view would pair a stale picture
            // with the window now under the pointer.
            self.model.fullSizeImage = thumbnail.map { (id: id, thumbnail: $0) }
            self.model.fullSizeWindow = id
            self.onResize()
        }
    }
}
