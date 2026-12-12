import AppKit

@MainActor
final class UsagePanel {
    private struct Anchor {
        let screen: NSScreen
        let x: CGFloat
        let bottom: CGFloat
    }

    private final class Window: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private let window: NSPanel
    private let content: NSViewController
    private var anchor: Anchor?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var lastDismissal: (time: TimeInterval, screen: NSScreen)?
    var isVisible: Bool { window.isVisible }

    init(content: NSViewController) {
        self.content = content
        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 328, height: 200),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        self.window = window
        window.title = "Codex 用量"
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let material = NSVisualEffectView()
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 13
        material.layer?.masksToBounds = true

        let hostedView = content.view
        hostedView.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(hostedView)
        NSLayoutConstraint.activate([
            hostedView.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            hostedView.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            hostedView.topAnchor.constraint(equalTo: material.topAnchor),
            hostedView.bottomAnchor.constraint(equalTo: material.bottomAnchor),
        ])
        window.contentView = material
    }

    func toggle(from button: NSStatusBarButton, event: NSEvent?) {
        guard let newAnchor = Self.anchor(for: button, event: event) else { return }
        if event?.type == .leftMouseDown, let event, let lastDismissal,
           event.timestamp == lastDismissal.time, newAnchor.screen.frame == lastDismissal.screen.frame {
            return
        }
        if isVisible, anchor?.screen.frame == newAnchor.screen.frame {
            dismiss()
            return
        }
        show(at: newAnchor)
    }

    func show(from button: NSStatusBarButton) {
        guard let anchor = Self.anchor(for: button, event: nil) else { return }
        show(at: anchor)
    }

    func layoutIfVisible() {
        if isVisible { layout() }
    }

    func dismiss() {
        window.orderOut(nil)
        anchor = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
    }

    private func show(at anchor: Anchor) {
        self.anchor = anchor
        layout()
        window.makeKeyAndOrderFront(nil)
        if localMonitor == nil { monitorDismissal() }
    }

    private func layout() {
        guard let anchor else { return }
        let size = content.view.fittingSize
        let frame = Self.panelFrame(size: size, x: anchor.x, bottom: anchor.bottom,
                                    visibleFrame: anchor.screen.visibleFrame)
        if window.frame != frame {
            window.setFrame(frame, display: true)
        }
    }

    static func panelFrame(size: CGSize, x: CGFloat, bottom: CGFloat, visibleFrame: CGRect) -> CGRect {
        let usable = visibleFrame.insetBy(dx: 6, dy: 6)
        let width = min(size.width, usable.width)
        let height = min(size.height, usable.height)
        let left = min(max(x - width / 2, usable.minX), usable.maxX - width)
        let top = min(max(bottom - 6, usable.minY + height), usable.maxY)
        return CGRect(x: left, y: top - height, width: width, height: height).integral
    }

    private static func anchor(for button: NSStatusBarButton, event: NSEvent?) -> Anchor? {
        let buttonFrame = button.window?.convertToScreen(button.convert(button.bounds, to: nil))
        if event?.type == .leftMouseDown {
            let point = NSEvent.mouseLocation
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
                if let buttonFrame, buttonFrame.contains(point) {
                    return Anchor(screen: screen, x: buttonFrame.midX, bottom: buttonFrame.minY)
                }
                // The menu bar on another display can mirror the status item without
                // changing the AppKit button's window. Anchor to the actual click there.
                return Anchor(screen: screen, x: point.x, bottom: min(point.y, screen.visibleFrame.maxY))
            }
        }
        guard let screen = button.window?.screen ?? NSScreen.main else { return nil }
        let frame = buttonFrame ?? screen.visibleFrame
        return Anchor(screen: screen, x: buttonFrame == nil ? frame.maxX : frame.midX,
                      bottom: buttonFrame == nil ? frame.maxY : frame.minY)
    }

    private func monitorDismissal() {
        let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [mouse, .keyDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.consumeLocalEvent(event) ?? false }
            return consumed ? nil : event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouse) { [weak self] event in
            MainActor.assumeIsolated { self?.handleOutsideClick(event) }
        }
    }

    private func consumeLocalEvent(_ event: NSEvent) -> Bool {
        if event.type == .keyDown {
            guard event.keyCode == 53, window.isKeyWindow else { return false }
            dismiss()
            return true
        }
        if event.window !== window {
            handleOutsideClick(event)
        }
        return false
    }

    private func handleOutsideClick(_ event: NSEvent) {
        guard isVisible, let anchor else { return }
        lastDismissal = (event.timestamp, anchor.screen)
        dismiss()
    }
}
