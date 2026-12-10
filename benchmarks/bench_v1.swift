import Darwin
import Foundation
import IOKit.ps

// Standalone micro-benchmark reproducing MacPulse v1's exact telemetry calls
func measureUs(_ label: String, iterations: Int, _ body: () -> Void) -> Double {
    // Warmup
    body()
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<iterations {
        body()
    }
    let end = DispatchTime.now().uptimeNanoseconds
    let avgUs = Double(end - start) / Double(iterations) / 1000.0
    print(String(format: "%-28s : %10.2f us/call (%d iters)", (label as NSString).utf8String!, avgUs, iterations))
    return avgUs
}

var prevTicks: [UInt32] = []
func v1SampleCPU() {
    var loadAvg = [Double](repeating: 0, count: 3)
    _ = getloadavg(&loadAvg, 3)
    var numCPUs: natural_t = 0
    var cpuInfo: processor_info_array_t?
    var numCpuInfo: mach_msg_type_number_t = 0
    let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &cpuInfo, &numCpuInfo)
    guard kr == KERN_SUCCESS, let info = cpuInfo else { return }
    defer {
        let size = vm_size_t(numCpuInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
    }
    let count = Int(numCpuInfo)
    var currentTicks = [UInt32](repeating: 0, count: count)
    for i in 0..<count { currentTicks[i] = UInt32(bitPattern: info[i]) }
    prevTicks = currentTicks
}

func v1SampleMemory() {
    var pageSize: vm_size_t = 0
    host_page_size(mach_host_self(), &pageSize)
    var vmStats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    _ = withUnsafeMutablePointer(to: &vmStats) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
        }
    }
    var swap = xsw_usage()
    var swapSize = MemoryLayout<xsw_usage>.stride
    _ = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
    var pLevel: Int32 = 0
    var pSize = MemoryLayout<Int32>.stride
    _ = sysctlbyname("kern.memorystatus_vm_pressure_level", &pLevel, &pSize, nil, 0)
    var hLevel: Int32 = 0
    _ = sysctlbyname("kern.memorystatus_level", &hLevel, &pSize, nil, 0)
}

func v1SampleNetwork() {
    var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return }
    defer { freeifaddrs(first) }
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    var rx: UInt64 = 0
    while let current = cursor {
        defer { cursor = current.pointee.ifa_next }
        guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK) else { continue }
        let name = String(cString: current.pointee.ifa_name)
        if name.hasPrefix("en"), let dataPtr = current.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
            rx &+= UInt64(dataPtr.pointee.ifi_ibytes)
        }
    }
    _ = rx
}

func v1SampleVolumes() {
    let keys: [URLResourceKey] = [
        .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        .volumeAvailableCapacityForImportantUsageKey, .volumeIsLocalKey,
        .volumeIsInternalKey, .volumeIsBrowsableKey, .volumeIsReadOnlyKey
    ]
    guard let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else { return }
    for url in urls {
        _ = try? url.resourceValues(forKeys: Set(keys))
    }
}

func v1SampleBattery() {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
    else { return }
    _ = list.count
}

func v1SampleUptime() {
    var bootTime = timeval()
    var size = MemoryLayout<timeval>.stride
    var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
    _ = sysctl(&mib, 2, &bootTime, &size, nil, 0)
}

func v1SampleProcesses() {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-Aceo", "pid=,pcpu=,rss=,comm="]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    let text = String(data: data, encoding: .utf8) ?? ""
    var count = 0
    for line in text.split(separator: "\n") {
        let s = Scanner(string: String(line))
        if s.scanInt32() != nil { count += 1 }
    }
    _ = count
}

print("=== MacPulse v1 Swift Telemetry Micro-Benchmark ===")
let cpuUs = measureUs("v1 CPU (host_processor_info)", iterations: 500) { v1SampleCPU() }
let memUs = measureUs("v1 Memory (host_stat64+names)", iterations: 500) { v1SampleMemory() }
let netUs = measureUs("v1 Network (getifaddrs)", iterations: 500) { v1SampleNetwork() }
let battUs = measureUs("v1 Battery (IOPS poll)", iterations: 200) { v1SampleBattery() }
let upUs = measureUs("v1 Uptime (sysctl)", iterations: 1000) { v1SampleUptime() }
let volUs = measureUs("v1 Volumes (URLResourceValues)", iterations: 50) { v1SampleVolumes() }
let procUs = measureUs("v1 TopProcs (/bin/ps+Scanner)", iterations: 10) { v1SampleProcesses() }

let steadyTickUs = cpuUs + memUs + netUs + battUs + upUs
let fullTickUs = steadyTickUs + volUs
let fullWithProcsUs = fullTickUs + procUs
print("---------------------------------------------------")
print(String(format: "v1 Steady Tick (no vol/proc) : %10.2f us", steadyTickUs))
print(String(format: "v1 Full Tick (+volumes)      : %10.2f us", fullTickUs))
print(String(format: "v1 Full Tick (+vol +procs)   : %10.2f us", fullWithProcsUs))
