import AppKit
import SwiftUI

/// Puts the app into a kiosk lockdown while `locked` is true and restores normal
/// window chrome when it returns to false. Attach as a `.background(WindowLockdown(...))`
/// modifier; the effect follows the containing NSWindow for its lifetime.
///
/// Lockdown = hidden traffic-light buttons, a non-resizable window sized to fill
/// the screen, and `NSApplication.presentationOptions` set to the standard kiosk
/// set — Dock and menu bar hidden, app switching / force-quit / log-out / hide
/// all suppressed.
///
/// This deliberately does *not* use native full-screen (`toggleFullScreen`):
/// combining that with kiosk `presentationOptions` throws an exception on macOS.
/// The kiosk options alone reclaim the whole screen.
///
/// macOS caveat: user space cannot fully trap Cmd-Q or a hard power-off without a
/// system extension. Lockdown raises the cost of leaving; the integrity monitor's
/// focus-loss and gaze detection remain the real backstop.
struct WindowLockdown: NSViewRepresentable {
    let locked: Bool

    func makeNSView(context: Context) -> NSView { _LockdownView() }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? _LockdownView)?.apply(locked: locked)
    }

    private final class _LockdownView: NSView {
        private var isLocked = false
        private var restoreFrame: NSRect?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply(locked: isLocked, force: true)
        }

        func apply(locked: Bool, force: Bool = false) {
            guard force || locked != isLocked else { return }
            isLocked = locked
            guard let window else { return }
            locked ? lock(window) : unlock(window)
        }

        private func lock(_ window: NSWindow) {
            restoreFrame = window.frame
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = true
            }
            window.styleMask.remove(.resizable)

            // Standard kiosk set: hideMenuBar requires hideDock (both present);
            // the disable* options are independent and combine cleanly.
            NSApp.presentationOptions = [
                .hideDock, .hideMenuBar, .disableAppleMenu,
                .disableProcessSwitching, .disableForceQuit,
                .disableSessionTermination, .disableHideApplication,
            ]
            if let screen = window.screen ?? NSScreen.main {
                window.setFrame(screen.frame, display: true)
            }
        }

        private func unlock(_ window: NSWindow) {
            NSApp.presentationOptions = []
            window.styleMask.insert(.resizable)
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = false
            }
            if let restoreFrame {
                window.setFrame(restoreFrame, display: true)
                self.restoreFrame = nil
            }
        }
    }
}
