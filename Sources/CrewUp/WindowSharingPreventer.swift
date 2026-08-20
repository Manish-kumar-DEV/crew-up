import AppKit
import SwiftUI

/// Applies `window.sharingType = .none` to the containing NSWindow so that any
/// screen-capture tool — ScreenCaptureKit streams, QuickTime, Cluely, Interview
/// Coder, AirPlay mirroring — receives a solid black rectangle in place of the
/// window content. The protection is OS-enforced and cannot be bypassed from
/// user space.
///
/// Add as a `.background(WindowSharingPreventer())` modifier on any view. The
/// sharing type is set the moment the view is added to a window and stays in
/// effect for the window's lifetime.
struct WindowSharingPreventer: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { _SharingBlocker() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class _SharingBlocker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.sharingType = .none
        }
    }
}
