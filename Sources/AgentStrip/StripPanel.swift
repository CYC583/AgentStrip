import AgentStripCore
import AppKit
import Combine
import SwiftUI

/// Where the strip sits: an edge of a screen and a 0...1 position along it.
struct Placement: Codable, Equatable {
    var edge: StripEdge
    var along: Double
    var screen: String?

    static let `default` = Placement(edge: .left, along: 0.45, screen: nil)
}

final class StripPanel: NSPanel {
    override var canBecomeKey: Bool { true } // lets the detail popover take clicks
    override var canBecomeMain: Bool { false }

    /// Called once the user lets go after dragging the strip.
    var onDragEnded: (() -> Void)?
    private(set) var isDragging = false
    private var downLocation: NSPoint?

    /// A press that moves more than a few points becomes a native window drag (smooth, no re-layout);
    /// a press that does not is passed through as a click.
    override func sendEvent(_ event: NSEvent) {
        guard onDragEnded != nil else { return super.sendEvent(event) }
        switch event.type {
        case .leftMouseDown:
            downLocation = event.locationInWindow
            super.sendEvent(event)
        case .leftMouseDragged:
            if !isDragging, let start = downLocation,
               hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 {
                isDragging = true
                performDrag(with: event)
                // performDrag tracks the mouse until it is released.
                if NSEvent.pressedMouseButtons & 1 == 0 { finishDrag() }
                return
            }
            if !isDragging { super.sendEvent(event) }
        case .leftMouseUp:
            if isDragging { finishDrag() } else { super.sendEvent(event) }
            downLocation = nil
        default:
            super.sendEvent(event)
        }
    }

    private func finishDrag() {
        guard isDragging else { return }
        isDragging = false
        downLocation = nil
        onDragEnded?()
    }
}

/// Owns the floating strip window: drag to move, snap to the nearest edge on release.
@MainActor
final class StripController {
    private let store: HUDStore
    private let panel: StripPanel
    private let requestPanel: StripPanel
    private var placement: Placement
    private var cancellables = Set<AnyCancellable>()
    private let margin: CGFloat = 4
    private static let key = "stripPlacement"

    init(store: HUDStore) {
        self.store = store
        placement = (UserDefaults.standard.data(forKey: Self.key))
            .flatMap { try? JSONDecoder().decode(Placement.self, from: $0) } ?? .default
        panel = StripPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = false

        requestPanel = StripPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        requestPanel.isFloatingPanel = true
        requestPanel.level = .statusBar
        requestPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        requestPanel.backgroundColor = .clear
        requestPanel.isOpaque = false
        requestPanel.hasShadow = false
        requestPanel.hidesOnDeactivate = false
        requestPanel.contentView = NSHostingView(rootView: RequestView(store: store, mesh: store.mesh))
        render()
        let a = AppearanceSettings.shared
        Publishers.Merge4(a.$mode.map { _ in () }, a.$size.map { _ in () }, a.$theme.map { _ in () }, a.$showPercent.map { _ in () })
            .dropFirst(4)
            .sink { [weak self] in DispatchQueue.main.async { self?.render() } }.store(in: &cancellables)

        // The approval card follows the queue: shown while anything is waiting, placed beside the strip.
        // Only something waiting on you gets a card; finished turns are a count on the strip.
        store.$pending.map(\.count).combineLatest(store.mesh.$approvals.map(\.count)).map { $0 + $1 }.removeDuplicates()
            .sink { [weak self] pending in
                // Let SwiftUI lay out the new card before measuring it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self?.updateRequestPanel(visible: pending > 0) }
            }
            .store(in: &cancellables)

        // Re-layout when the number of agents changes, and when displays change.
        store.$summaries.map(\.count).removeDuplicates().dropFirst()
            .sink { [weak self] _ in if self?.panel.isDragging == false { self?.render() } }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.render() }.store(in: &cancellables)
    }

    private func updateRequestPanel(visible: Bool) {
        guard visible else { requestPanel.orderOut(nil); return }
        guard let content = requestPanel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        let strip = panel.frame
        let area = (NSScreen.screens.first { $0.frame.intersects(strip) } ?? screen).visibleFrame
        var origin: NSPoint
        switch placement.edge {
        case .left where mode == .notch, .right where mode == .notch, .top where mode == .notch, .bottom where mode == .notch:
            origin = NSPoint(x: strip.midX - size.width / 2, y: strip.minY - size.height - 4)
        case .left: origin = NSPoint(x: strip.maxX + 4, y: strip.maxY - size.height)
        case .right: origin = NSPoint(x: strip.minX - size.width - 4, y: strip.maxY - size.height)
        case .top: origin = NSPoint(x: strip.minX, y: strip.minY - size.height - 4)
        case .bottom: origin = NSPoint(x: strip.minX, y: strip.maxY + 4)
        }
        origin.x = min(max(origin.x, area.minX + 4), area.maxX - size.width - 4)
        origin.y = min(max(origin.y, area.minY + 4), area.maxY - size.height - 4)
        requestPanel.setFrame(NSRect(origin: origin, size: size), display: true)
        requestPanel.orderFrontRegardless()
    }

    /// Whether the user wants the HUD shown (the menu-bar mode has no floating window even then).
    private var userWantsVisible = true
    var isVisible: Bool { userWantsVisible }
    func show() {
        userWantsVisible = true
        if mode != .menubar { panel.orderFrontRegardless() }
    }
    func hide() {
        userWantsVisible = false
        panel.orderOut(nil)
    }

    func resetPosition() {
        placement = .default
        save()
        render()
    }

    private var mode: AppearanceMode { AppearanceSettings.shared.mode }

    private func render() {
        switch mode {
        case .menubar:
            // Shown in the menu bar instead (AppDelegate draws it); no floating window.
            panel.orderOut(nil)
            return
        case .strip, .mini, .dynamic:
            panel.level = .statusBar
            panel.onDragEnded = { [weak self] in self?.dragEnded() }
            panel.contentView = mode == .dynamic
                ? NSHostingView(rootView: AnyView(DynamicView(store: store, edge: placement.edge)))
                : NSHostingView(rootView: AnyView(StripView(store: store, edge: placement.edge)))
            panel.setFrame(frame(for: placement), display: true)
            if userWantsVisible { panel.orderFrontRegardless() }
        case .notch:
            // Above the menu bar, fixed around the notch; it does not drag.
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
            panel.onDragEnded = nil
            let g = notchGeometry()
            panel.contentView = NSHostingView(rootView: NotchView(store: store, notchWidth: g.notchWidth, barHeight: g.barHeight) { [weak self] open in
                self?.resizeNotch(expanded: open)
            })
            resizeNotch(expanded: false)
        }
        renderedEdge = placement.edge
    }

    /// The notch's width and the menu bar height on the screen that has one (or the main screen without).
    private func notchGeometry() -> (screen: NSScreen, notchWidth: CGFloat, barHeight: CGFloat) {
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
        if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea, screen.safeAreaInsets.top > 0 {
            return (screen, r.minX - l.maxX, screen.safeAreaInsets.top)
        }
        return (screen, 0, max(24, screen.frame.maxY - screen.visibleFrame.maxY))
    }

    private func resizeNotch(expanded: Bool) {
        let g = notchGeometry()
        let perEar = CGFloat((store.summaries.count + 1) / 2)
        let earWidth = perEar * (g.barHeight - 2) + 28
        let width = max(g.notchWidth + earWidth * 2, expanded ? 380 : 0)
        // Collapsed it is exactly as tall as the notch, so nothing hangs below the menu bar.
        let height = g.barHeight + (expanded ? CGFloat(store.summaries.count) * 34 + 64 : 0)
        let frame = NSRect(x: g.screen.frame.midX - width / 2, y: g.screen.frame.maxY - height, width: width, height: height)
        panel.setFrame(frame, display: true, animate: false)
    }

    private var renderedEdge: StripEdge?

    private var screen: NSScreen {
        NSScreen.screens.first { $0.localizedName == placement.screen } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func frame(for p: Placement) -> NSRect {
        let size = Layout.windowSize(edge: p.edge, count: store.summaries.count)
        let area = screen.visibleFrame
        var origin = NSPoint.zero
        switch p.edge {
        case .left, .right:
            origin.x = p.edge == .left ? area.minX + margin : area.maxX - size.width - margin
            let travel = max(0, area.height - size.height)
            origin.y = area.minY + travel * (1 - p.along)
        case .top, .bottom:
            origin.y = p.edge == .bottom ? area.minY + margin : area.maxY - size.height - margin
            let travel = max(0, area.width - size.width)
            origin.x = area.minX + travel * p.along
        }
        return NSRect(origin: origin, size: size)
    }

    /// Snaps to whichever edge of the screen under the strip is closest.
    private func dragEnded() {
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        let target = NSScreen.screens.first { $0.frame.contains(center) } ?? screen
        let count = store.summaries.count
        let (edge, along) = Snap.settle(center: center, area: target.visibleFrame) { Layout.windowSize(edge: $0, count: count) }
        placement = Placement(edge: edge, along: along, screen: target.localizedName)
        save()
        // Same orientation: glide into place. New orientation: rebuild the view at its new shape.
        if edge == renderedEdge {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                panel.animator().setFrame(frame(for: placement), display: true)
            }
        } else {
            render()
        }
        if !store.pending.isEmpty || !store.mesh.approvals.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.updateRequestPanel(visible: true) } }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(placement) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}
