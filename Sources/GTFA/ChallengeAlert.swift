import AppKit
import SwiftUI

/// Tells the user a CAPTCHA window is waiting for them.
///
/// A fetch that runs into archive.today's or Sci-Hub's robot check opens a
/// ChallengeWindow, but by then the user has often switched to another app
/// and the window sits behind it unseen until it times out. So, alongside
/// the window: a small floating card in the top-right corner of the screen,
/// above every app and on every Space, plus a Dock bounce. It stays until the
/// check is solved, skipped or times out.
///
/// Not a macOS notification: Do Not Disturb (on all the time on this Mac)
/// hides those. And never focus-stealing: the card is a non-activating
/// panel, and GTFA comes forward only when the user clicks "Solve".
@MainActor
final class ChallengeAlert {
    static let shared = ChallengeAlert()

    private var panel: NSPanel?
    private weak var window: NSWindow?
    private var bounce: Int?

    func announce(site: String, window: NSWindow) {
        clear()
        self.window = window
        if !NSApp.isActive {
            bounce = NSApp.requestUserAttention(.criticalRequest)
        }

        let card = ChallengeCard(
            site: site,
            solve: { [weak self] in self?.showWindow() },
            skip: { [weak window] in window?.performClose(nil) })
        let host = NSHostingView(rootView: card)
        host.frame.size = host.fittingSize

        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.frame.size),
                            styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.contentView = host
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.maxX - host.frame.width - 16,
                                         y: screen.maxY - host.frame.height - 16))
        }
        // orderFrontRegardless shows it over other apps without activating GTFA.
        panel.orderFrontRegardless()
        self.panel = panel
    }

    /// The window is gone (solved, closed or timed out): take the card back.
    func clear() {
        if let bounce { NSApp.cancelUserAttentionRequest(bounce) }
        bounce = nil
        panel?.close()
        panel = nil
        window = nil
    }

    private func showWindow() {
        guard let window else { return }
        // The user clicked "Solve", so coming forward is what they asked for.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

private struct ChallengeCard: View {
    let site: String
    let solve: () -> Void
    let skip: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color(red: 0.23, green: 0.56, blue: 0.82))
            VStack(alignment: .leading, spacing: 6) {
                Text("GTFA needs a CAPTCHA")
                    .font(.system(size: 13, weight: .semibold))
                Text("\(site) wants a robot check. Solve it and the download carries on by itself.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Solve", action: solve)
                        .keyboardShortcut(.defaultAction)
                    Button("Skip", action: skip)
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.12)))
        .preferredColorScheme(.dark)
    }
}
