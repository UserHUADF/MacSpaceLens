import Darwin
import AppKit

// These targets never participate in Selection or a batch cleanup. A target
// names one existing object under a specific scanner root, not the whole root.
struct SingleTarget: Identifiable, Equatable {
    enum Kind { case appCache, device, archive, store, tool, session, vm, notion }

    let kind: Kind
    let home: String
    let path: String
    let stamp: DiskStamp
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }

    private init?(kind: Kind, home: String, path: String) {
        guard path.hasPrefix(home + "/"), !ScanPrivacy.excludes(path),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        var info = stat()
        guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_uid == getuid(), !DiskStamp(info).restricted,
              info.st_mode & S_IFMT == (kind == .session ? S_IFREG : S_IFDIR) else { return nil }
        if kind == .session && info.st_mtimespec.tv_sec > time(nil) - 90 { return nil }
        self.kind = kind
        self.home = home
        self.path = path
        stamp = DiskStamp(info)
    }

    static func list(_ kind: Kind, roots: [URL], home: String) -> [Self] {
        let meter = Scanner.Meter()
        var targets = [Self]()
        func add(_ path: String) {
            if let target = Self(kind: kind, home: home, path: path) { targets.append(target) }
        }
        func children(_ path: String) -> [String] {
            meter.names(URL(filePath: path, directoryHint: .isDirectory)).filter { !$0.hasPrefix(".") }
        }
        func matches(_ name: String, _ regex: String) -> Bool {
            name.range(of: regex, options: .regularExpression) != nil
        }
        for url in roots {
            let root = url.path
            guard root.hasPrefix(home + "/") else { continue }
            let relative = String(root.dropFirst(home.count + 1))
            switch kind {
            case .appCache:
                let name = url.lastPathComponent.lowercased()
                if url.deletingLastPathComponent().path == home + "/Library/Caches", !name.hasPrefix("."),
                   !name.hasPrefix("com.apple."), !name.hasSuffix(".app") { add(root) }
            case .device:
                guard ["iOS", "watchOS", "tvOS"].contains(where: { relative == "Library/Developer/Xcode/\($0) DeviceSupport" }) else { continue }
                let version = #"\A(?:(?:iPhone|iPad|iPod|Watch|AppleTV)\d+,\d+ )?\d+\.\d+(?:\.\d+)?(?: \([A-Za-z0-9]+\))?(?: arm64e?)?\z"#
                for name in children(root) where matches(name, version) { add(root + "/" + name) }
            case .archive:
                guard relative == "Library/Developer/Xcode/Archives" else { continue }
                for day in children(root) where matches(day, #"\A\d{4}-\d{2}-\d{2}\z"#) {
                    let folder = root + "/" + day
                    for name in children(folder) where name.hasSuffix(".xcarchive") { add(folder + "/" + name) }
                }
            case .store:
                guard relative == "Library/pnpm/store" else { continue }
                for name in children(root) where matches(name, #"\Av[0-9]+\z"#) { add(root + "/" + name) }
            case .tool:
                guard relative == ".cache" else { continue }
                let tools: Set<String> = ["uv", "pip", "torch", "huggingface", "ms-playwright", "modelscope",
                                          "yarn", "puppeteer", "node-gyp", "whisper", "matplotlib", "go-build"]
                for name in children(root) where tools.contains(name) { add(root + "/" + name) }
            case .session:
                guard relative == ".codex/sessions" else { continue }
                var folders = [root]
                for pattern in [#"\A\d{4}\z"#, #"\A\d{2}\z"#, #"\A\d{2}\z"#] {
                    folders = folders.flatMap { folder in
                        children(folder).filter { matches($0, pattern) }.map { folder + "/" + $0 }
                    }
                }
                for folder in folders {
                    let day = folder.suffix(10).replacingOccurrences(of: "/", with: "-")
                    let prefix = "rollout-" + day + "T"
                    for name in children(folder) where name.hasPrefix(prefix) && name.hasSuffix(".jsonl") {
                        let suffix = name.dropFirst(prefix.count).dropLast(6)
                        if suffix.count == 45, matches(String(suffix.prefix(9)), #"\A\d{2}-\d{2}-\d{2}-\z"#),
                           UUID(uuidString: String(suffix.suffix(36))) != nil { add(folder + "/" + name) }
                    }
                }
            case .vm:
                guard ["Library/Application Support/Claude-3p/vm_bundles",
                       "Library/Application Support/Claude/vm_bundles"].contains(relative) else { continue }
                for name in children(root) where name.hasSuffix(".bundle") { add(root + "/" + name) }
            case .notion:
                if relative == "Library/Application Support/Notion/Partitions/notion/Service Worker/CacheStorage" { add(root) }
            }
        }
        return targets.sorted { $0.path > $1.path }
    }

    static var runningApps: Set<String> {
        Set(NSWorkspace.shared.runningApplications.flatMap { app in
            [app.bundleIdentifier, app.localizedName].compactMap { $0?.lowercased() }
        })
    }

    func inUse(_ active: Set<String>) -> Bool {
        switch kind {
        case .vm: return active.contains { $0.contains("claude") }
        case .session: return active.contains { $0.contains("codex") }
        case .archive, .device: return active.contains("com.apple.dt.xcode") || active.contains("xcode")
        case .notion: return active.contains { $0.contains("notion") }
        case .appCache:
            let key = name.lowercased()
            return active.contains { key == $0 || key.hasPrefix($0 + ".") || $0.hasPrefix(key + ".") }
        case .store, .tool: return false
        }
    }
}
