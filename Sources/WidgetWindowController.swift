import AppKit
import Combine
import SwiftUI

final class DesktopWidgetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class WidgetWindowController: NSObject, NSWindowDelegate {
    private let panel: DesktopWidgetPanel
    private let hostingView: NSHostingView<DashboardView>
    private let settings: AppSettings
    private var cancellables = Set<AnyCancellable>()
    private var currentHeight: CGFloat = 390
    private var isRestoringOrResizing = false

    private let posXKey = "widgetPosX"
    private let posTopYKey = "widgetPosTopY"

    init(
        monitor: SystemMonitor,
        settings: AppSettings,
        onToggleDesktopWidget: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.settings = settings

        let initialRect = NSRect(x: 0, y: 0, width: DashboardView.widgetWidth, height: 390)
        let panel = DesktopWidgetPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .utilityWindow
        panel.isReleasedWhenClosed = false
        self.panel = panel

        // Placeholder root view; callbacks wired immediately below
        let placeholder = DashboardView(monitor: monitor, settings: settings, hostMode: .desktopWidget)
        self.hostingView = NSHostingView(rootView: placeholder)
        super.init()

        let rootView = DashboardView(
            monitor: monitor,
            settings: settings,
            hostMode: .desktopWidget,
            onHeightChange: { [weak self] newHeight in
                self?.updateHeight(to: newHeight)
            },
            onResetPosition: { [weak self] in
                self?.resetToDefaultPosition(animate: true)
            },
            onToggleDesktopWidget: onToggleDesktopWidget,
            onQuit: onQuit
        )
        hostingView.rootView = rootView
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = NSRect(origin: .zero, size: initialRect.size)

        panel.contentView = hostingView
        panel.delegate = self

        applyPlacementMode(settings.placementMode)
        restoreOrPlaceDefault()

        settings.$placementMode
            .dropFirst()
            .sink { [weak self] mode in
                self?.applyPlacementMode(mode)
            }
            .store(in: &cancellables)

        settings.$isWidgetVisible
            .dropFirst()
            .sink { [weak self] visible in
                self?.setVisible(visible)
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func showIfEnabled() {
        setVisible(settings.isWidgetVisible)
    }

    func setVisible(_ visible: Bool) {
        if visible {
            applyPlacementMode(settings.placementMode)
            ensureOnScreen()
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }

    func bringToAttention() {
        settings.isWidgetVisible = true
        applyPlacementMode(settings.placementMode)
        ensureOnScreen()
        panel.orderFrontRegardless()
    }

    func applyPlacementMode(_ mode: WidgetPlacementMode) {
        switch mode {
        case .desktop:
            // Sits right above desktop icons (like native macOS Desktop Widgets), below all normal app windows
            let desktopIconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
            panel.level = NSWindow.Level(rawValue: desktopIconLevel + 1)
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        case .floating:
            // Floats cleanly above normal windows without stealing keyboard focus
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        }
        if settings.isWidgetVisible {
            panel.orderFrontRegardless()
        }
    }

    private func updateHeight(to rawHeight: CGFloat) {
        let clampedHeight = ceil(max(110, min(rawHeight, 820)))
        guard abs(clampedHeight - currentHeight) > 1.0 else { return }

        isRestoringOrResizing = true
        let oldFrame = panel.frame
        let topY = oldFrame.maxY
        var newY = topY - clampedHeight

        if let screen = panel.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            if newY < visible.minY + 8 {
                newY = visible.minY + 8
            }
        }

        let newFrame = NSRect(x: oldFrame.origin.x, y: newY, width: DashboardView.widgetWidth, height: clampedHeight)
        currentHeight = clampedHeight

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(newFrame, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                self?.isRestoringOrResizing = false
            }
        }
    }

    func resetToDefaultPosition(animate: Bool) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let margin: CGFloat = 18
        let x = visible.maxX - DashboardView.widgetWidth - margin
        let topY = visible.maxY - margin
        let y = topY - currentHeight
        let target = NSRect(x: x, y: y, width: DashboardView.widgetWidth, height: currentHeight)

        isRestoringOrResizing = true
        panel.setFrame(target, display: true, animate: animate)
        isRestoringOrResizing = false
        saveCurrentPosition()
    }

    private func restoreOrPlaceDefault() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: posXKey) != nil && defaults.object(forKey: posTopYKey) != nil {
            let savedX = CGFloat(defaults.double(forKey: posXKey))
            let savedTopY = CGFloat(defaults.double(forKey: posTopYKey))
            let y = savedTopY - currentHeight
            panel.setFrame(
                NSRect(x: savedX, y: y, width: DashboardView.widgetWidth, height: currentHeight),
                display: false
            )
            ensureOnScreen()
        } else {
            resetToDefaultPosition(animate: false)
        }
    }

    private func ensureOnScreen() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        let frame = panel.frame
        let intersectsAny = screens.contains { $0.visibleFrame.intersects(frame.insetBy(dx: 24, dy: 24)) }
        if !intersectsAny {
            resetToDefaultPosition(animate: false)
            return
        }

        if let screen = panel.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            var x = frame.origin.x
            var y = frame.origin.y
            x = min(max(x, visible.minX + 6), visible.maxX - frame.width - 6)
            y = min(max(y, visible.minY + 6), visible.maxY - frame.height - 6)
            if abs(x - frame.origin.x) > 1 || abs(y - frame.origin.y) > 1 {
                panel.setFrameOrigin(NSPoint(x: x, y: y))
            }
        }
    }

    private func saveCurrentPosition() {
        let defaults = UserDefaults.standard
        defaults.set(Double(panel.frame.origin.x), forKey: posXKey)
        defaults.set(Double(panel.frame.maxY), forKey: posTopYKey)
    }

    func windowDidMove(_ notification: Notification) {
        guard !isRestoringOrResizing else { return }
        saveCurrentPosition()
    }

    @objc private func handleScreenParametersChanged() {
        ensureOnScreen()
    }
}
