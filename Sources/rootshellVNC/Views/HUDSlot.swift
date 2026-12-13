//
//  HUDSlot.swift
//  rootshellVNC
//
//  A place outside the remote screen for its HUD bar, for a host that shows
//  the screen scaled (a presenter preview) and keeps the bar at its own size.
//

#if canImport(UIKit)
import Observation
import UIKit

/// Where a remote screen view puts its HUD.
public enum VNCHUDPlacement {
    /// Over the screen, floating or docked.
    case overlay
    /// In the host's slot. The screen keeps its whole area.
    case slot(VNCHUDSlot)
    /// Not shown.
    case hidden

    var slot: VNCHUDSlot? {
        if case .slot(let slot) = self { return slot }
        return nil
    }

    var isHidden: Bool {
        if case .hidden = self { return true }
        return false
    }
}

/// Host-owned space for one HUD bar. Give `view` the width the bar may use
/// and `barHeight` as its height. The bar sits along its bottom, unscaled,
/// and does not drag. The view that claimed it last shows its bar there.
@MainActor
@Observable
public final class VNCHUDSlot {
    let slotView = HUDSlotView()

    public var view: UIView { slotView }

    /// The bar's height at the slot's width, drawer rows included; 0 with no bar.
    public internal(set) var barHeight: CGFloat = 0

    /// The width the bar lays out at.
    internal(set) var width: CGFloat = 0

    public init() {
        slotView.slot = self
    }
}

final class HUDSlotView: UIView {
    weak var slot: VNCHUDSlot?
    weak var owner: DraggableHUDOverlayHostView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        // Drawer rows open above the bar, past the slot's bounds.
        clipsToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        if let slot, abs(slot.width - width) > 0.5 {
            // Deferred: the bar's own view reads the width while updating.
            DispatchQueue.main.async { [weak slot] in
                if let slot, slot.width != width { slot.width = width }
            }
        }
        owner?.layoutBarInSlot()
    }

    /// The host may move the slot between containers under different view
    /// controllers. Its bar's controller leaves its parent before the move,
    /// so the view never enters a hierarchy outside its parent's.
    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        guard newSuperview !== superview else { return }
        owner?.detachHostController()
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        owner?.adoptHostController()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        owner?.adoptHostController()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        subviews.contains { !$0.isHidden && $0.frame.contains(point) }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        return view === self ? nil : view
    }
}

extension UIView {
    /// The view controller whose view hierarchy holds this view.
    func hudNearestViewController() -> UIViewController? {
        var responder: UIResponder? = next
        while let current = responder {
            if let controller = current as? UIViewController { return controller }
            responder = current.next
        }
        return nil
    }
}
#endif
