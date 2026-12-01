import AppKit
import SwiftUI

/// The lock screen's background. Transparent: the desktop behind the window, blurred (an AppKit behind-window effect),
/// with a light wash so the door reads on any wallpaper. Classic: the original frosted layer over the (empty) vault.
/// Nothing of the vault shows through either way: its contents are cleared on lock.
struct LockBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage(Pref.lockScreen) private var style = LockScreenStyle.classic.rawValue

    var body: some View {
        if style == LockScreenStyle.classic.rawValue {
            Rectangle().fill(.ultraThinMaterial)
        } else {
            transparent
        }
    }

    private var transparent: some View {
        ZStack {
            BehindWindowBlur()
            // The wash takes the clicks the controls on top don't, so none reach the vault underneath, and drags the
            // window from them: the window has no title bar and moves from its toolbar strip, which this covers.
            (scheme == .dark ? Color.black.opacity(0.28) : Color.white.opacity(0.22))
                .contentShape(.rect)
                .gesture(WindowDragGesture())
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// `NSVisualEffectView` blending with what's behind the window: SwiftUI's materials only blur the window's own content.
private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = ClickThroughEffectView()
        view.blendingMode = .behindWindow
        view.material = .fullScreenUI
        view.state = .active // stays blurred when the window isn't key
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Only draws: as an AppKit view it would otherwise win the hit test over the SwiftUI controls on top of it.
private final class ClickThroughEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The look of the lock screen (Settings › General › Lock screen).
enum LockScreenStyle: String, CaseIterable {
    /// As in the original Triwarden: a frosted layer over the empty vault, the vault door (with its optional full
    /// animation), and the gate's plates closing and parting.
    case classic
    /// The desktop blurred behind the window and the unlock field on it, no vault door. It comes and goes at once,
    /// with no animation: quicker, and lighter on the CPU and GPU.
    case transparent

    static var current: LockScreenStyle {
        LockScreenStyle(rawValue: UserDefaults.standard.string(forKey: Pref.lockScreen) ?? "") ?? .classic
    }

    /// Whether the vault door is drawn on the lock screen and the gate's plates: Classic only.
    static func showsDoor(style: String) -> Bool { (LockScreenStyle(rawValue: style) ?? .classic) == .classic }
    static var showsDoor: Bool { current == .classic }

    var title: LocalizedStringKey {
        switch self {
        case .classic: "Classic"
        case .transparent: "Transparent"
        }
    }
}
