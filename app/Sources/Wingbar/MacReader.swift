import AppKit
import IOKit.ps
import WingbarCore

/// Asks the kernel how the Mac is doing. Only the user's own programs can be read in
/// detail; nothing here needs a permission. Slow enough to stay off the main thread.
enum MacReader {
    // MARK: Memory

    static func pressure() -> MemoryPicture.Pressure {
        var level: Int32 = 1, size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        return .init(rawValue: Int(level)) ?? .fine
    }

    static func memory(_ processes: [RunningProcess]) -> MemoryPicture {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        _ = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        // Files kept at hand are left out: macOS drops those by itself.
        let pages = UInt64(stats.internal_page_count) + UInt64(stats.wire_count) + stats.total_uncompressed_pages_in_compressor
        return MemoryPicture(installed: ProcessInfo.processInfo.physicalMemory, wanted: pages * UInt64(getpagesize()), pressure: pressure(), apps: AppUse.group(processes))
    }

    static func processes() -> [RunningProcess] {
        var pids = [Int32](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size)))
        return pids.prefix(max(count, 0)).compactMap(process)
    }

    /// Nil for one that ended or belongs to someone else.
    static func process(_ pid: Int32) -> RunningProcess? {
        guard pid > 1 else { return nil }
        var about = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &about, size) == size, about.pbi_uid == getuid() else { return nil }
        var usage = rusage_info_v2()
        let read = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        var path = [CChar](repeating: 0, count: 4096)
        proc_pidpath(pid, &path, UInt32(path.count))
        return RunningProcess(pid: pid, parent: Int32(about.pbi_ppid), path: String(cString: path), bytes: read == 0 ? usage.ri_phys_footprint : 0, started: about.pbi_start_tvsec)
    }

    // MARK: Processor, battery, storage

    struct Ticks { var busy: UInt64 = 0, all: UInt64 = 0 }

    static func ticks() -> Ticks {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        _ = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        let (user, system, idle, nice) = load.cpu_ticks
        let busy = UInt64(user) + UInt64(system) + UInt64(nice)
        return Ticks(busy: busy, all: busy + UInt64(idle))
    }

    struct Battery: Equatable { var level: Double; var isPluggedIn: Bool }

    static func battery() -> Battery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let about = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  about[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let now = about[kIOPSCurrentCapacityKey] as? Double, let most = about[kIOPSMaxCapacityKey] as? Double, most > 0 else { continue }
            return Battery(level: now / most, isPluggedIn: about[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
        }
        return nil
    }

    struct Disk: Equatable {
        var free: UInt64, total: UInt64
        var isLow: Bool { free < 20_000_000_000 || Double(free) < Double(total) * 0.05 }
    }

    /// Free as Finder counts it.
    static func disk() -> Disk? {
        let about = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        guard let free = about?.volumeAvailableCapacityForImportantUsage, let total = about?.volumeTotalCapacity else { return nil }
        return Disk(free: UInt64(max(free, 0)), total: UInt64(total))
    }

    // MARK: Servers

    static func jobs() -> Set<Int32> { LaunchJobs.pids(in: output("/bin/launchctl", ["list"], limit: 5)) }

    static func servers(_ processes: [RunningProcess], jobs: Set<Int32>, kept: Set<String>) -> [LocalServer] {
        let parents = Dictionary(processes.map { ($0.pid, $0.parent) }, uniquingKeysWith: { a, _ in a })
        let found = processes.filter { LocalServer.canBeServer($0.path) }.map { ($0, ports(of: $0.pid)) }
        // Many hand a connection on to a process they start (Postgres does): it's still theirs.
        var used: [Int32: Set<UInt16>] = [:]
        for (process, (_, connected)) in found where !connected.isEmpty {
            var at: Int32? = process.pid
            for _ in 0..<6 {
                guard let pid = at, pid > 1 else { break }
                used[pid, default: []].formUnion(connected)
                at = parents[pid]
            }
        }
        return found.compactMap { process, open in
            let waiting = open.waiting
            guard let port = LocalServer.port(of: waiting) else { return nil }
            let words = arguments(of: process.pid)
            let name = LocalServer.name(folder: folder(of: process.pid), arguments: words, path: process.path)
            var server = LocalServer(process: process, port: port, name: name, isKept: LaunchJobs.keeps(process.pid, jobs: jobs, parents: parents), isUsed: used[process.pid]?.contains(port) == true)
            if kept.contains(server.key) { server.isKept = true }
            return server
        }
    }

    /// The TCP ports it waits on, and those someone is connected to.
    private static func ports(of pid: Int32) -> (waiting: [UInt16], connected: Set<UInt16>) {
        let one = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return ([], []) }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / one + 16)
        let count = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * one))) / one
        var waiting: [UInt16] = [], connected = Set<UInt16>()
        for file in files.prefix(max(count, 0)) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size, socket.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = socket.psi.soi_proto.pri_tcp
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            switch tcp.tcpsi_state {
            case Int32(TSI_S_LISTEN): waiting.append(port)
            case Int32(TSI_S_ESTABLISHED): connected.insert(port)
            default: break
            }
        }
        return (waiting, connected)
    }

    private static func folder(of pid: Int32) -> String {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return "/" }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Only its words; what stands behind them (its settings, with keys in them) is never read out.
    static func arguments(of pid: Int32) -> [String] {
        var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var raw = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &raw, &size, nil, 0) == 0, size > 4 else { return [] }
        let count = Int(raw.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var at = 4
        while at < size, raw[at] != 0 { at += 1 }
        while at < size, raw[at] == 0 { at += 1 }
        var words: [String] = []
        while at < size, words.count < min(count, 12) {
            let start = at
            while at < size, raw[at] != 0 { at += 1 }
            words.append(String(decoding: raw[start..<at], as: UTF8.self))
            at += 1
        }
        return words
    }

    // MARK: Other programs

    /// `limit`: seconds after which it's ended, so nothing waits for a stuck one.
    static func output(_ tool: String, _ words: [String], quality: QualityOfService = .utility, limit: Double) -> String { run(tool, words, quality: quality, limit: limit).text }

    static func run(_ tool: String, _ words: [String], quality: QualityOfService = .utility, limit: Double) -> (text: String, isOK: Bool) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = words
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        process.qualityOfService = quality
        guard (try? process.run()) != nil else { return ("", false) }
        let end = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit, execute: end)
        defer { end.cancel() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), process.terminationStatus == 0)
    }
}
