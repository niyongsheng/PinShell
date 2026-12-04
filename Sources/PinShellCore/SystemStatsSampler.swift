import Darwin
import Foundation
import IOKit.ps

/// 单个进程的展示数据：CPU 为单核百分比（0–100），内存为 MB。
public struct SystemProcessStat: Equatable, Sendable {
    public let name: String
    public let cpu: Double
    public let memory: Double

    public init(name: String, cpu: Double, memory: Double) {
        self.name = name
        self.cpu = cpu
        self.memory = memory
    }
}

public struct SystemBatteryStat: Equatable, Sendable {
    public let level: Int
    public let charging: Bool
    public let minutesLeft: Int?

    public init(level: Int, charging: Bool, minutesLeft: Int?) {
        self.level = level
        self.charging = charging
        self.minutesLeft = minutesLeft
    }
}

/// 一次系统采样的快照；字段名与 system-monitor 的 `system:stats` 协议一致。
public struct SystemStatsSnapshot: Equatable, Sendable {
    public let cpu: Double
    public let cores: Int
    public let load: Double?
    public let memory: Double
    public let memUsed: Double
    public let memTotal: Double
    public let memPressure: String
    public let swapUsed: Double?
    public let swapTotal: Double?
    public let disk: Double
    public let diskUsed: Double
    public let diskTotal: Double
    public let netDown: Double
    public let netUp: Double
    public let battery: SystemBatteryStat?
    public let topCPU: [SystemProcessStat]
    public let topMem: [SystemProcessStat]

    public init(cpu: Double,
                cores: Int,
                load: Double?,
                memory: Double,
                memUsed: Double,
                memTotal: Double,
                memPressure: String,
                swapUsed: Double?,
                swapTotal: Double?,
                disk: Double,
                diskUsed: Double,
                diskTotal: Double,
                netDown: Double,
                netUp: Double,
                battery: SystemBatteryStat?,
                topCPU: [SystemProcessStat],
                topMem: [SystemProcessStat]) {
        self.cpu = cpu
        self.cores = cores
        self.load = load
        self.memory = memory
        self.memUsed = memUsed
        self.memTotal = memTotal
        self.memPressure = memPressure
        self.swapUsed = swapUsed
        self.swapTotal = swapTotal
        self.disk = disk
        self.diskUsed = diskUsed
        self.diskTotal = diskTotal
        self.netDown = netDown
        self.netUp = netUp
        self.battery = battery
        self.topCPU = topCPU
        self.topMem = topMem
    }

    /// 可直接交给 `JSONValue(any:)` / `JSONSerialization` 的字典。
    public func dictionary() -> [String: Any] {
        var result: [String: Any] = [
            "cpu": cpu,
            "cores": cores,
            "memory": memory,
            "memUsed": memUsed,
            "memTotal": memTotal,
            "memPressure": memPressure,
            "disk": disk,
            "diskUsed": diskUsed,
            "diskTotal": diskTotal,
            "netDown": netDown,
            "netUp": netUp,
            "topCPU": topCPU.map { ["name": $0.name, "cpu": $0.cpu] },
            "topMem": topMem.map { ["name": $0.name, "memory": $0.memory] }
        ]
        if let load { result["load"] = load }
        if let swapUsed, let swapTotal {
            result["swapUsed"] = swapUsed
            result["swapTotal"] = swapTotal
        }
        if let battery {
            var value: [String: Any] = [
                "level": battery.level,
                "charging": battery.charging
            ]
            if let minutesLeft = battery.minutesLeft {
                value["minutesLeft"] = minutesLeft
            }
            result["battery"] = value
        }
        return result
    }
}

/// 原生系统采样器。只读 sysctl / Mach / IOKit，不执行外部命令。
/// 需要在单一串行队列上使用；`reset()` 建立基线，之后每次 `snapshot()` 计算增量。
public final class SystemStatsSampler {
    private struct CPUSample {
        let active: UInt64
        let total: UInt64
        let cores: Int
    }

    private struct RawProcess {
        let pid: Int32
        let cpu: Double
        let memory: Double
        let fallbackName: String
    }

    private struct NetworkSample {
        var received: [String: UInt32] = [:]
        var sent: [String: UInt32] = [:]
    }

    private struct MemorySample {
        let usedGB: Double
        let totalGB: Double
        let percent: Double
        let pressure: String
        let swapUsed: Double?
        let swapTotal: Double?
    }

    private struct DiskSample {
        let usedGB: Double
        let totalGB: Double
        let percent: Double
    }

    private var lastCPU: CPUSample?
    private var lastNetwork: NetworkSample?
    private var lastTime: UInt64 = 0

    public init() {}

    /// 建立增量基线。模板显示时调用一次。
    public func reset() {
        lastCPU = Self.readCPU()
        lastNetwork = Self.readNetwork()
        lastTime = DispatchTime.now().uptimeNanoseconds
    }

    /// 采集一次快照；线程不安全，调用方需串行化。
    public func snapshot() -> SystemStatsSnapshot {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = lastTime == 0
            ? 1
            : max(0.001, Double(now &- lastTime) / 1_000_000_000)

        let cpuSample = Self.readCPU()
        let cpuPercent: Double
        if let previous = lastCPU, cpuSample.total > previous.total {
            let activeDelta = cpuSample.active >= previous.active
                ? cpuSample.active - previous.active
                : 0
            let totalDelta = cpuSample.total - previous.total
            cpuPercent = totalDelta > 0
                ? Self.clamp(Double(activeDelta) / Double(totalDelta) * 100, 0, 100)
                : 0
        } else {
            cpuPercent = 0
        }

        let topProcesses = Self.topProcesses()
        let network = Self.readNetwork()
        let (down, up) = Self.networkRates(
            current: network,
            previous: lastNetwork,
            elapsed: elapsed
        )

        let memory = Self.readMemory()
        let disk = Self.readDisk()
        let battery = Self.readBattery()
        let load = Self.readLoad()

        lastCPU = cpuSample
        lastNetwork = network
        lastTime = now

        return SystemStatsSnapshot(
            cpu: Self.round(cpuPercent, digits: 1),
            cores: cpuSample.cores,
            load: load.map { Self.round($0, digits: 2) },
            memory: Self.round(memory.percent, digits: 1),
            memUsed: Self.round(memory.usedGB, digits: 2),
            memTotal: Self.round(memory.totalGB, digits: 2),
            memPressure: memory.pressure,
            swapUsed: memory.swapUsed.map { Self.round($0, digits: 2) },
            swapTotal: memory.swapTotal.map { Self.round($0, digits: 2) },
            disk: Self.round(disk.percent, digits: 1),
            diskUsed: Self.round(disk.usedGB, digits: 1),
            diskTotal: Self.round(disk.totalGB, digits: 1),
            netDown: Self.round(down, digits: 3),
            netUp: Self.round(up, digits: 3),
            battery: battery,
            topCPU: topProcesses.cpu,
            topMem: topProcesses.memory
        )
    }

    // MARK: - CPU

    private static func readCPU() -> CPUSample {
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        var cpuCount: natural_t = 0
        let result = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &cpuCount,
            &info,
            &infoCount
        )
        guard result == KERN_SUCCESS, let info else {
            return CPUSample(active: 0, total: 0,
                             cores: max(1, ProcessInfo.processInfo.processorCount))
        }
        defer {
            vm_deallocate(
                mach_task_self_,
                vm_address_t(bitPattern: info),
                vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size)
            )
        }

        let stride = Int(CPU_STATE_MAX)
        var active: UInt64 = 0
        var total: UInt64 = 0
        for index in 0..<Int(cpuCount) {
            let base = index * stride
            let user = UInt64(max(0, Int64(info[base + Int(CPU_STATE_USER)])))
            let system = UInt64(max(0, Int64(info[base + Int(CPU_STATE_SYSTEM)])))
            let nice = UInt64(max(0, Int64(info[base + Int(CPU_STATE_NICE)])))
            let idle = UInt64(max(0, Int64(info[base + Int(CPU_STATE_IDLE)])))
            active += user + system + nice
            total += user + system + nice + idle
        }
        return CPUSample(
            active: active,
            total: total,
            cores: max(1, Int(cpuCount))
        )
    }

    // MARK: - 进程

    /// `/bin/ps` 是 setuid root，能读取 WindowServer 等系统进程；普通 App 的 libproc
    /// 对这类进程返回 EPERM。固定参数、不经过 shell，只读取名字、CPU 和 RSS。
    private static func readProcessStats() -> [RawProcess] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-Aww", "-o", "pid=,%cpu=,rss=,ucomm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        // ps 可能包含非 UTF-8 的进程名；用替换字符解码，避免整段输出被丢弃。
        let output = String(decoding: data, as: UTF8.self)

        return output.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard parts.count >= 4,
                  let pid = Int32(parts[0]),
                  let cpu = Double(parts[1]),
                  let rss = Double(parts[2]) else { return nil }
            let name = String(parts[3]).trimmingCharacters(in: .whitespaces)
            return RawProcess(
                pid: pid,
                cpu: max(0, cpu),
                memory: max(0, rss / 1024),
                fallbackName: name
            )
        }
    }

    private static func topProcesses() -> (cpu: [SystemProcessStat], memory: [SystemProcessStat]) {
        let rows = readProcessStats()
        guard !rows.isEmpty else { return ([], []) }

        func resolvedName(_ row: RawProcess) -> String {
            processName(pid: row.pid, fallback: row.fallbackName)
        }

        func aggregate(_ candidates: ArraySlice<RawProcess>,
                       byCPU: Bool) -> [SystemProcessStat] {
            var grouped: [String: (cpu: Double, memory: Double)] = [:]
            for row in candidates {
                let name = resolvedName(row)
                var entry = grouped[name] ?? (0, 0)
                entry.cpu += row.cpu
                entry.memory += row.memory
                grouped[name] = entry
            }
            let stats = grouped.map { name, entry in
                SystemProcessStat(
                    name: name,
                    cpu: clamp(entry.cpu, 0, 100),
                    memory: entry.memory
                )
            }
            return Array(
                stats
                    .sorted { byCPU ? $0.cpu > $1.cpu : $0.memory > $1.memory }
                    .prefix(8)
            )
        }

        let cpuRows = rows.sorted { $0.cpu > $1.cpu }.prefix(24)
        let memoryRows = rows.sorted { $0.memory > $1.memory }.prefix(24)
        return (aggregate(cpuRows, byCPU: true), aggregate(memoryRows, byCPU: false))
    }

    private static func processName(pid: Int32, fallback: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            let path = String(cString: buffer)
            let name = (path as NSString).lastPathComponent
            if !name.isEmpty { return name }
        }
        return fallback.isEmpty ? "pid \(pid)" : fallback
    }

    // MARK: - 内存

    private static func readMemory() -> MemorySample {
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let status = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        let pageSize = Double(vm_kernel_page_size)
        let usedBytes: Double
        if status == KERN_SUCCESS {
            usedBytes = (
                Double(stats.active_count)
                + Double(stats.wire_count)
                + Double(stats.compressor_page_count)
            ) * pageSize
        } else {
            usedBytes = 0
        }
        let totalGB = totalBytes / 1_073_741_824
        let usedGB = min(totalGB, usedBytes / 1_073_741_824)
        let percent = totalGB > 0 ? clamp(usedGB / totalGB * 100, 0, 100) : 0

        var pressureLevel: Int32 = 0
        var pressureSize = MemoryLayout<Int32>.size
        let pressureStatus = sysctlbyname(
            "kern.memorystatus_vm_pressure_level",
            &pressureLevel,
            &pressureSize,
            nil,
            0
        )
        let pressure: String
        if pressureStatus == 0 {
            switch pressureLevel {
            case 2: pressure = "warning"
            case 4: pressure = "critical"
            default: pressure = "normal"
            }
        } else {
            pressure = "normal"
        }

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        let swapStatus = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
        let swapTotal = swapStatus == 0 ? Double(swap.xsu_total) / 1_073_741_824 : nil
        let swapUsed = swapStatus == 0 ? Double(swap.xsu_used) / 1_073_741_824 : nil

        return MemorySample(
            usedGB: usedGB,
            totalGB: totalGB,
            percent: percent,
            pressure: pressure,
            swapUsed: swapUsed,
            swapTotal: swapTotal
        )
    }

    // MARK: - 磁盘

    private static func readDisk() -> DiskSample {
        let path = FileManager.default.fileExists(atPath: "/System/Volumes/Data")
            ? "/System/Volumes/Data"
            : "/"
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path),
              let total = (attributes[.systemSize] as? NSNumber)?.doubleValue,
              let free = (attributes[.systemFreeSize] as? NSNumber)?.doubleValue,
              total > 0 else {
            return DiskSample(usedGB: 0, totalGB: 0, percent: 0)
        }
        let used = max(0, total - free)
        return DiskSample(
            usedGB: used / 1_073_741_824,
            totalGB: total / 1_073_741_824,
            percent: clamp(used / total * 100, 0, 100)
        )
    }

    // MARK: - 网络

    private static func readNetwork() -> NetworkSample {
        var sample = NetworkSample()
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return sample }
        defer { freeifaddrs(first) }

        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en"),
                  let address = current.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_LINK),
                  let data = current.pointee.ifa_data else { continue }
            let stats = data.assumingMemoryBound(to: if_data.self).pointee
            sample.received[name] = stats.ifi_ibytes
            sample.sent[name] = stats.ifi_obytes
        }
        return sample
    }

    private static func networkRates(
        current: NetworkSample,
        previous: NetworkSample?,
        elapsed: Double
    ) -> (Double, Double) {
        guard let previous else { return (0, 0) }
        let received = current.received.reduce(UInt64(0)) { total, entry in
            total + counterDelta(current: entry.value, previous: previous.received[entry.key])
        }
        let sent = current.sent.reduce(UInt64(0)) { total, entry in
            total + counterDelta(current: entry.value, previous: previous.sent[entry.key])
        }
        return (
            Double(received) / elapsed / 1_000_000,
            Double(sent) / elapsed / 1_000_000
        )
    }

    private static func counterDelta(current: UInt32, previous: UInt32?) -> UInt64 {
        guard let previous else { return 0 }
        if current >= previous { return UInt64(current - previous) }
        return UInt64(UInt32.max - previous) + UInt64(current) + 1
    }

    // MARK: - 负载 / 电池

    private static func readLoad() -> Double? {
        var load = [Double](repeating: 0, count: 3)
        guard getloadavg(&load, 3) > 0 else { return nil }
        return max(0, load[0])
    }

    private static func readBattery() -> SystemBatteryStat? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?
                .takeUnretainedValue() as? [String: Any],
                let level = number(description[kIOPSCurrentCapacityKey as String])?.intValue else {
                continue
            }
            let charging = number(description[kIOPSIsChargingKey as String])?.boolValue ?? false
            var minutesLeft: Int?
            if !charging,
               let minutes = number(description[kIOPSTimeToEmptyKey as String])?.intValue,
               minutes > 0 {
                minutesLeft = minutes
            }
            return SystemBatteryStat(
                level: max(0, min(100, level)),
                charging: charging,
                minutesLeft: minutesLeft
            )
        }
        return nil
    }

    private static func number(_ value: Any?) -> NSNumber? {
        if let number = value as? NSNumber { return number }
        if let value = value as? Int { return NSNumber(value: value) }
        if let value = value as? Bool { return NSNumber(value: value) }
        return nil
    }

    // MARK: - 工具

    private static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        guard value.isFinite else { return lower }
        return min(upper, max(lower, value))
    }

    private static func round(_ value: Double, digits: Int) -> Double {
        guard value.isFinite else { return 0 }
        let factor = pow(10, Double(digits))
        return (value * factor).rounded() / factor
    }
}
