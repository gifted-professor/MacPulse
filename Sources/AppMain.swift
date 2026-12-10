import AppKit
import Combine
import SwiftUI

@main
@MainActor
final class MacPulseApp: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var monitor: SystemMonitor!
    private var settings: AppSettings!
    private var widgetController: WidgetWindowController!
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var cancellables = Set<AnyCancellable>()

    private static var retainedDelegate: MacPulseApp?

    static func main() {
        let app = NSApplication.shared
        let delegate = MacPulseApp()
        retainedDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        settings = AppSettings()
        monitor = SystemMonitor()
        monitor.start(interval: settings.refreshInterval)

        setupDesktopWidget()
        setupMenuBar()
        bindStatusBarUpdates()

        widgetController.showIfEnabled()
    }

    private func setupDesktopWidget() {
        widgetController = WidgetWindowController(
            monitor: monitor,
            settings: settings,
            onToggleDesktopWidget: { [weak self] in
                self?.toggleDesktopWidget()
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            button.action = #selector(handleStatusBarClick(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            updateStatusBarTitle()
        }

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.delegate = self
        popover.contentSize = NSSize(width: DashboardView.widgetWidth, height: 420)
    }

    private func ensurePopoverContent() {
        guard popover.contentViewController == nil else { return }
        let popView = DashboardView(
            monitor: monitor,
            settings: settings,
            hostMode: .menuBarPopover,
            onHeightChange: { [weak self] h in
                self?.popover.contentSize = NSSize(width: DashboardView.widgetWidth, height: ceil(h))
            },
            onResetPosition: { [weak self] in
                self?.widgetController.resetToDefaultPosition(animate: true)
                self?.widgetController.bringToAttention()
            },
            onToggleDesktopWidget: { [weak self] in
                self?.toggleDesktopWidget()
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )
        popover.contentViewController = NSHostingController(rootView: popView)
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
    }

    private func bindStatusBarUpdates() {
        monitor.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusBarTitle()
            }
            .store(in: &cancellables)

        settings.$menuBarStyle
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusBarTitle()
            }
            .store(in: &cancellables)
    }

    private func updateStatusBarTitle() {
        guard let button = statusItem?.button else { return }
        let snap = monitor.snapshot

        let symbolName: String
        switch snap.healthSummary.level {
        case .good: symbolName = "waveform.path.ecg"
        case .caution: symbolName = "exclamationmark.triangle.fill"
        case .critical: symbolName = "exclamationmark.octagon.fill"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MacPulse") {
            let sizeCfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
            switch snap.healthSummary.level {
            case .good:
                let styled = img.withSymbolConfiguration(sizeCfg) ?? img
                styled.isTemplate = true
                button.image = styled
            case .caution:
                let colorCfg = sizeCfg.applying(NSImage.SymbolConfiguration(paletteColors: [NSColor.systemOrange]))
                let styled = img.withSymbolConfiguration(colorCfg) ?? img
                styled.isTemplate = false
                button.image = styled
            case .critical:
                let colorCfg = sizeCfg.applying(NSImage.SymbolConfiguration(paletteColors: [NSColor.systemRed]))
                let styled = img.withSymbolConfiguration(colorCfg) ?? img
                styled.isTemplate = false
                button.image = styled
            }
        }

        let cpuPct = Int(snap.cpu.totalPercent.rounded())
        let ramUsed = Formatters.memoryGB(snap.memory.usedBytes, compact: true)

        switch settings.menuBarStyle {
        case .cpuAndRam:
            button.title = " \(cpuPct)% · \(ramUsed)"
        case .cpuOnly:
            button.title = " \(cpuPct)%"
        case .iconOnly:
            button.title = ""
        }
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }

        if event.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover(sender)
        }
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            ensurePopoverContent()
            monitor.refreshNow()
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func toggleDesktopWidget() {
        settings.isWidgetVisible.toggle()
        if settings.isWidgetVisible {
            widgetController.bringToAttention()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()

        let showItem = NSMenuItem(
            title: settings.isWidgetVisible ? "隐藏桌面小组件" : "显示桌面小组件",
            action: #selector(menuToggleWidget),
            keyEquivalent: ""
        )
        showItem.target = self
        menu.addItem(showItem)

        let modeTitle = settings.placementMode == .floating ? "切换为「贴在桌面」" : "切换为「悬浮置顶」"
        let modeItem = NSMenuItem(title: modeTitle, action: #selector(menuTogglePlacement), keyEquivalent: "")
        modeItem.target = self
        menu.addItem(modeItem)

        let compactTitle = settings.isCompactMode ? "展开完整小组件" : "切换为精简模式"
        let compactItem = NSMenuItem(title: compactTitle, action: #selector(menuToggleCompact), keyEquivalent: "")
        compactItem.target = self
        menu.addItem(compactItem)

        let resetItem = NSMenuItem(title: "重置小组件位置", action: #selector(menuResetPosition), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        menu.addItem(.separator())

        let loginItem = NSMenuItem(
            title: "开机自动启动",
            action: #selector(menuToggleLaunchAtLogin),
            keyEquivalent: ""
        )
        loginItem.state = settings.launchAtLogin ? .on : .off
        loginItem.target = self
        menu.addItem(loginItem)

        let actMonItem = NSMenuItem(title: "打开活动监视器", action: #selector(menuOpenActivityMonitor), keyEquivalent: "")
        actMonItem.target = self
        menu.addItem(actMonItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 MacPulse", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuToggleWidget() {
        toggleDesktopWidget()
    }

    @objc private func menuTogglePlacement() {
        settings.placementMode = (settings.placementMode == .floating) ? .desktop : .floating
        widgetController.bringToAttention()
    }

    @objc private func menuToggleCompact() {
        settings.isCompactMode.toggle()
    }

    @objc private func menuResetPosition() {
        widgetController.resetToDefaultPosition(animate: true)
        widgetController.bringToAttention()
    }

    @objc private func menuToggleLaunchAtLogin() {
        settings.launchAtLogin.toggle()
    }

    @objc private func menuOpenActivityMonitor() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }
}
