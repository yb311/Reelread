import AppKit
import SwiftUI

/// The page draws its own header, so the window only keeps its three buttons, in line with it.
struct WindowChrome: NSViewRepresentable {
    @Binding var isFullScreen: Bool

    func makeNSView(context: Context) -> NSView { Anchor { isFullScreen = $0 } }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Anchor: NSView {
        private let changed: (Bool) -> Void
        private var observers: [any NSObjectProtocol] = []
        private var isFull = false
        private static let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]

        init(_ changed: @escaping (Bool) -> Void) { self.changed = changed; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            place()
            // The system lays them out again when the window changes its size, title or focus.
            for view in [window.standardWindowButton(.closeButton)?.superview?.superview] + Self.buttons.map({ window.standardWindowButton($0) }) {
                guard let view else { continue }
                view.postsFrameChangedNotifications = true
                observe(NSView.frameDidChangeNotification, view) { anchor in
                    anchor.place()
                    // The rest of the buttons may only follow after this one.
                    DispatchQueue.main.async { [weak anchor] in anchor?.place() }
                }
            }
            observe(NSWindow.didResizeNotification, window) { $0.place() }
            observe(NSWindow.didUpdateNotification, window) { $0.place() }
            // Nobody has asked to search yet.
            DispatchQueue.main.async { [weak window] in window?.makeFirstResponder(nil) }
            observe(NSWindow.willEnterFullScreenNotification, window) { $0.isFull = true; $0.changed(true) }
            observe(NSWindow.willExitFullScreenNotification, window) { $0.changed(false) }
            observe(NSWindow.didExitFullScreenNotification, window) { $0.isFull = false; $0.place() }
        }

        private func observe(_ name: Notification.Name, _ object: AnyObject, _ action: @escaping @MainActor (Anchor) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            })
        }

        /// The bar is as high as the header, so that its buttons sit in line with the others.
        private func place() {
            guard !isFull, let window, let bar = window.standardWindowButton(.closeButton)?.superview, let holder = bar.superview, let frame = holder.superview?.bounds else { return }
            let goal = CGRect(x: 0, y: frame.height - Theme.header, width: frame.width, height: Theme.header)
            // Each change is announced as well, so only what is not in its place is moved.
            if holder.frame != goal { holder.frame = goal }
            if bar.frame != holder.bounds { bar.frame = holder.bounds }
            for (n, kind) in Self.buttons.enumerated() {
                guard let button = window.standardWindowButton(kind) else { continue }
                let origin = CGPoint(x: 20 + 20 * CGFloat(n), y: ((Theme.header - button.frame.height) / 2).rounded())
                if button.frame.origin != origin { button.setFrameOrigin(origin) }
            }
        }
    }
}

/// The part of a header that has no buttons moves the window, and a double click makes it large.
struct WindowDragArea: View {
    var body: some View {
        Color.clear.contentShape(.rect)
            .gesture(WindowDragGesture())
            .simultaneousGesture(TapGesture(count: 2).onEnded { NSApp.keyWindow?.performZoom(nil) })
            .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    /// Room at the start of a header for the buttons of the window.
    @Entry var windowButtons: CGFloat = 0
}
