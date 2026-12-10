import Combine
import Darwin
import Foundation
import IOKit.ps
import SwiftUI

@MainActor
final class AppSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var placementMode: WidgetPlacementMode {
        didSet { defaults.set(placementMode.rawValue, forKey: "placementMode") }
    }

    @Published var isCompactMode: Bool {
        didSet { defaults.set(isCompactMode, forKey: "isCompactMode") }
    }

    @Published var isWidgetVisible: Bool {
        didSet { defaults.set(isWidgetVisible, forKey: "isWidgetVisible") }
    }

    @Published var refreshInterval: Double {
        didSet { defaults.set(refreshInterval, forKey: "refreshInterval") }
    }

    @Published var menuBarStyle: MenuBarStyle {
        didSet { defaults.set(menuBarStyle.rawValue, forKey: "menuBarStyle") }
    }

    @Published var glassTheme: GlassTheme {
        didSet { defaults.set(glassTheme.rawValue, forKey: "glassTheme") }
    }

    @Published var launchAtLogin: Bool {
        didSet {
            LaunchAtLoginManager.setEnabled(launchAtLogin)
        }
    }

    init() {
        let modeRaw = defaults.string(forKey: "placementMode") ?? WidgetPlacementMode.floating.rawValue
        self.placementMode = WidgetPlacementMode(rawValue: modeRaw) ?? .floating
        self.isCompactMode = defaults.bool(forKey: "isCompactMode")
        if defaults.object(forKey: "isWidgetVisible") == nil {
            self.isWidgetVisible = true
        } else {
            self.isWidgetVisible = defaults.bool(forKey: "isWidgetVisible")
        }
        let savedInterval = defaults.double(forKey: "refreshInterval")
        self.refreshInterval = savedInterval >= 1.0 ? savedInterval : 2.0
        let barRaw = defaults.string(forKey: "menuBarStyle") ?? MenuBarStyle.cpuAndRam.rawValue
        self.menuBarStyle = MenuBarStyle(rawValue: barRaw) ?? .cpuAndRam
        let themeRaw = defaults.string(forKey: "glassTheme") ?? GlassTheme.midnight.rawValue
        self.glassTheme = GlassTheme(rawValue: themeRaw) ?? .midnight
        self.launchAtLogin = LaunchAtLoginManager.isEnabled()
    }
}

@MainActor
final class SystemMonitor: ObservableObject {
    @Published private(set) var snapshot = SystemSnapshot()
    @Published var isSamplingProcesses: Bool = false

    private var timer: Timer?
    private var interval: TimeInterval = 2.0
    private var tickCount: Int = 0

    // CPU tick tracking
    private var previousCPUTicks: [UInt32] = []
    private let chipName: String

    // Network byte tracking (per-interface UInt32 counters to handle 4GiB wraparound cleanly)
    private var lastNetSampleTime: TimeInterval = 0
    private var lastNetCounters: [String: (rx: UInt32, tx: UInt32)] = [:]

    // Process sampling flag (only spawn `ps` when user opens CPU/Memory process drawer!)
    private var wantsProcessSampling: Bool = false
    private var lastProcessSampleTime: TimeInterval = 0
    private let processQueue = DispatchQueue(label: "com.giftedprofessor.macpulse.proc", qos: .utility)

    init() {
        self.chipName = Self.readChipName()
        self.snapshot.cpu.chipName = self.chipName
        self.snapshot.cpu.coreCount = ProcessInfo.processInfo.processorCount
        // Prime initial CPU and Network baselines immediately
        _ = sampleCPU()
        _ = sampleNetwork()
        sampleVolumes()
        sampleAll(forceVolumes: true)
    }

    func start(interval: TimeInterval = 2.0) {
        self.interval = max(1.0, interval)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleAll(forceVolumes: false)
            }
        }
        timer?.tolerance = min(0.4, self.interval * 0.2)
    }

    func updateInterval(_ newInterval: TimeInterval) {
        guard abs(newInterval - interval) > 0.05 else { return }
        start(interval: newInterval)
    }

    func setProcessSamplingNeeded(_ needed: Bool) {
        wantsProcessSampling = needed
        if needed {
            sampleTopProcesses(force: true)
        }
    }

    func refreshNow() {
        sampleAll(forceVolumes: true)
        if wantsProcessSampling {
            sampleTopProcesses(force: true)
        }
    }

    private func sampleAll(forceVolumes: Bool) {
        tickCount += 1

        var next = snapshot
        next.cpu = sampleCPU()
        next.memory = sampleMemory()
        next.network = sampleNetwork()
        next.battery = sampleBattery()
        next.thermal = sampleThermal()
        next.uptimeSeconds = sampleUptime()
        next.lastUpdated = Date()

        // Volumes only need polling every ~10 seconds (5 ticks at 2s)
        let volumeStride = max(1, Int(round(10.0 / interval)))
        if forceVolumes || tickCount % volumeStride == 0 || next.volumes.isEmpty {
            next.volumes = readVolumes()
        }

        snapshot = next

        if wantsProcessSampling {
            sampleTopProcesses(force: false)
        }
    }

    // MARK: - CPU (Pure Mach host_processor_info)

    private func sampleCPU() -> CPUMetrics {
        var metrics = snapshot.cpu
        metrics.chipName = chipName
        metrics.coreCount = ProcessInfo.processInfo.processorCount

        var loadAvg = [Double](repeating: 0, count: 3)
        if getloadavg(&loadAvg, 3) == 3 {
            metrics.loadAvg1m = loadAvg[0]
            metrics.loadAvg5m = loadAvg[1]
            metrics.loadAvg15m = loadAvg[2]
        }

        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCpuInfo
        )

        guard kr == KERN_SUCCESS, let info = cpuInfo else {
            return metrics
        }

        defer {
            let size = vm_size_t(numCpuInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }

        let count = Int(numCpuInfo)
        var currentTicks = [UInt32](repeating: 0, count: count)
        for i in 0..<count {
            currentTicks[i] = UInt32(bitPattern: info[i])
        }

        if previousCPUTicks.count == count && numCPUs > 0 {
            var userDelta: UInt64 = 0
            var sysDelta: UInt64 = 0
            var idleDelta: UInt64 = 0
            var niceDelta: UInt64 = 0

            let stride = Int(CPU_STATE_MAX)
            for cpu in 0..<Int(numCPUs) {
                let base = cpu * stride
                userDelta += UInt64(currentTicks[base + Int(CPU_STATE_USER)] &- previousCPUTicks[base + Int(CPU_STATE_USER)])
                sysDelta += UInt64(currentTicks[base + Int(CPU_STATE_SYSTEM)] &- previousCPUTicks[base + Int(CPU_STATE_SYSTEM)])
                idleDelta += UInt64(currentTicks[base + Int(CPU_STATE_IDLE)] &- previousCPUTicks[base + Int(CPU_STATE_IDLE)])
                niceDelta += UInt64(currentTicks[base + Int(CPU_STATE_NICE)] &- previousCPUTicks[base + Int(CPU_STATE_NICE)])
            }

            let totalDelta = userDelta + sysDelta + idleDelta + niceDelta
            if totalDelta > 0 {
                let uPct = Double(userDelta + niceDelta) / Double(totalDelta) * 100.0
                let sPct = Double(sysDelta) / Double(totalDelta) * 100.0
                let totalPct = min(100.0, max(0.0, uPct + sPct))
                metrics.userPercent = uPct
                metrics.systemPercent = sPct
                metrics.totalPercent = totalPct
                metrics.idlePercent = max(0.0, 100.0 - totalPct)

                var hist = metrics.history
                if hist.count >= 32 {
                    hist.removeFirst(hist.count - 31)
                }
                hist.append(totalPct)
                metrics.history = hist
            }
        }

        previousCPUTicks = currentTicks
        return metrics
    }

    // MARK: - Memory (Pure Mach host_statistics64 + sysctl)

    private func sampleMemory() -> MemoryMetrics {
        var mem = MemoryMetrics()
        let total = ProcessInfo.processInfo.physicalMemory
        mem.totalBytes = total

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let pSize = UInt64(pageSize > 0 ? pageSize : 16384)

        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }

        if kr == KERN_SUCCESS {
            let internalPages = UInt64(vmStats.internal_page_count)
            let purgeablePages = UInt64(vmStats.purgeable_count)
            let appPages = internalPages > purgeablePages ? (internalPages - purgeablePages) : 0
            let wiredPages = UInt64(vmStats.wire_count)
            let compressedPages = UInt64(vmStats.compressor_page_count)
            let cachedPages = UInt64(vmStats.external_page_count) + purgeablePages
            let freePages = UInt64(vmStats.free_count) + UInt64(vmStats.speculative_count)

            mem.appBytes = appPages * pSize
            mem.wiredBytes = wiredPages * pSize
            mem.compressedBytes = compressedPages * pSize
            mem.cachedBytes = cachedPages * pSize
            mem.freeBytes = freePages * pSize
            mem.usedBytes = min(total, mem.appBytes + mem.wiredBytes + mem.compressedBytes)
        }

        // Swap via vm.swapusage
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.stride
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            mem.swapUsedBytes = swap.xsu_used
            mem.swapTotalBytes = swap.xsu_total
        }

        // Kernel memory pressure level (1 = normal, 2 = warning, 4 = critical)
        if let pLevel = Self.sysctlInt32("kern.memorystatus_vm_pressure_level") {
            if pLevel >= 4 {
                mem.pressureLevel = .critical
            } else if pLevel >= 2 {
                mem.pressureLevel = .warning
            } else {
                mem.pressureLevel = .normal
            }
        }

        if let headroom = Self.sysctlInt32("kern.memorystatus_level") {
            mem.headroomPercent = max(0, min(100, Int(headroom)))
        }

        return mem
    }

    // MARK: - Volumes (APFS-accurate URLResourceValues)

    private func sampleVolumes() {
        snapshot.volumes = readVolumes()
    }

    private func readVolumes() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsLocalKey,
            .volumeIsInternalKey,
            .volumeIsBrowsableKey,
            .volumeIsReadOnlyKey
        ]

        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return []
        }

        var result: [VolumeInfo] = []
        var seenPaths = Set<String>()

        for url in urls {
            let path = url.path
            guard !seenPaths.contains(path) else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            guard values.volumeIsLocal == true else { continue }
            guard values.volumeIsBrowsable != false else { continue }
            if values.volumeIsReadOnly == true && path != "/" { continue }

            let total = Int64(values.volumeTotalCapacity ?? 0)
            guard total > 1_000_000_000 else { continue } // Ignore tiny <1GB virtual mounts

            let strictAvail = Int64(values.volumeAvailableCapacity ?? 0)
            let importantAvail = values.volumeAvailableCapacityForImportantUsage ?? strictAvail
            let clampedImportant = min(total, max(strictAvail, importantAvail))
            let purgeable = max(0, clampedImportant - strictAvail)

            let name = values.volumeName ?? url.lastPathComponent
            let isRoot = (path == "/")
            let isInternal = values.volumeIsInternal ?? isRoot

            seenPaths.insert(path)
            result.append(VolumeInfo(
                name: name,
                path: path,
                isInternal: isInternal,
                isSystemRoot: isRoot,
                totalBytes: total,
                availableBytes: strictAvail,
                purgeableBytes: purgeable
            ))
        }

        // System root first, then external drives sorted by capacity desc then name
        result.sort { lhs, rhs in
            if lhs.isSystemRoot != rhs.isSystemRoot { return lhs.isSystemRoot }
            if lhs.isInternal != rhs.isInternal { return lhs.isInternal }
            if lhs.totalBytes != rhs.totalBytes { return lhs.totalBytes > rhs.totalBytes }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        return result
    }

    // MARK: - Network (Pure BSD getifaddrs)

    private func sampleNetwork() -> NetworkMetrics {
        var net = snapshot.network
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return net
        }
        defer { freeifaddrs(first) }

        var currentCounters: [String: (rx: UInt32, tx: UInt32)] = [:]
        var activeEnNames: [String] = []

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr else { continue }
            guard addr.pointee.sa_family == UInt8(AF_LINK) else { continue }

            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp && isRunning && !isLoopback else { continue }

            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }

            if let dataPtr = current.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                let ibytes = dataPtr.pointee.ifi_ibytes
                let obytes = dataPtr.pointee.ifi_obytes
                if ibytes > 0 || obytes > 0 {
                    currentCounters[name] = (rx: ibytes, tx: obytes)
                    activeEnNames.append(name)
                }
            }
        }

        let now = ProcessInfo.processInfo.systemUptime
        if lastNetSampleTime > 0 {
            let dt = now - lastNetSampleTime
            if dt > 0.2 {
                var rxDelta: UInt64 = 0
                var txDelta: UInt64 = 0
                for (name, cur) in currentCounters {
                    if let prev = lastNetCounters[name] {
                        rxDelta += UInt64(cur.rx &- prev.rx)
                        txDelta += UInt64(cur.tx &- prev.tx)
                    }
                }
                let rxRate = Double(rxDelta) / dt
                let txRate = Double(txDelta) / dt

                net.downloadBytesPerSec = rxRate
                net.uploadBytesPerSec = txRate

                var dlHist = net.downloadHistory
                if dlHist.count >= 28 { dlHist.removeFirst(dlHist.count - 27) }
                dlHist.append(rxRate)
                net.downloadHistory = dlHist

                var ulHist = net.uploadHistory
                if ulHist.count >= 28 { ulHist.removeFirst(ulHist.count - 27) }
                ulHist.append(txRate)
                net.uploadHistory = ulHist
            }
        }

        if activeEnNames.contains("en0") {
            net.interfaceLabel = "网络"
        } else if !activeEnNames.isEmpty {
            net.interfaceLabel = activeEnNames.first ?? "网络"
        } else {
            net.interfaceLabel = "离线"
        }

        lastNetSampleTime = now
        lastNetCounters = currentCounters
        return net
    }

    // MARK: - Battery (IOKit PowerSources; returns nil on Desktop Macs)

    private func sampleBattery() -> BatteryMetrics? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              !list.isEmpty
        else {
            return nil
        }

        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            guard let type = desc[kIOPSTypeKey as String] as? String,
                  type == kIOPSInternalBatteryType as String
            else {
                continue
            }
            let current = desc[kIOPSCurrentCapacityKey as String] as? Int ?? 0
            let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int ?? 100
            let pct = maxCap > 0 ? min(100, max(0, Int((Double(current) / Double(maxCap) * 100.0).rounded()))) : 0
            let charging = (desc[kIOPSIsChargingKey as String] as? Bool) ?? false
            let sourceState = (desc[kIOPSPowerSourceStateKey as String] as? String) ?? ""
            let plugged = (sourceState == kIOPSACPowerValue as String)
            let timeRem = desc[kIOPSTimeToEmptyKey as String] as? Int
            let validTime = (timeRem != nil && timeRem! > 0 && timeRem! < 1440) ? timeRem : nil

            return BatteryMetrics(
                percent: pct,
                isCharging: charging,
                isPluggedIn: plugged,
                timeRemainingMinutes: validTime
            )
        }
        return nil
    }

    // MARK: - Thermal & Uptime

    private func sampleThermal() -> ThermalStatus {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }

    private func sampleUptime() -> TimeInterval {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        if sysctl(&mib, 2, &bootTime, &size, nil, 0) == 0 {
            let bootDate = Date(timeIntervalSince1970: Double(bootTime.tv_sec) + Double(bootTime.tv_usec) / 1_000_000.0)
            return max(0, Date().timeIntervalSince(bootDate))
        }
        return ProcessInfo.processInfo.systemUptime
    }

    // MARK: - On-Demand Top Processes (Only when CPU or Memory drawer is expanded!)

    private func sampleTopProcesses(force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if !force && (now - lastProcessSampleTime) < 3.5 { return }
        if isSamplingProcesses { return }

        lastProcessSampleTime = now
        isSamplingProcesses = true

        processQueue.async { [weak self] in
            let parsed = Self.runPsCommand()
            let topCPU = Array(parsed.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(5))
            let topMem = Array(parsed.sorted { $0.memoryBytes > $1.memoryBytes }.prefix(5))

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.snapshot.topCPUProcesses = topCPU
                self.snapshot.topMemoryProcesses = topMem
                self.isSamplingProcesses = false
            }
        }
    }

    private nonisolated static func runPsCommand() -> [ProcessItem] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-Aceo", "pid=,pcpu=,rss=,comm="]

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        guard let text = String(data: data, encoding: .utf8) else { return [] }

        // Group helper processes by display name? Keep individual entries with clean short names
        var items: [ProcessItem] = []
        items.reserveCapacity(128)

        for rawLine in text.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            // Parse first 3 whitespace-separated tokens (pid, pcpu, rss), rest is comm
            let scanner = Scanner(string: trimmed)
            scanner.charactersToBeSkipped = .whitespaces
            guard let pid = scanner.scanInt32(),
                  let cpu = scanner.scanDouble(),
                  let rssKB = scanner.scanUInt64()
            else { continue }

            let restIndex = scanner.currentIndex
            let rawComm = String(trimmed[restIndex...]).trimmingCharacters(in: .whitespaces)
            guard !rawComm.isEmpty else { continue }

            let baseName = URL(fileURLWithPath: rawComm).lastPathComponent
            if baseName == "ps" { continue }

            items.append(ProcessItem(
                id: pid,
                name: baseName,
                cpuPercent: cpu,
                memoryBytes: rssKB * 1024
            ))
        }

        return items
    }

    // MARK: - Sysctl Helpers

    private nonisolated static func readChipName() -> String {
        var size = 0
        if sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 {
                let raw = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty { return raw }
            }
        }
        return "Apple Silicon"
    }

    private nonisolated static func sysctlInt32(_ name: String) -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.stride
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }
}
