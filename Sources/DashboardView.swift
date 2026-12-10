import AppKit
import SwiftUI

enum DashboardHostMode {
    case desktopWidget
    case menuBarPopover
}

struct DashboardView: View {
    @ObservedObject var monitor: SystemMonitor
    @ObservedObject var settings: AppSettings
    let hostMode: DashboardHostMode

    var onHeightChange: ((CGFloat) -> Void)? = nil
    var onResetPosition: (() -> Void)? = nil
    var onToggleDesktopWidget: (() -> Void)? = nil
    var onQuit: (() -> Void)? = nil

    @State private var expandedSection: ExpandSection = .none
    @State private var hoveredCard: String? = nil

    static let widgetWidth: CGFloat = 356

    private var palette: ThemePalette {
        ThemePalette.forTheme(settings.glassTheme)
    }

    private var snap: SystemSnapshot {
        monitor.snapshot
    }

    var body: some View {
        let health = snap.healthSummary

        ZStack(alignment: .top) {
            // Native macOS vibrancy + dark luminous glass layer
            VisualEffectBackground(material: palette.material, blendingMode: .behindWindow)

            LinearGradient(
                colors: [palette.tintTop, palette.tintBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Subtle ambient health aura along top edge (CleanMyMac touch)
            RadialGradient(
                colors: [health.level.accentColor.opacity(0.20), Color.clear],
                center: .topLeading,
                startRadius: 6,
                endRadius: 210
            )
            .allowsHitTesting(false)

            VStack(spacing: 10) {
                headerBar(health: health)

                if settings.isCompactMode && hostMode == .desktopWidget {
                    compactBody
                } else {
                    fullBody
                }

                if expandedSection == .settings {
                    settingsDrawer
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(14)
        }
        .frame(width: Self.widgetWidth)
        .fixedSize(horizontal: false, vertical: true)
        .clipShape(RoundedRectangle(cornerRadius: hostMode == .desktopWidget ? 20 : 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: hostMode == .desktopWidget ? 20 : 16, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [palette.outerBorderTop, palette.outerBorderBottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .background(
            GeometryReader { geo in
                Color.clear
                    .preference(key: ContentHeightKey.self, value: geo.size.height)
            }
        )
        .onPreferenceChange(ContentHeightKey.self) { height in
            if height > 60 {
                onHeightChange?(height)
            }
        }
        .onChange(of: expandedSection) { newValue in
            monitor.setProcessSamplingNeeded(newValue == .cpu || newValue == .memory)
        }
        .onChange(of: settings.refreshInterval) { newInterval in
            monitor.updateInterval(newInterval)
        }
    }

    // MARK: - Header

    private func headerBar(health: HealthSummary) -> some View {
        HStack(spacing: 10) {
            // Glowing status orb
            ZStack {
                Circle()
                    .fill(health.level.accentColor.opacity(0.24))
                    .frame(width: 24, height: 24)
                Circle()
                    .fill(health.level.accentColor)
                    .frame(width: 9, height: 9)
                    .shadow(color: health.level.accentColor.opacity(0.85), radius: 5)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(health.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)

                    if hostMode == .desktopWidget {
                        Text(settings.placementMode == .floating ? "置顶" : "桌面")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.white.opacity(0.65))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.white.opacity(0.09)))
                    }
                }

                Text(health.detail)
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundColor(.white.opacity(0.58))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                if hostMode == .desktopWidget {
                    GlassIconButton(
                        systemName: settings.placementMode == .floating ? "pin.fill" : "pin.slash",
                        tooltip: settings.placementMode == .floating ? "当前：悬浮置顶（点击切为贴在桌面）" : "当前：贴在桌面（点击切为悬浮置顶）",
                        isActive: settings.placementMode == .floating,
                        activeColor: Color(red: 0.36, green: 0.80, blue: 1.0)
                    ) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            settings.placementMode = (settings.placementMode == .floating) ? .desktop : .floating
                        }
                    }

                    GlassIconButton(
                        systemName: settings.isCompactMode ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                        tooltip: settings.isCompactMode ? "展开完整视图" : "切换精简模式",
                        isActive: settings.isCompactMode
                    ) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            settings.isCompactMode.toggle()
                            if settings.isCompactMode {
                                expandedSection = .none
                            }
                        }
                    }
                } else {
                    GlassIconButton(
                        systemName: settings.isWidgetVisible ? "macwindow.badge.plus" : "macwindow",
                        tooltip: settings.isWidgetVisible ? "隐藏桌面小组件" : "显示桌面小组件",
                        isActive: settings.isWidgetVisible,
                        activeColor: Color(red: 0.22, green: 0.87, blue: 0.57)
                    ) {
                        onToggleDesktopWidget?()
                    }
                }

                GlassIconButton(
                    systemName: "gearshape.fill",
                    tooltip: "小组件设置",
                    isActive: expandedSection == .settings
                ) {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                        expandedSection = (expandedSection == .settings) ? .none : .settings
                    }
                }
            }
        }
    }

    // MARK: - Full Bento Dashboard

    private var fullBody: some View {
        VStack(spacing: 10) {
            // Row 1: Side-by-side CPU & Memory CleanMyMac ring cards
            HStack(spacing: 10) {
                cpuCard
                memoryCard
            }

            // Expandable detail drawer for CPU or Memory
            if expandedSection == .cpu {
                cpuDetailDrawer
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if expandedSection == .memory {
                memoryDetailDrawer
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Row 2: Multi-drive Storage card
            storageCard

            // Row 3: Network & Thermal/Battery footer strip
            networkAndSystemBar
        }
    }

    // MARK: - Compact Mode

    private var compactBody: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                compactPill(
                    title: "CPU",
                    value: "\(Int(snap.cpu.totalPercent.rounded()))%",
                    fraction: snap.cpu.totalPercent / 100.0,
                    colors: [Color(red: 1.0, green: 0.31, blue: 0.56), Color(red: 1.0, green: 0.57, blue: 0.36)]
                )
                compactPill(
                    title: "内存",
                    value: "\(Int((Double(snap.memory.usedBytes) / 1_073_741_824.0).rounded())) / \(Formatters.memoryTotalShort(snap.memory.totalBytes))",
                    fraction: snap.memory.usedFraction,
                    colors: [Color(red: 0.55, green: 0.36, blue: 0.99), Color(red: 0.22, green: 0.74, blue: 0.97)]
                )
            }

            HStack(spacing: 10) {
                if let root = snap.volumes.first {
                    HStack(spacing: 6) {
                        Image(systemName: "internaldrive.fill")
                            .font(.system(size: 10))
                            .foregroundColor(diskColors(for: root).first ?? .cyan)
                        Text("主盘剩 \(Formatters.diskBytes(root.availableBytes))")
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundColor(.white.opacity(0.88))
                    }
                }
                Spacer()
                HStack(spacing: 8) {
                    Text("↓ \(Formatters.speed(snap.network.downloadBytesPerSec))")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundColor(Color(red: 0.24, green: 0.88, blue: 0.68))
                    Text("↑ \(Formatters.speed(snap.network.uploadBytesPerSec))")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundColor(Color(red: 0.45, green: 0.74, blue: 1.0))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(palette.cardFill))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(palette.cardBorder, lineWidth: 0.6))
        }
    }

    private func compactPill(title: String, value: String, fraction: Double, colors: [Color]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.65))
                Spacer()
                Text(value)
                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(.white)
            }
            GradientBarView(fraction: fraction, colors: colors, height: 5)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(palette.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(palette.cardBorder, lineWidth: 0.6))
    }

    // MARK: - CPU Card

    private var cpuCard: some View {
        let isSelected = expandedSection == .cpu
        let cpuColors = [Color(red: 1.0, green: 0.30, blue: 0.56), Color(red: 1.0, green: 0.57, blue: 0.34)]

        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                expandedSection = isSelected ? .none : .cpu
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "cpu.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(cpuColors[0])
                    Text("CPU")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.88))
                    Text("\(snap.cpu.coreCount)核")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.45))
                    Spacer()
                    Image(systemName: isSelected ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white.opacity(0.45))
                }

                HStack(spacing: 8) {
                    ArcGaugeView(
                        progress: snap.cpu.totalPercent / 100.0,
                        gradient: cpuColors,
                        lineWidth: 6.5,
                        size: 56,
                        centerText: "\(Int(snap.cpu.totalPercent.rounded()))%",
                        centerSubtext: "总占用"
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        SparklineView(
                            values: snap.cpu.history,
                            maxValue: 100.0,
                            lineColor: cpuColors[0],
                            fillColors: [cpuColors[0].opacity(0.32), cpuColors[0].opacity(0.02)]
                        )
                        .frame(height: 28)

                        HStack(spacing: 3) {
                            Text("负载")
                                .font(.system(size: 9.5))
                                .foregroundColor(.white.opacity(0.48))
                            Text(String(format: "%.1f", snap.cpu.loadAvg1m))
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundColor(.white.opacity(0.9))
                        }
                        .lineLimit(1)
                    }
                }

                HStack {
                    Text("用户 \(Int(snap.cpu.userPercent.rounded()))%")
                    Spacer()
                    Text("系统 \(Int(snap.cpu.systemPercent.rounded()))%")
                }
                .font(.system(size: 9.5, weight: .medium))
                .monospacedDigit()
                .foregroundColor(.white.opacity(0.55))
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected || hoveredCard == "cpu" ? palette.cardHoverFill : palette.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(isSelected ? cpuColors[0].opacity(0.55) : palette.cardBorder, lineWidth: isSelected ? 1 : 0.6)
            )
        }
        .buttonStyle(.plain)
        .onHover { hoveredCard = $0 ? "cpu" : (hoveredCard == "cpu" ? nil : hoveredCard) }
    }

    // MARK: - Memory Card

    private var memoryCard: some View {
        let isSelected = expandedSection == .memory
        let memColors = [Color(red: 0.56, green: 0.37, blue: 0.99), Color(red: 0.22, green: 0.75, blue: 0.98)]

        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                expandedSection = isSelected ? .none : .memory
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "memorychip.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(memColors[0])
                    Text("内存")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.88))
                    Spacer()
                    Image(systemName: isSelected ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white.opacity(0.45))
                }

                HStack(spacing: 8) {
                    ArcGaugeView(
                        progress: snap.memory.usedFraction,
                        gradient: memColors,
                        lineWidth: 6.5,
                        size: 56,
                        centerText: "\(Int(snap.memory.usedPercent.rounded()))%",
                        centerSubtext: Formatters.memoryTotalShort(snap.memory.totalBytes)
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Text(Formatters.memoryGB(snap.memory.usedBytes))
                            .font(.system(size: 13.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)

                        HStack(spacing: 4) {
                            Circle()
                                .fill(snap.memory.pressureLevel.color)
                                .frame(width: 6, height: 6)
                            Text(snap.memory.pressureLevel.label)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(snap.memory.pressureLevel.color)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(snap.memory.pressureLevel.color.opacity(0.14)))
                    }
                }

                HStack {
                    Text("压缩 \(Formatters.memoryGB(snap.memory.compressedBytes, compact: true))")
                    Spacer()
                    Text("Swap \(Formatters.memoryGB(snap.memory.swapUsedBytes, compact: true))")
                }
                .font(.system(size: 9.5, weight: .medium))
                .monospacedDigit()
                .foregroundColor(.white.opacity(0.55))
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected || hoveredCard == "mem" ? palette.cardHoverFill : palette.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(isSelected ? memColors[0].opacity(0.55) : palette.cardBorder, lineWidth: isSelected ? 1 : 0.6)
            )
        }
        .buttonStyle(.plain)
        .onHover { hoveredCard = $0 ? "mem" : (hoveredCard == "mem" ? nil : hoveredCard) }
    }

    // MARK: - Expandable CPU Drawer

    private var cpuDetailDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("高占用 CPU 进程")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                Spacer()
                Text(String(format: "负载 %.2f · %.2f · %.2f", snap.cpu.loadAvg1m, snap.cpu.loadAvg5m, snap.cpu.loadAvg15m))
                    .font(.system(size: 9.5))
                    .monospacedDigit()
                    .foregroundColor(.white.opacity(0.48))
            }

            if snap.topCPUProcesses.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini).colorScheme(.dark)
                    Text("正在读取进程数据…")
                        .font(.system(size: 10.5))
                        .foregroundColor(.white.opacity(0.55))
                }
                .padding(.vertical, 4)
            } else {
                VStack(spacing: 5) {
                    ForEach(snap.topCPUProcesses) { proc in
                        HStack(spacing: 8) {
                            Text(proc.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.white.opacity(0.88))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(String(format: "%.1f%%", proc.cpuPercent))
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundColor(proc.cpuPercent >= 50 ? Color(red: 1.0, green: 0.42, blue: 0.56) : .white.opacity(0.75))
                                .frame(width: 48, alignment: .trailing)
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
                } label: {
                    Label("打开活动监视器", systemImage: "arrow.up.right.square")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(Color(red: 0.56, green: 0.80, blue: 1.0))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.black.opacity(0.24)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Color(red: 1.0, green: 0.35, blue: 0.56).opacity(0.28), lineWidth: 0.7))
    }

    // MARK: - Expandable Memory Drawer

    private var memoryDetailDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("内存分布与占用 Top 5")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.85))
                Spacer()
                Text("剩余余量 \(snap.memory.headroomPercent)%")
                    .font(.system(size: 9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundColor(snap.memory.pressureLevel.color)
            }

            MemoryBreakdownBar(memory: snap.memory)

            HStack(spacing: 8) {
                legendDot(color: Color(red: 0.56, green: 0.39, blue: 0.99), label: "应用 \(Formatters.memoryGB(snap.memory.appBytes, compact: true))")
                legendDot(color: Color(red: 0.99, green: 0.45, blue: 0.56), label: "联动 \(Formatters.memoryGB(snap.memory.wiredBytes, compact: true))")
                legendDot(color: Color(red: 0.98, green: 0.72, blue: 0.22), label: "压缩 \(Formatters.memoryGB(snap.memory.compressedBytes, compact: true))")
                legendDot(color: Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.75), label: "缓存 \(Formatters.memoryGB(snap.memory.cachedBytes, compact: true))")
            }

            Divider().background(Color.white.opacity(0.08))

            if snap.topMemoryProcesses.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini).colorScheme(.dark)
                    Text("正在读取进程数据…")
                        .font(.system(size: 10.5))
                        .foregroundColor(.white.opacity(0.55))
                }
                .padding(.vertical, 4)
            } else {
                VStack(spacing: 5) {
                    ForEach(snap.topMemoryProcesses) { proc in
                        HStack(spacing: 8) {
                            Text(proc.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.white.opacity(0.88))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(Formatters.memoryGB(proc.memoryBytes))
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundColor(Color(red: 0.72, green: 0.65, blue: 1.0))
                                .frame(width: 56, alignment: .trailing)
                        }
                    }
                }
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.black.opacity(0.24)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Color(red: 0.56, green: 0.39, blue: 0.99).opacity(0.32), lineWidth: 0.7))
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .monospacedDigit()
                .foregroundColor(.white.opacity(0.68))
                .lineLimit(1)
        }
    }

    // MARK: - Storage Card (Macintosh HD + External Drives)

    private var storageCard: some View {
        let rootVol = snap.volumes.first(where: { $0.isSystemRoot }) ?? snap.volumes.first
        let extraVols = snap.volumes.filter { $0.id != rootVol?.id }

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "internaldrive.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(red: 0.16, green: 0.80, blue: 0.92))
                Text("存储空间")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white.opacity(0.88))

                Spacer()

                if extraVols.count > 0 {
                    Text("共 \(snap.volumes.count) 个卷宗 · 点击打开")
                        .font(.system(size: 9.5))
                        .foregroundColor(.white.opacity(0.42))
                }
            }

            if let root = rootVol {
                primaryVolumeRow(root)
            }

            if !extraVols.isEmpty {
                VStack(spacing: 6) {
                    ForEach(extraVols.prefix(4)) { vol in
                        secondaryVolumeRow(vol)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.cardBorder, lineWidth: 0.6))
    }

    private func primaryVolumeRow(_ vol: VolumeInfo) -> some View {
        let colors = diskColors(for: vol)
        return Button {
            NSWorkspace.shared.open(URL(fileURLWithPath: vol.path))
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(vol.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                    Text("可用 \(Formatters.diskBytes(vol.availableBytes))")
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(vol.statusLevel == .good ? .white : vol.statusLevel.accentColor)
                }

                GradientBarView(fraction: vol.usedFraction, colors: colors, height: 7)

                HStack {
                    Text("已用 \(Formatters.diskBytes(vol.usedBytes)) / \(Formatters.diskBytes(vol.totalBytes)) (\(Int(vol.usedPercent.rounded()))%)")
                        .font(.system(size: 9.5))
                        .monospacedDigit()
                        .foregroundColor(.white.opacity(0.54))
                    Spacer()
                    if vol.purgeableBytes >= 1_000_000_000 {
                        Text("+\(Formatters.diskBytes(vol.purgeableBytes)) 可释放")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(Color(red: 0.34, green: 0.85, blue: 0.96).opacity(0.85))
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func secondaryVolumeRow(_ vol: VolumeInfo) -> some View {
        let colors = diskColors(for: vol)
        return Button {
            NSWorkspace.shared.open(URL(fileURLWithPath: vol.path))
        } label: {
            HStack(spacing: 8) {
                Image(systemName: vol.isInternal ? "internaldrive" : "externaldrive.fill")
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.52))
                    .frame(width: 14)

                Text(vol.name)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.84))
                    .lineLimit(1)
                    .frame(width: 74, alignment: .leading)

                GradientBarView(fraction: vol.usedFraction, colors: colors, height: 5)

                Text("剩 \(Formatters.diskBytes(vol.availableBytes))")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(vol.statusLevel == .good ? .white.opacity(0.75) : vol.statusLevel.accentColor)
                    .frame(width: 68, alignment: .trailing)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func diskColors(for vol: VolumeInfo) -> [Color] {
        switch vol.statusLevel {
        case .good:
            return [Color(red: 0.08, green: 0.72, blue: 0.88), Color(red: 0.22, green: 0.88, blue: 0.66)]
        case .caution:
            return [Color(red: 0.97, green: 0.64, blue: 0.16), Color(red: 1.0, green: 0.78, blue: 0.26)]
        case .critical:
            return [Color(red: 0.96, green: 0.28, blue: 0.42), Color(red: 1.0, green: 0.46, blue: 0.36)]
        }
    }

    // MARK: - Network & Thermal / Battery Footer

    private var networkAndSystemBar: some View {
        HStack(spacing: 10) {
            // Network speed card
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(Color(red: 0.20, green: 0.88, blue: 0.65))
                        Text(Formatters.speed(snap.network.downloadBytesPerSec))
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(.white)
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(Color(red: 0.46, green: 0.74, blue: 1.0))
                        Text(Formatters.speed(snap.network.uploadBytesPerSec))
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(.white.opacity(0.74))
                    }
                }

                Spacer(minLength: 2)

                SparklineView(
                    values: snap.network.downloadHistory,
                    maxValue: max((snap.network.downloadHistory.max() ?? 0) * 1.15, 65536),
                    lineColor: Color(red: 0.20, green: 0.88, blue: 0.65),
                    fillColors: [Color(red: 0.20, green: 0.88, blue: 0.65).opacity(0.30), Color.clear]
                )
                .frame(width: 58, height: 26)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(palette.cardFill))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(palette.cardBorder, lineWidth: 0.6))

            // Right badge: Battery (MacBook) OR Thermal + Uptime (Desktop Mac)
            if let batt = snap.battery {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: batt.isCharging ? "battery.100.bolt" : "battery.75")
                            .font(.system(size: 10.5))
                            .foregroundColor(batt.percent <= 20 ? Color(red: 0.99, green: 0.36, blue: 0.42) : Color(red: 0.22, green: 0.87, blue: 0.57))
                        Text("\(batt.percent)%")
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(.white)
                    }
                    Text(batt.isCharging ? "充电中" : (batt.isPluggedIn ? "电源供电" : "电池供电"))
                        .font(.system(size: 9.5))
                        .foregroundColor(.white.opacity(0.54))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .frame(width: 106, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(palette.cardFill))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(palette.cardBorder, lineWidth: 0.6))
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: "thermometer.medium")
                            .font(.system(size: 10.5))
                            .foregroundColor(snap.thermal.color)
                        Text(snap.thermal.label)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    Text("已运行 \(Formatters.uptime(snap.uptimeSeconds))")
                        .font(.system(size: 9.5))
                        .monospacedDigit()
                        .foregroundColor(.white.opacity(0.54))
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .frame(width: 118, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(palette.cardFill))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(palette.cardBorder, lineWidth: 0.6))
            }
        }
    }

    // MARK: - Inline Settings Drawer

    private var settingsDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("MacPulse 设置")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white)
                Spacer()
                Text("原生轻量监控")
                    .font(.system(size: 9.5))
                    .foregroundColor(.white.opacity(0.42))
            }

            // Placement Mode
            settingRow(title: "桌面层级") {
                HStack(spacing: 4) {
                    ForEach(WidgetPlacementMode.allCases) { mode in
                        chipButton(title: mode.title, selected: settings.placementMode == mode) {
                            settings.placementMode = mode
                        }
                    }
                }
            }

            // Glass Theme
            settingRow(title: "玻璃风格") {
                HStack(spacing: 4) {
                    ForEach(GlassTheme.allCases) { theme in
                        chipButton(title: theme.title, selected: settings.glassTheme == theme) {
                            settings.glassTheme = theme
                        }
                    }
                }
            }

            // Refresh Rate
            settingRow(title: "刷新间隔") {
                HStack(spacing: 4) {
                    ForEach([1.0, 2.0, 3.0, 5.0], id: \.self) { sec in
                        chipButton(title: "\(Int(sec))秒", selected: abs(settings.refreshInterval - sec) < 0.1) {
                            settings.refreshInterval = sec
                        }
                    }
                }
            }

            // Menu Bar Display
            settingRow(title: "顶部状态栏") {
                HStack(spacing: 4) {
                    ForEach(MenuBarStyle.allCases) { style in
                        chipButton(title: style.title, selected: settings.menuBarStyle == style) {
                            settings.menuBarStyle = style
                        }
                    }
                }
            }

            // Launch at login toggle
            HStack {
                Text("开机自动启动")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
                Spacer()
                Toggle("", isOn: $settings.launchAtLogin)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }

            Divider().background(Color.white.opacity(0.09))

            HStack(spacing: 8) {
                if let onReset = onResetPosition {
                    Button(action: onReset) {
                        Text("重置位置")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.8))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                }

                if let onToggle = onToggleDesktopWidget {
                    Button(action: onToggle) {
                        Text(settings.isWidgetVisible ? "隐藏组件" : "显示组件")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.8))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if let onQuit = onQuit {
                    Button(action: onQuit) {
                        Text("退出")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.50))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color(red: 1.0, green: 0.35, blue: 0.42).opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.black.opacity(0.28)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.7))
    }

    private func settingRow<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(.white.opacity(0.72))
            Spacer()
            content()
        }
    }

    private func chipButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9.5, weight: selected ? .semibold : .medium))
                .foregroundColor(selected ? .white : .white.opacity(0.60))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? Color(red: 0.36, green: 0.65, blue: 1.0).opacity(0.32) : Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(selected ? Color(red: 0.42, green: 0.78, blue: 1.0).opacity(0.55) : Color.clear, lineWidth: 0.7)
                )
        }
        .buttonStyle(.plain)
    }
}
