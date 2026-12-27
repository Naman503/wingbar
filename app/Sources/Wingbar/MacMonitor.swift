import AppKit
import WingbarCore

/// How the Mac is doing, read while the Mac tab shows. Only measuring storage goes on
/// to its end, as that takes longer than one look. When it's closed, macOS itself says when memory runs out; nothing is polled.
@MainActor
final class MacMonitor {
    private(set) var memory: MemoryPicture?
    private(set) var processor: Double?
    private(set) var battery: MacReader.Battery?
    private(set) var disk: MacReader.Disk?
    /// Nil until they were looked for.
    private(set) var servers: [LocalServer]?
    private(set) var places: [StoragePlace] = StoragePlace.all()
    private(set) var isMeasuring = false
    /// What is being cleaned, and what came of the last one.
    private(set) var cleaning: String?
    private(set) var news: [String: String] = [:]
    var onChange: () -> Void = {}
    var onPressure: (MemoryPicture.Pressure) -> Void = { _ in }

    private var reading: Task<Void, Never>?
    private var measuredAt = Date.distantPast
    private var ticks = MacReader.Ticks()
    private var source: DispatchSourceMemoryPressure?
    private let defaults: UserDefaults?
    /// Servers the user said to leave running.
    private var kept: Set<String>
    private var lastUsed: [String: Date] = [:]
    private var jobs: Set<Int32> = []
    /// When each was asked to stop.
    private(set) var stopping: [String: Date] = [:]

    /// `defaults`: nil keeps nothing (the self-check).
    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        kept = Set(defaults?.stringArray(forKey: "keptServers") ?? [])
        // The last figures, until new ones are in.
        let sizes = defaults?.dictionary(forKey: "storageSizes") as? [String: Int] ?? [:]
        for i in places.indices { places[i].bytes = sizes[places[i].id].map { UInt64(max($0, 0)) } }
    }

    func start() {
        guard reading == nil else { return }
        news = [:]
        ticks = MacReader.ticks()
        reading = Task { [weak self] in
            var round = 0
            while !Task.isCancelled {
                guard let self else { return }
                await self.read(withServers: round % 4 == 0)
                round += 1
                try? await Task.sleep(for: .seconds(round == 1 ? 0.7 : 2))
            }
        }
    }

    func stop() {
        reading?.cancel()
        reading = nil
    }

    func read(withServers: Bool) async {
        let kept = kept, known = jobs
        let found = await Task.detached(priority: .userInitiated) {
            let jobs = withServers ? MacReader.jobs() : known
            let processes = LaunchJobs.marked(MacReader.processes(), jobs: jobs)
            return (MacReader.memory(processes), withServers ? (MacReader.servers(processes, jobs: jobs, kept: kept), jobs) : nil, MacReader.ticks(), MacReader.disk(), MacReader.battery())
        }.value
        guard !Task.isCancelled else { return }
        memory = found.0
        if let (new, jobs) = found.1 {
            let now = Date()
            self.jobs = jobs
            for server in new where server.isUsed { lastUsed[server.id] = now }
            let running = Set(new.map(\.id))
            stopping = stopping.filter { running.contains($0.key) }
            servers = new.map { server in
                var server = server
                server.lastUsed = lastUsed[server.id]
                return server
            }.sorted { a, b in
                let first = a.isForgotten(now: now), second = b.isForgotten(now: now)
                return first != second ? first : a.isKept != b.isKept ? b.isKept : (a.process.started, a.port) < (b.process.started, b.port)
            }
        }
        if found.2.all > ticks.all { processor = Double(found.2.busy &- ticks.busy) / Double(found.2.all - ticks.all) }
        ticks = found.2
        disk = found.3
        battery = found.4
        onChange()
    }

    /// For the self-check: made-up figures to draw.
    func pretend(memory: MemoryPicture, processor: Double, disk: MacReader.Disk, servers: [LocalServer]) {
        stop()
        (self.memory, self.processor, self.disk, self.servers) = (memory, processor, disk, servers)
        onChange()
    }

    // MARK: Memory running out

    func watchPressure(_ on: Bool) {
        guard on != (source != nil) else { return }
        source?.cancel()
        source = nil
        guard on else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.onPressure(MacReader.pressure()) } }
        source.activate()
        self.source = source
        onPressure(MacReader.pressure())
    }

    /// The largest app that can be quit and isn't the one in use.
    func largestIdleApp() async -> AppUse? {
        let apps = await Task.detached(priority: .utility) { AppUse.group(MacReader.processes()) }.value
        let front = NSWorkspace.shared.frontmostApplication?.bundleURL?.path
        return apps.first { use in !use.bundles.contains { $0 == front } && !Self.running(use).isEmpty }
    }

    // MARK: Quitting

    /// The app itself, as macOS knows it; empty for tools and what has no window or menu.
    static func running(_ use: AppUse) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy != .prohibited, app.processIdentifier != getpid(), let path = app.bundleURL?.path else { return false }
            return use.bundles.contains(path)
        }
    }

    /// Asks an app to quit, so it can save or ask first. One that has gone meanwhile is
    /// left at that: what it leaves running was meant to stay.
    func quit(_ use: AppUse, byForce: Bool = false) {
        for app in Self.running(use) { _ = byForce ? app.forceTerminate() : app.terminate() }
        readSoon()
    }

    /// Ends these processes of a command-line tool, and no others.
    func stop(tool use: AppUse) {
        let keptOnes = Set((servers ?? []).filter(\.isKept).map(\.process.pid))
        for process in use.processes where !process.isOwned && !keptOnes.contains(process.pid) { Self.end(process) }
        readSoon()
    }

    /// Only the very process that was shown: its number may have gone to another since.
    @discardableResult
    static func end(_ process: RunningProcess, byForce: Bool = false) -> Bool {
        guard process.pid > 1, process.pid != getpid(), let now = MacReader.process(process.pid), now.started == process.started, now.path == process.path,
              !AppUse.isSystem(now.path) else { return false }
        return kill(process.pid, byForce ? SIGKILL : SIGTERM) == 0
    }

    /// Exactly these. `byForce` is asked for separately, for one that didn't listen.
    func stop(_ list: [LocalServer], byForce: Bool = false) {
        for server in list where byForce || stopping[server.id] == nil {
            stopping[server.id] = Date()
            Self.end(server.process, byForce: byForce)
        }
        onChange()
        readSoon()
    }

    /// It was asked, had its time to finish, and still runs.
    func ignores(_ server: LocalServer) -> Bool { stopping[server.id].map { Date().timeIntervalSince($0) > 5 } ?? false }

    func keep(_ server: LocalServer) {
        kept.insert(server.key)
        defaults?.set(kept.sorted(), forKey: "keptServers")
        readSoon(after: 0)
    }

    private func readSoon(after delay: Double = 0.8) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.read(withServers: true)
        }
    }

    // MARK: Storage

    /// Measured when the storage page opens, and again after ten minutes.
    func measure() {
        guard !isMeasuring, Date().timeIntervalSince(measuredAt) > 600 else { return }
        isMeasuring = true
        onChange()
        Task { [weak self, places] in
            await withTaskGroup(of: (String, UInt64?).self) { group in
                for place in places { group.addTask(priority: .utility) { (place.id, place.measured()) } }
                for await (id, bytes) in group { self?.set(id, bytes) }
            }
            self?.isMeasuring = false
            self?.measuredAt = Date()
            self?.onChange()
        }
    }

    private func set(_ id: String, _ bytes: UInt64?) {
        guard let bytes, let i = places.firstIndex(where: { $0.id == id }) else { return }
        places[i].bytes = bytes
        defaults?.set(Dictionary(uniqueKeysWithValues: places.compactMap { place in place.bytes.map { (place.id, Int($0)) } }), forKey: "storageSizes")
        onChange()
    }

    func clean(_ place: StoragePlace) {
        guard cleaning == nil else { return }
        cleaning = place.id
        news[place.id] = nil
        onChange()
        Task { [weak self] in
            let (outcome, left) = await Task.detached(priority: .utility) { (place.clean(), place.measured()) }.value
            guard let self else { return }
            self.cleaning = nil
            let was = place.bytes ?? 0
            switch outcome {
            case .done: self.news[place.id] = left.map { was > $0 + 50_000_000 ? "Freed \(GB.storage(was - $0))" : "Nothing left to clear here" } ?? "Done"
            case let .busy(text), let .failed(text): self.news[place.id] = text
            }
            self.set(place.id, left)
            await self.read(withServers: false)
        }
    }
}
