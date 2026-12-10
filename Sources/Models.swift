import Foundation
import SwiftUI

// MARK: - Overall Health

enum HealthLevel: Int, Comparable, Sendable {
    case good = 0
    case caution = 1
    case critical = 2

    static func < (lhs: HealthLevel, rhs: HealthLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var accentColor: Color {
        switch self {
        case .good:
            return Color(red: 0.22, green: 0.87, blue: 0.57)
        case .caution:
            return Color(red: 0.98, green: 0.72, blue: 0.22)
        case .critical:
            return Color(red: 0.99, green: 0.36, blue: 0.42)
        }
    }
}

struct HealthSummary: Sendable, Equatable {
    let level: HealthLevel
    let title: String
    let detail: String
}

// MARK: - Telemetry Models

struct CPUMetrics: Sendable, Equatable {
    var totalPercent: Double = 0
    var userPercent: Double = 0
    var systemPercent: Double = 0
    var idlePercent: Double = 100
    var loadAvg1m: Double = 0
    var loadAvg5m: Double = 0
    var loadAvg15m: Double = 0
    var coreCount: Int = ProcessInfo.processInfo.processorCount
    var chipName: String = "Apple Silicon"
    var history: [Double] = Array(repeating: 0, count: 32)
}

enum MemoryPressureLevel: Int, Sendable, Equatable {
    case normal = 1
    case warning = 2
    case critical = 4

    var label: String {
        switch self {
        case .normal: return "压力正常"
        case .warning: return "压力偏高"
        case .critical: return "内存紧张"
        }
    }

    var color: Color {
        switch self {
        case .normal: return Color(red: 0.22, green: 0.87, blue: 0.57)
        case .warning: return Color(red: 0.98, green: 0.72, blue: 0.22)
        case .critical: return Color(red: 0.99, green: 0.36, blue: 0.42)
        }
    }
}

struct MemoryMetrics: Sendable, Equatable {
    var totalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    var usedBytes: UInt64 = 0
    var appBytes: UInt64 = 0
    var wiredBytes: UInt64 = 0
    var compressedBytes: UInt64 = 0
    var cachedBytes: UInt64 = 0
    var freeBytes: UInt64 = 0
    var swapUsedBytes: UInt64 = 0
    var swapTotalBytes: UInt64 = 0
    var pressureLevel: MemoryPressureLevel = .normal
    var headroomPercent: Int = 100

    var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(usedBytes) / Double(totalBytes), 0), 1)
    }

    var usedPercent: Double {
        usedFraction * 100
    }
}

struct VolumeInfo: Identifiable, Sendable, Equatable {
    var id: String { path }
    let name: String
    let path: String
    let isInternal: Bool
    let isSystemRoot: Bool
    let totalBytes: Int64
    let availableBytes: Int64
    let purgeableBytes: Int64

    var usedBytes: Int64 {
        max(0, totalBytes - availableBytes)
    }

    var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(usedBytes) / Double(totalBytes), 0), 1)
    }

    var usedPercent: Double {
        usedFraction * 100
    }

    var availableGB: Double {
        Double(availableBytes) / 1_000_000_000.0
    }

    var statusLevel: HealthLevel {
        if isSystemRoot {
            if availableGB < 25 || usedPercent >= 93 { return .critical }
            if availableGB < 55 || usedPercent >= 86 { return .caution }
            return .good
        } else {
            if availableGB < 15 || usedPercent >= 95 { return .critical }
            if availableGB < 40 || usedPercent >= 88 { return .caution }
            return .good
        }
    }
}

struct NetworkMetrics: Sendable, Equatable {
    var downloadBytesPerSec: Double = 0
    var uploadBytesPerSec: Double = 0
    var interfaceLabel: String = "网络"
    var downloadHistory: [Double] = Array(repeating: 0, count: 28)
    var uploadHistory: [Double] = Array(repeating: 0, count: 28)
}

struct BatteryMetrics: Sendable, Equatable {
    let percent: Int
    let isCharging: Bool
    let isPluggedIn: Bool
    let timeRemainingMinutes: Int?
}

struct ProcessItem: Identifiable, Sendable, Equatable {
    let id: Int32
    let name: String
    let cpuPercent: Double
    let memoryBytes: UInt64
}

enum ThermalStatus: Sendable, Equatable {
    case nominal
    case fair
    case serious
    case critical

    var label: String {
        switch self {
        case .nominal: return "温控正常"
        case .fair: return "机身温热"
        case .serious: return "机身偏热"
        case .critical: return "温度过高"
        }
    }

    var shortLabel: String {
        switch self {
        case .nominal: return "正常"
        case .fair: return "温热"
        case .serious: return "偏热"
        case .critical: return "过热"
        }
    }

    var color: Color {
        switch self {
        case .nominal: return Color(red: 0.22, green: 0.87, blue: 0.57)
        case .fair: return Color(red: 0.98, green: 0.72, blue: 0.22)
        case .serious: return Color(red: 0.99, green: 0.52, blue: 0.24)
        case .critical: return Color(red: 0.99, green: 0.36, blue: 0.42)
        }
    }
}

struct SystemSnapshot: Sendable, Equatable {
    var cpu = CPUMetrics()
    var memory = MemoryMetrics()
    var volumes: [VolumeInfo] = []
    var network = NetworkMetrics()
    var battery: BatteryMetrics? = nil
    var thermal: ThermalStatus = .nominal
    var uptimeSeconds: TimeInterval = 0
    var topCPUProcesses: [ProcessItem] = []
    var topMemoryProcesses: [ProcessItem] = []
    var lastUpdated: Date = Date()

    var healthSummary: HealthSummary {
        var issues: [(HealthLevel, String, String)] = []

        // Check system disk
        if let root = volumes.first(where: { $0.isSystemRoot }) {
            let availStr = Formatters.diskBytes(root.availableBytes)
            if root.statusLevel == .critical {
                issues.append((.critical, "主盘空间不足", "\(root.name) 仅剩 \(availStr)"))
            } else if root.statusLevel == .caution {
                issues.append((.caution, "主盘空间偏紧", "\(root.name) 可用 \(availStr)"))
            }
        }

        // Check memory pressure & swap
        if memory.pressureLevel == .critical {
            issues.append((.critical, "内存非常紧张", "已用 \(Int(memory.usedPercent.rounded()))%，建议关闭空闲应用"))
        } else if memory.pressureLevel == .warning || memory.usedPercent >= 85 {
            issues.append((.caution, "内存占用偏高", "已用 \(Formatters.memoryGB(memory.usedBytes))，压缩 \(Formatters.memoryGB(memory.compressedBytes))"))
        } else if memory.swapUsedBytes >= 12 * 1024 * 1024 * 1024 {
            issues.append((.caution, "Swap 交换偏高", "当前 Swap \(Formatters.memoryGB(memory.swapUsedBytes))"))
        }

        // Check CPU load
        if cpu.totalPercent >= 88 {
            issues.append((.critical, "CPU 满载运行", "占用 \(Int(cpu.totalPercent.rounded()))%，负载 \(String(format: "%.1f", cpu.loadAvg1m))"))
        } else if cpu.totalPercent >= 70 {
            issues.append((.caution, "CPU 负载较高", "占用 \(Int(cpu.totalPercent.rounded()))%，负载 \(String(format: "%.1f", cpu.loadAvg1m))"))
        }

        // Check thermal
        if thermal == .critical {
            issues.append((.critical, "设备温度过高", "系统可能正在降频"))
        } else if thermal == .serious {
            issues.append((.caution, "设备温度偏高", "高负载散热中"))
        }

        if let worst = issues.sorted(by: { $0.0 > $1.0 }).first {
            return HealthSummary(level: worst.0, title: worst.1, detail: worst.2)
        }

        return HealthSummary(
            level: .good,
            title: "运行流畅",
            detail: "\(cpu.chipName) · 已运行 \(Formatters.uptime(uptimeSeconds))"
        )
    }
}

// MARK: - Preferences & Modes

enum WidgetPlacementMode: String, CaseIterable, Identifiable {
    case desktop = "desktop"
    case floating = "floating"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .desktop: return "贴在桌面"
        case .floating: return "悬浮置顶"
        }
    }

    var symbolName: String {
        switch self {
        case .desktop: return "macwindow.on.rectangle"
        case .floating: return "pin.fill"
        }
    }
}

enum MenuBarStyle: String, CaseIterable, Identifiable {
    case cpuAndRam = "cpu_ram"
    case cpuOnly = "cpu_only"
    case iconOnly = "icon_only"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cpuAndRam: return "CPU + 内存"
        case .cpuOnly: return "仅 CPU"
        case .iconOnly: return "仅图标"
        }
    }
}

enum GlassTheme: String, CaseIterable, Identifiable {
    case midnight = "midnight"
    case obsidian = "obsidian"
    case frosted = "frosted"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .midnight: return "星夜玻璃"
        case .obsidian: return "深邃磨砂"
        case .frosted: return "通透轻盈"
        }
    }
}

enum ExpandSection: Equatable {
    case none
    case cpu
    case memory
    case storage
    case settings
}

// MARK: - Formatting Helpers

enum Formatters {
    /// Decimal GB/TB matching macOS Finder & CleanMyMac for disks
    static func diskBytes(_ bytes: Int64) -> String {
        let absVal = Double(max(0, bytes))
        if absVal >= 1_000_000_000_000 {
            return String(format: "%.2f TB", absVal / 1_000_000_000_000)
        } else if absVal >= 100_000_000_000 {
            return String(format: "%.0f GB", absVal / 1_000_000_000)
        } else if absVal >= 1_000_000_000 {
            return String(format: "%.1f GB", absVal / 1_000_000_000)
        } else {
            return String(format: "%.0f MB", absVal / 1_000_000)
        }
    }

    /// Binary GiB/MiB matching macOS Activity Monitor for RAM
    static func memoryGB(_ bytes: UInt64, compact: Bool = false) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 10.0 {
            return compact ? String(format: "%.0fG", gb) : String(format: "%.1f GB", gb)
        } else if gb >= 1.0 {
            return compact ? String(format: "%.1fG", gb) : String(format: "%.1f GB", gb)
        } else {
            let mb = Double(bytes) / 1_048_576.0
            return compact ? String(format: "%.0fM", mb) : String(format: "%.0f MB", mb)
        }
    }

    static func memoryTotalShort(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        return String(format: "%.0f GB", gb.rounded())
    }

    static func speed(_ bytesPerSec: Double) -> String {
        if bytesPerSec < 1024 {
            return String(format: "%.0f B/s", max(0, bytesPerSec))
        } else if bytesPerSec < 1024 * 1024 {
            return String(format: "%.0f KB/s", bytesPerSec / 1024.0)
        } else if bytesPerSec < 100 * 1024 * 1024 {
            return String(format: "%.1f MB/s", bytesPerSec / (1024.0 * 1024.0))
        } else {
            return String(format: "%.0f MB/s", bytesPerSec / (1024.0 * 1024.0))
        }
    }

    static func uptime(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(0, Int(seconds) / 60)
        let days = totalMinutes / (60 * 24)
        let hours = (totalMinutes % (60 * 24)) / 60
        let mins = totalMinutes % 60
        if days > 0 {
            return "\(days)天\(hours)小时"
        } else if hours > 0 {
            return "\(hours)小时\(mins)分"
        } else {
            return "\(mins)分钟"
        }
    }
}
