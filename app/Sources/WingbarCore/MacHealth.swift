import Foundation

/// One running program, as the kernel tells it.
public struct RunningProcess: Equatable, Sendable {
    public var pid: Int32
    public var parent: Int32
    public var path: String
    /// What Activity Monitor calls Memory: also what was pressed together or moved to disk.
    public var bytes: UInt64
    /// Seconds since 1970. With the pid it names one process, as pids are used again.
    public var started: UInt64
    /// Started by a running app, or kept running by macOS or the user: not to be stopped as one of many.
    public var isOwned = false

    public init(pid: Int32, parent: Int32, path: String, bytes: UInt64, started: UInt64) {
        self.pid = pid
        self.parent = parent
        self.path = path
        self.bytes = bytes
        self.started = started
    }
}

/// All of one app's processes, or all of one command-line tool's.
public struct AppUse: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// Where the app is; empty for a command-line tool.
    public var bundles: [String]
    public var processes: [RunningProcess]
    public var bytes: UInt64 { processes.reduce(0) { $0 + $1.bytes } }
    public var isApp: Bool { !bundles.isEmpty }
    /// What "stop all" of a tool may reach.
    public var loose: AppUse {
        var use = self
        use.processes.removeAll(where: \.isOwned)
        return use
    }

    /// The outermost app a program sits in: a browser's helpers count as the browser.
    public static func bundle(of path: String) -> String? {
        guard let end = path.range(of: ".app/") else { return nil }
        return String(path[..<end.upperBound].dropLast())
    }

    /// Python is an app inside a framework, itself often inside Xcode, but nobody knows it as one.
    public static func isPython(_ path: String) -> Bool { path.contains("/Python.app/Contents/MacOS/") }

    /// macOS's own programs, which nobody should stop from here.
    public static func isSystem(_ path: String) -> Bool {
        path.isEmpty || ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/", "/Library/Apple/"].contains { path.hasPrefix($0) }
    }

    /// "python3.12" and "Python" are one.
    static func toolName(_ path: String) -> String {
        let file = (path as NSString).lastPathComponent
        let plain = file.lowercased().hasPrefix("python") ? "Python" : file
        return plain == plain.lowercased() ? plain.prefix(1).uppercased() + plain.dropFirst() : plain
    }

    /// Without the maker, for narrow places.
    public var shortName: String {
        var short = name
        for maker in ["Google ", "Microsoft ", "Adobe "] where short.hasPrefix(maker) { short.removeFirst(maker.count) }
        return short.hasSuffix(" Browser") ? String(short.dropLast(8)) : short
    }

    /// Largest first. macOS's own are left out; they count as everything else.
    public static func group(_ processes: [RunningProcess]) -> [AppUse] {
        var found: [String: AppUse] = [:]
        for process in processes where !isSystem(process.path) {
            let app = isPython(process.path) ? nil : bundle(of: process.path)
            let name = app.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? toolName(process.path)
            let id = (app == nil ? "tool:" : "app:") + name.lowercased()
            var use = found[id] ?? AppUse(id: id, name: name, bundles: [], processes: [])
            if let app, !use.bundles.contains(app) { use.bundles.append(app) }
            // "Claude" rather than the "claude" it runs.
            if name.first?.isUppercase == true { use.name = name }
            use.processes.append(process)
            found[id] = use
        }
        // The installed app first, for its icon, before what it keeps for itself elsewhere.
        for id in found.keys { found[id]?.bundles.sort { ($0.hasPrefix("/Applications/") ? 0 : 1, $0) < ($1.hasPrefix("/Applications/") ? 0 : 1, $1) } }
        return found.values.sorted { ($0.bytes, $1.id) > ($1.bytes, $0.id) }
    }
}

/// What all apps want of the memory, against what there is.
public struct MemoryPicture: Equatable, Sendable {
    public enum Pressure: Int, Sendable { case fine = 1, tight = 2, full = 4 }
    public var installed: UInt64
    /// Everything in use, as large as it would be without pressing it together or moving it to disk.
    public var wanted: UInt64
    public var pressure: Pressure
    public var apps: [AppUse]

    public init(installed: UInt64, wanted: UInt64, pressure: Pressure, apps: [AppUse]) {
        self.installed = installed
        self.wanted = wanted
        self.pressure = pressure
        self.apps = apps
    }

    public var isOver: Bool { wanted > installed }

    /// The ones large enough to show.
    public func shown(most: Int = 7) -> [AppUse] {
        let least = max(wanted, installed) / 32
        return Array(apps.prefix { $0.bytes >= least }.prefix(most))
    }

    public var rest: UInt64 {
        let shown = shown().reduce(0) { $0 + $1.bytes }
        return wanted > shown ? wanted - shown : 0
    }

    public var free: UInt64 { isOver ? 0 : installed - wanted }

    /// In words, and whether to worry.
    public var note: (text: String, isBad: Bool) {
        switch (pressure, isOver) {
        case (.fine, false): (Double(free) > Double(installed) * 0.15 ? "Plenty of room" : "Nearly full, no trouble yet", false)
        case (.fine, true): ("Over the limit, but coping", false)
        case (_, true): ("\(GB.memory(wanted - installed)) over, so your Mac slows down", true)
        case (_, false): ("Nearly full", true)
        }
    }
}

public enum GB {
    private static func text(_ value: Double) -> String {
        if value < 0.95 { return "\(Int((value * 1000 / 10).rounded()) * 10) MB" }
        let rounded = (value * 10).rounded() / 10
        return rounded >= 10 || rounded == rounded.rounded() ? "\(Int(rounded.rounded())) GB" : String(format: "%.1f GB", rounded)
    }

    /// Memory counts in 1024s, as Activity Monitor does.
    public static func memory(_ bytes: UInt64) -> String { text(Double(bytes) / 1_073_741_824) }
    /// Storage counts in 1000s, as Finder does.
    public static func storage(_ bytes: UInt64) -> String { text(Double(bytes) / 1_000_000_000) }
}

/// Something of the user's that waits for connections: a website under development, most often.
public struct LocalServer: Equatable, Sendable, Identifiable {
    public var process: RunningProcess
    public var port: UInt16
    public var name: String
    /// Kept running by macOS (a login item), or the user said to leave it.
    public var isKept: Bool
    /// Something is connected to it right now.
    public var isUsed: Bool
    /// When something was last seen connected to it.
    public var lastUsed: Date?
    public var id: String { "\(process.pid)-\(process.started)" }
    /// The same server after it was started again.
    public var key: String { "\(name):\(port)" }

    public init(process: RunningProcess, port: UInt16, name: String, isKept: Bool, isUsed: Bool) {
        self.process = process
        self.port = port
        self.name = name
        self.isKept = isKept
        self.isUsed = isUsed
    }

    static let databases: Set<String> = ["postgres", "mysqld", "mariadbd", "mongod", "redis-server", "valkey-server", "clickhouse", "memcached", "etcd"]

    /// A guess: a day old, and nobody was seen using it for a day. Never a database.
    public func isForgotten(now: Date) -> Bool {
        !isKept && !isUsed && age(now) >= 86_400 && lastUsed.map { now.timeIntervalSince($0) >= 86_400 } ?? true
            && !Self.databases.contains((process.path as NSString).lastPathComponent)
    }

    private func age(_ now: Date) -> Double { max(0, now.timeIntervalSince1970 - Double(process.started)) }

    public func since(now: Date) -> String {
        if isKept { return "Always on" }
        let age = age(now), days = Int(age / 86_400), hours = Int(age / 3600), minutes = Int(age / 60)
        let text = days > 0 ? "\(days) day\(days == 1 ? "" : "s")" : hours > 0 ? "\(hours) hour\(hours == 1 ? "" : "s")" : minutes > 0 ? "\(minutes) min" : "Just started"
        return text + (isForgotten(now: now) ? ", forgotten" : isUsed ? ", in use" : "")
    }

    /// Ports from here on are handed out by chance, to things nobody opens by hand.
    static let firstChancePort: UInt16 = 49_152
    static let helpers: Set<String> = ["adb", "watchman", "sourcekit-lsp", "gopls", "rust-analyzer"]

    /// Leaves out macOS, apps, and the helpers of development tools.
    public static func canBeServer(_ path: String) -> Bool {
        guard !AppUse.isSystem(path), !helpers.contains((path as NSString).lastPathComponent) else { return false }
        return AppUse.isPython(path) || AppUse.bundle(of: path) == nil
    }

    /// The port to show, if any is one a person chose.
    public static func port(of ports: [UInt16]) -> UInt16? { ports.filter { $0 < firstChancePort }.min() }

    /// Named after its folder, or after what it runs when it was started from nowhere in particular.
    public static func name(folder: String, arguments: [String], path: String) -> String {
        let dull: Set<String> = ["", "/", "src", "dist", "build", "app", "apps", "server", "bin", "public", "out", "www", "web", "lib", ".next", "standalone"]
        func best(_ path: String) -> String? {
            let parts = (path as NSString).pathComponents
            guard parts.count > 3 || !path.hasPrefix("/Users/") else { return nil }
            return parts.last { !dull.contains($0.lowercased()) }
        }
        if folder != "/", let name = best(folder) { return name }
        if let script = arguments.dropFirst().first(where: { !$0.hasPrefix("-") && $0.contains("/") }) {
            let file = ((script as NSString).lastPathComponent as NSString).deletingPathExtension
            if !["index", "main", "server", "cli", "app"].contains(file.lowercased()) { return file }
            if let name = best((script as NSString).deletingLastPathComponent) { return name }
        }
        return AppUse.toolName(path)
    }
}

/// Whether a process belongs to something macOS keeps running.
public enum LaunchJobs {
    /// From `launchctl list`: the pid of each job, apps left out.
    public static func pids(in list: String) -> Set<Int32> {
        Set(list.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2)
            guard parts.count == 3, let pid = Int32(parts[0]), !parts[2].hasPrefix("application."), !parts[2].hasPrefix("com.apple.") else { return nil }
            return pid
        })
    }

    /// Marks what a running app started, and what macOS or the user keeps running.
    public static func marked(_ processes: [RunningProcess], jobs: Set<Int32>) -> [RunningProcess] {
        let parents = Dictionary(processes.map { ($0.pid, $0.parent) }, uniquingKeysWith: { a, _ in a })
        let apps = Set(processes.filter { !AppUse.isPython($0.path) && AppUse.bundle(of: $0.path) != nil }.map(\.pid))
        return processes.map { process in
            var process = process
            process.isOwned = keeps(process.pid, jobs: jobs.union(apps), parents: parents)
            return process
        }
    }

    public static func keeps(_ pid: Int32, jobs: Set<Int32>, parents: [Int32: Int32]) -> Bool {
        var at = pid
        for _ in 0..<12 {
            if jobs.contains(at) { return true }
            guard let up = parents[at], up > 1, up != at else { return false }
            at = up
        }
        return false
    }
}
