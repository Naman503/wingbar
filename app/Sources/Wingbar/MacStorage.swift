import AppKit
import WingbarCore

/// A place that grows over time. Only what a program makes or downloads again can be
/// cleared from here; anything else is shown in Finder for the user to decide.
struct StoragePlace: Equatable, Identifiable {
    enum Cleaning: Equatable {
        /// Empties these folders, and leaves the folders themselves.
        case empty([URL])
        case docker, simulators, show
    }

    var id: String
    var name: String
    var symbol: String
    var folders: [URL]
    var cleaning: Cleaning
    /// What it is, and what cleaning it does.
    var about: String
    var question: String = ""
    /// Nil until it is measured.
    var bytes: UInt64?

    static func all(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [StoragePlace] {
        func at(_ path: String) -> URL { home.appendingPathComponent(path, isDirectory: true) }
        let gradle = [at(".gradle/caches")]
        let builds = ["Library/Developer/Xcode/DerivedData", ".npm/_cacache", "Library/Caches/Homebrew", "Library/Caches/CocoaPods", "Library/Caches/pip", "Library/Caches/Yarn"].map(at)
        return [
            .init(id: "docker", name: "Docker", symbol: "shippingbox.fill", folders: [at("Library/Containers/com.docker.docker")], cleaning: .docker,
                  about: "Images, containers and their data", question: "Remove build leftovers? Containers and data stay."),
            .init(id: "simulators", name: "Simulators", symbol: "iphone", folders: [at("Library/Developer/CoreSimulator")], cleaning: .simulators,
                  about: "Test iPhones and iPads", question: "Remove those whose iOS is gone, with their apps and data?"),
            .init(id: "gradle", name: "Gradle", symbol: "hammer.fill", folders: gradle, cleaning: .empty(gradle),
                  about: "The next Android build downloads it again", question: "Clear it? The next Android build takes longer."),
            .init(id: "builds", name: "Build caches", symbol: "wrench.and.screwdriver.fill", folders: builds, cleaning: .empty(builds),
                  about: "Xcode, npm, Homebrew and others make it again", question: "Clear them? The next builds take longer."),
            .init(id: "models", name: "AI models", symbol: "brain", folders: [at(".ollama/models")], cleaning: .show, about: "Models downloaded for Ollama"),
            .init(id: "android", name: "Android", symbol: "candybarphone", folders: [at("Library/Android")], cleaning: .show, about: "Android tools and test phones"),
        ]
    }

    /// Nil when it took too long. `du` in its own process: it walks a million files, and its memory goes with it.
    func measured() -> UInt64? {
        folders.filter { FileManager.default.fileExists(atPath: $0.path) }.reduce(0) { sum, folder in
            guard let sum else { return nil }
            let text = MacReader.output("/usr/bin/du", ["-skx", folder.path], quality: .userInitiated, limit: 150)
            return text.split(separator: "\n").last?.split(separator: "\t").first.flatMap { UInt64($0) }.map { sum + $0 * 1024 }
        }
    }

    enum Outcome: Equatable { case done, busy(String), failed(String) }

    /// Called only after the user said yes to `question`.
    func clean() -> Outcome {
        switch cleaning {
        case .show: return .failed("Nothing to clear")
        case .docker:
            // The Docker on this Mac, whichever one the user's commands go to now.
            let here = ["--host", "unix://" + FileManager.default.homeDirectoryForCurrentUser.path + "/.docker/run/docker.sock"]
            guard let tool = ["/Applications/Docker.app/Contents/Resources/bin/docker", "/usr/local/bin/docker", "/opt/homebrew/bin/docker"].first(where: FileManager.default.isExecutableFile),
                  MacReader.run(tool, here + ["info", "--format", "{{.ID}}"], limit: 10).isOK else { return .busy("Start Docker first, then try again") }
            // Never `system prune`: that takes stopped containers, and what is in them.
            let isOK = [["builder", "prune", "--force"], ["image", "prune", "--force"]].map { MacReader.run(tool, here + $0, limit: 600).isOK }
            return isOK.contains(false) ? .failed("Docker couldn't clean up") : .done
        case .simulators:
            return MacReader.run("/usr/bin/xcrun", ["simctl", "delete", "unavailable"], limit: 300).isOK ? .done : .failed("Xcode couldn't remove them")
        case let .empty(folders):
            let running = MacReader.processes()
            if id == "gradle", running.contains(where: { ($0.path as NSString).lastPathComponent == "java" }) { return .busy("Android or Java is running. Quit it first") }
            if id == "builds", running.contains(where: Self.isBuilding) { return .busy("A build or install is running. Try again after it") }
            return folders.map(Self.empty).contains(false) ? .failed("Some files couldn't be removed") : .done
        }
    }

    /// Uses one of the build caches now. Most of these are scripts, so their words say it, not their program.
    static func isBuilding(_ process: RunningProcess) -> Bool {
        if process.path.contains("/Xcode"), process.path.hasSuffix("/Contents/MacOS/Xcode") { return true }
        let name = (process.path as NSString).lastPathComponent.lowercased()
        guard ["xcodebuild", "bash", "sh", "ruby", "node"].contains(name) || AppUse.isPython(process.path) || name.hasPrefix("python") else { return false }
        return isBuilding(program: name, words: MacReader.arguments(of: process.pid))
    }

    static func isBuilding(program: String, words: [String]) -> Bool {
        if program == "xcodebuild" { return true }
        let names = words.prefix(4).map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased() }
        if names.contains(where: { ["brew", "pod"].contains($0) }) { return true }
        // "npm run dev" runs for days and uses no cache; only installing does.
        let installs = words.contains { ["install", "i", "ci", "add", "update", "upgrade", "download"].contains($0) }
        return installs && names.contains { ["npm", "npm-cli", "npx-cli", "yarn", "pnpm", "pip", "pip3"].contains($0) }
    }

    /// Only a real folder inside the user's own; a link could lead anywhere.
    static func empty(_ folder: URL) -> Bool {
        let files = FileManager.default
        guard files.fileExists(atPath: folder.path) else { return true }
        // Every folder on the way counts: one of them being a link moves the rest.
        guard folder.resolvingSymlinksInPath().path == folder.standardizedFileURL.path, folder.pathComponents.count > 4 else { return false }
        guard let inside = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return false }
        var isOK = true
        for item in inside { if (try? files.removeItem(at: item)) == nil { isOK = false } }
        return isOK
    }
}
