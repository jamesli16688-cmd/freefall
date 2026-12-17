import CoreGraphics
import Foundation

/// Where the command box (the popover with the ask field) opens.
///
/// On a MacBook with a camera notch and a full menu bar, macOS can put the
/// Freefall icon behind the notch or drop it, and then the popover has
/// nothing to hang from. The command box then opens as a floating window
/// instead. It also opens from the global shortcut and when Freefall is
/// opened again from the Dock, Finder or Spotlight.
public enum CommandBox {
    public enum Presentation: Equatable, Sendable { case popover, floating }

    /// The popover only when the icon's button is drawn, visible, on its
    /// screen and clear of the notch; the floating window otherwise.
    /// All rects in screen coordinates.
    public static func presentation(button: CGRect?, visible: Bool, screen: CGRect?, notch: CGRect?) -> Presentation {
        guard visible, let b = button, b.width > 0, b.height > 0, let s = screen,
              s.contains(CGPoint(x: b.midX, y: b.midY)) else { return .floating }
        if let n = notch, n.intersects(b) { return .floating }
        return .popover
    }

    /// The notch: the strip at the top between the two areas beside it
    /// (`NSScreen.auxiliaryTopLeftArea` and `auxiliaryTopRightArea`); nil on
    /// a screen without one.
    public static func notch(leftArea: CGRect?, rightArea: CGRect?) -> CGRect? {
        guard let l = leftArea, let r = rightArea, !l.isEmpty, !r.isEmpty, r.minX > l.maxX else { return nil }
        return CGRect(x: l.maxX, y: min(l.minY, r.minY), width: r.minX - l.maxX, height: max(l.height, r.height))
    }

    /// Why the open shortcut cannot work on this Mac, in plain words; nil
    /// when it can. `systemHeld`: macOS itself acts on it (an input-source
    /// shortcut, `SystemShortcuts.holds`). `registered`: false when another
    /// app already holds it. Checked every time the shortcuts are registered.
    public static func openShortcutProblem(open: Shortcut?, talk: Shortcut, stop: Shortcut?,
                                           systemHeld: Bool, registered: Bool = true) -> String? {
        guard let open else { return nil }
        let fix = "请在「设置 > 快捷键 > 打开命令框」中换一个。"
        if open == talk { return "\(open.display) 是你的说话快捷键，不能同时用来打开命令框。\(fix)" }
        if open == stop { return "\(open.display) 是你的停止快捷键，不能同时用来打开命令框。\(fix)" }
        if systemHeld { return "\(open.display) 在这台 Mac 上用于切换键盘输入法。\(fix)" }
        if !registered { return "\(open.display) 已被其他应用占用。\(fix)" }
        return nil
    }

    /// Window origin (bottom-left, AppKit screen coordinates) of the floating
    /// command box: centred, just under the menu bar of the screen's visible frame.
    public static func floatingOrigin(size: CGSize, visibleFrame v: CGRect, gap: CGFloat = 12) -> CGPoint {
        CGPoint(x: (v.midX - size.width / 2).rounded(), y: (v.maxY - size.height - gap).rounded())
    }
}
