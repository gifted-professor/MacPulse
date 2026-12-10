import AppKit
import SwiftUI

// MARK: - Native macOS Frosted Glass Backdrop

struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var isEmphasized: Bool = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = isEmphasized
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
        nsView.isEmphasized = isEmphasized
        nsView.appearance = NSAppearance(named: .darkAqua)
    }
}

// MARK: - Theme Palette

struct ThemePalette {
    let tintTop: Color
    let tintBottom: Color
    let cardFill: Color
    let cardHoverFill: Color
    let cardBorder: Color
    let outerBorderTop: Color
    let outerBorderBottom: Color
    let material: NSVisualEffectView.Material

    static func forTheme(_ theme: GlassTheme) -> ThemePalette {
        switch theme {
        case .midnight:
            return ThemePalette(
                tintTop: Color(red: 0.08, green: 0.09, blue: 0.16).opacity(0.76),
                tintBottom: Color(red: 0.05, green: 0.06, blue: 0.11).opacity(0.84),
                cardFill: Color.white.opacity(0.065),
                cardHoverFill: Color.white.opacity(0.105),
                cardBorder: Color.white.opacity(0.09),
                outerBorderTop: Color.white.opacity(0.24),
                outerBorderBottom: Color.white.opacity(0.07),
                material: .hudWindow
            )
        case .obsidian:
            return ThemePalette(
                tintTop: Color(red: 0.06, green: 0.06, blue: 0.08).opacity(0.88),
                tintBottom: Color(red: 0.03, green: 0.03, blue: 0.05).opacity(0.92),
                cardFill: Color.white.opacity(0.055),
                cardHoverFill: Color.white.opacity(0.095),
                cardBorder: Color.white.opacity(0.08),
                outerBorderTop: Color.white.opacity(0.18),
                outerBorderBottom: Color.white.opacity(0.05),
                material: .popover
            )
        case .frosted:
            return ThemePalette(
                tintTop: Color(red: 0.11, green: 0.13, blue: 0.21).opacity(0.42),
                tintBottom: Color(red: 0.07, green: 0.09, blue: 0.15).opacity(0.52),
                cardFill: Color.white.opacity(0.085),
                cardHoverFill: Color.white.opacity(0.135),
                cardBorder: Color.white.opacity(0.14),
                outerBorderTop: Color.white.opacity(0.32),
                outerBorderBottom: Color.white.opacity(0.10),
                material: .hudWindow
            )
        }
    }
}

// MARK: - Circular Arc Gauge (CleanMyMac Signature Ring)

struct ArcGaugeView: View {
    let progress: Double
    let gradient: [Color]
    let lineWidth: CGFloat
    let size: CGFloat
    let centerText: String
    let centerSubtext: String?

    private var clamped: Double {
        min(max(progress, 0.015), 1.0)
    }

    var body: some View {
        ZStack {
            // Subtle background track (270-degree open arc)
            Circle()
                .trim(from: 0.125, to: 0.875)
                .stroke(
                    Color.white.opacity(0.10),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(90))

            // Active luminous arc
            Circle()
                .trim(from: 0.125, to: 0.125 + 0.75 * clamped)
                .stroke(
                    AngularGradient(
                        gradient: Gradient(colors: gradient),
                        center: .center,
                        startAngle: .degrees(45),
                        endAngle: .degrees(315)
                    ),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(90))
                .shadow(color: (gradient.first ?? .white).opacity(0.45), radius: 5, x: 0, y: 0)
                .animation(.easeOut(duration: 0.45), value: clamped)

            VStack(spacing: 1) {
                Text(centerText)
                    .font(.system(size: size * 0.25, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(.white)
                if let sub = centerSubtext {
                    Text(sub)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.55))
                }
            }
            .offset(y: 1)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Smooth Sparkline Waveform

struct SparklineView: View {
    let values: [Double]
    let maxValue: Double?
    let lineColor: Color
    let fillColors: [Color]

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let count = values.count
            let ceiling = max(maxValue ?? (values.max() ?? 1.0), 1.0)

            if count >= 2 && w > 4 && h > 4 {
                let points: [CGPoint] = values.enumerated().map { idx, val in
                    let x = w * CGFloat(idx) / CGFloat(count - 1)
                    let norm = min(max(val / ceiling, 0), 1)
                    let y = h - CGFloat(norm) * (h - 3) - 1.5
                    return CGPoint(x: x, y: y)
                }

                ZStack {
                    Path { path in
                        path.move(to: CGPoint(x: points.first!.x, y: h))
                        path.addLine(to: points.first!)
                        for i in 1..<points.count {
                            let prev = points[i - 1]
                            let curr = points[i]
                            let midX = (prev.x + curr.x) / 2
                            path.addCurve(
                                to: curr,
                                control1: CGPoint(x: midX, y: prev.y),
                                control2: CGPoint(x: midX, y: curr.y)
                            )
                        }
                        path.addLine(to: CGPoint(x: points.last!.x, y: h))
                        path.closeSubpath()
                    }
                    .fill(
                        LinearGradient(
                            colors: fillColors,
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    Path { path in
                        path.move(to: points.first!)
                        for i in 1..<points.count {
                            let prev = points[i - 1]
                            let curr = points[i]
                            let midX = (prev.x + curr.x) / 2
                            path.addCurve(
                                to: curr,
                                control1: CGPoint(x: midX, y: prev.y),
                                control2: CGPoint(x: midX, y: curr.y)
                            )
                        }
                    }
                    .stroke(
                        lineColor,
                        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
    }
}

// MARK: - Gradient Progress Bar

struct GradientBarView: View {
    let fraction: Double
    let colors: [Color]
    var height: CGFloat = 6

    private var clamped: Double {
        min(max(fraction, 0.02), 1.0)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.10))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: colors,
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(height, geo.size.width * clamped))
                    .shadow(color: (colors.last ?? .white).opacity(0.32), radius: 3, x: 0, y: 0)
                    .animation(.easeOut(duration: 0.4), value: clamped)
            }
        }
        .frame(height: height)
    }
}

// MARK: - Stacked Memory Breakdown Bar

struct MemoryBreakdownBar: View {
    let memory: MemoryMetrics

    var body: some View {
        let total = max(Double(memory.totalBytes), 1)
        let appF = Double(memory.appBytes) / total
        let wiredF = Double(memory.wiredBytes) / total
        let compF = Double(memory.compressedBytes) / total
        let cacheF = Double(memory.cachedBytes) / total

        GeometryReader { geo in
            let w = geo.size.width
            HStack(spacing: 1.5) {
                if appF > 0.005 {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(red: 0.56, green: 0.39, blue: 0.99))
                        .frame(width: max(3, w * appF))
                }
                if wiredF > 0.005 {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(red: 0.99, green: 0.45, blue: 0.56))
                        .frame(width: max(3, w * wiredF))
                }
                if compF > 0.005 {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(red: 0.98, green: 0.72, blue: 0.22))
                        .frame(width: max(3, w * compF))
                }
                if cacheF > 0.005 {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.55))
                        .frame(width: max(3, w * cacheF))
                }
                Spacer(minLength: 0)
            }
            .padding(1)
            .background(Capsule().fill(Color.white.opacity(0.08)))
            .clipShape(Capsule())
        }
        .frame(height: 8)
    }
}

// MARK: - Subtle Circular Icon Button

struct GlassIconButton: View {
    let systemName: String
    let tooltip: String
    var isActive: Bool = false
    var activeColor: Color = Color(red: 0.36, green: 0.78, blue: 1.0)
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(isActive ? activeColor : .white.opacity(isHovered ? 0.95 : 0.68))
                .frame(width: 24, height: 24)
                .background(
                    Circle()
                        .fill(isActive ? activeColor.opacity(0.18) : Color.white.opacity(isHovered ? 0.14 : 0.07))
                )
                .overlay(
                    Circle()
                        .stroke(isActive ? activeColor.opacity(0.45) : Color.white.opacity(0.10), lineWidth: 0.6)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(tooltip)
    }
}

// MARK: - Height Reporting Preference

struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}
