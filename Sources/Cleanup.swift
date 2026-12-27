import Foundation
import Darwin

// Rules apply only inside the specific roots registered by Scanner.
enum CleanupRule: String {
    case web = #"(Cache_Data|js|wasm)/[a-f0-9]{16}_[01s]"#
    case go = #"[a-f0-9]{2}/[a-f0-9]{64}-[ad]"#
    case python = #".+\.pyc"#
    case npm = #"(content-v2/sha(1|256|512)/[a-f0-9]{2}/[a-f0-9]{2}/[a-f0-9]+|index-v5/[a-f0-9]{2}/[a-f0-9]{2}/[a-f0-9]+)"#
    case pip = #"([a-f0-9]/){5}[a-f0-9]{56}(\.body)?"#
    case pnpm = #".+\.json"#
    case indexes = #".+"#
    case homebrew = #"[a-f0-9]{64}--[^/]+\.(gz|zip|dmg|pkg|tar\.xz|tar\.zst|json)"#
    case xcode = #"(ModuleCache\.noindex|CompilationCache\.noindex|SymbolCache\.noindex|[^/]+/(Index\.noindex|TextIndex|Build/Intermediates\.noindex))/.+"#
    case logs = #".+\.log(\.[0-9]+)?(\.gz)?"#
    case swift = #".+\.(pcm|swiftmodule|swiftdoc|swiftsourceinfo)"#
    case cargo = #"([^/]+/)?debug/incremental/.+\.(o|bin|rmeta|bc)"#

    func matcher() -> (String, stat) -> Bool {
        let pattern = try! NSRegularExpression(pattern: "\\A(?:\(rawValue))\\z")
        let cutoff = time(nil) - (self == .logs ? 7 * 86400 : 90)
        let owner = getuid()
        return { path, info in
            guard info.st_uid == owner, info.st_nlink == 1, info.st_blocks > 0,
                  info.st_mtimespec.tv_sec <= cutoff, !path.hasSuffix(".DS_Store") else { return false }
            if self == .indexes || self == .xcode {
                let parts = path.lowercased().split(separator: "/")
                guard !parts.contains("localhistory"), !parts.contains("sourcepackages"),
                      let name = parts.last, name != "lock", !name.hasSuffix(".lock"),
                      !name.hasSuffix(".lck") else { return false }
            }
            return pattern.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
        }
    }
}

struct FileID: Hashable {
    let device: dev_t
    let inode: ino_t

    // Ask only for device/inode identifiers, never process arguments or file contents.
    static func opened() throws -> Set<FileID> {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-FDi", "-u", String(getuid())]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var ids = Set<FileID>()
        var device: dev_t?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.first == "f" { device = nil }
            if line.hasPrefix("D0x") { device = dev_t(line.dropFirst(3), radix: 16) }
            if line.first == "i", let device, let inode = ino_t(line.dropFirst()) {
                ids.insert(FileID(device: device, inode: inode))
            }
        }
        guard process.terminationStatus == 0, !ids.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return ids
    }
}

struct CacheFile {
    let url: URL
    let id: FileID
    let bytes: Int64
    private let change: timespec
    private let modified: timespec
    private let length: off_t

    init(url: URL, info: stat) {
        self.url = url
        id = FileID(device: info.st_dev, inode: info.st_ino)
        bytes = Int64(info.st_blocks) * 512
        change = info.st_ctimespec
        modified = info.st_mtimespec
        length = info.st_size
    }

    var isCurrent: Bool {
        var info = stat()
        return !ScanPrivacy.excludes(url.path) && fstatat(AT_FDCWD, url.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 && unchanged(info)
    }

    func unchanged(_ s: stat, afterMove: Bool = false) -> Bool {
        s.st_mode & S_IFMT == S_IFREG && s.st_uid == getuid() && s.st_nlink == 1 && s.st_flags & UInt32(SF_DATALESS) == 0 &&
        id.device == s.st_dev && id.inode == s.st_ino && length == s.st_size &&
        (afterMove || (change.tv_sec == s.st_ctimespec.tv_sec && change.tv_nsec == s.st_ctimespec.tv_nsec)) &&
        modified.tv_sec == s.st_mtimespec.tv_sec && modified.tv_nsec == s.st_mtimespec.tv_nsec
    }
}

struct Selection {
    private(set) var ids = Set<String>()
    private var manual = false

    mutating func update(_ rows: [Finding]) {
        if manual {
            ids.formIntersection(rows.filter(\.canClean).map(\.id))
        } else {
            recommended(rows)
        }
    }

    mutating func recommended(_ rows: [Finding]) {
        ids = Set(rows.filter { $0.canClean && $0.grade == .clean }.map(\.id))
        manual = false
    }

    mutating func toggle(_ row: Finding) {
        guard row.canClean else { return }
        manual = true
        if !ids.insert(row.id).inserted { ids.remove(row.id) }
    }

    mutating func clear() {
        manual = true
        ids.removeAll()
    }

    func items(in rows: [Finding]) -> [Finding] {
        rows.filter { $0.canClean && ids.contains($0.id) }
    }
}

struct CleanupResult {
    var moved = 0
    var bytes: Int64 = 0
    var skipped = 0
    var failed = 0
    var recovery: URL?
    var issue: String?
}

struct CleanupPlan: Identifiable {
    let id = UUID()
    let rows: [Finding]
    let skipped: Int
    private(set) var target: SingleTarget?
    private(set) var blocked: String?
    private var individual: RemovalPlan?
    private(set) var single = false
    var count: Int { target == nil ? rows.reduce(0) { $0 + $1.files.count } : individual?.items.count ?? 0 }
    var bytes: Int64 { target == nil ? rows.reduce(0) { $0 + $1.eligibleBytes } : individual?.items.first?.bytes ?? 0 }
    var warnings: [Finding] {
        guard count > 0 else { return [] }
        return rows.filter { $0.grade != .clean && (target != nil || !$0.files.isEmpty) }
    }
    var requiresAcknowledgement: Bool { !warnings.isEmpty }

    // Freeze this exact set for the confirmation sheet. Do not discover new files on commit.
    init(rows selected: [Finding], opened: Set<FileID>, single: Bool = false) {
        self.single = single
        var omitted = 0
        rows = selected.filter(\.canClean).map { row in
            var ready = row
            ready.files.removeAll { opened.contains($0.id) || !$0.isCurrent }
            omitted += row.files.count - ready.files.count
            return ready
        }
        skipped = omitted
    }

    init(single row: Finding, target: SingleTarget, policy: RemovalPolicy = .current,
         opened: Set<FileID>, active: Set<String>) {
        single = true
        rows = [row]
        skipped = 0
        self.target = target
        guard row.grade != .clean, !row.partial, row.files.isEmpty, row.targets.contains(target) else {
            blocked = "该项目不在可核验的单项范围内，未移动任何内容。"
            return
        }
        guard !target.inUse(active) else {
            blocked = "关联应用正在运行，请先保存工作并完全退出应用，再重新扫描。"
            return
        }
        let plan = RemovalPlan.individual(target, policy: policy, opened: opened)
        individual = plan
        blocked = plan.issues.first?.reason
    }
}

extension CleanupPlan {
    // Keep one recoverable tree in Trash instead of thousands of unrelated cache names.
    func execute(stagingParent: URL, opened: Set<FileID>, riskAccepted: Bool = false, active: Set<String> = [],
                 progress: ((Int, Int) -> Void)? = nil, trash: (URL) throws -> Void) -> CleanupResult {
        var result = CleanupResult(skipped: skipped)
        guard count > 0, blocked == nil, !requiresAcknowledgement || riskAccepted else { return result }
        if let target {
            guard let individual, !target.inUse(active) else {
                return CleanupResult(skipped: 1, issue: "关联应用正在运行，已保留此项。")
            }
            let report = individual.execute(included: [target.path], opened: opened, running: false,
                                            riskAccepted: riskAccepted, trash: trash)
            return CleanupResult(moved: report.moved.count, bytes: report.bytes, failed: report.issues.count,
                                 recovery: report.recovery, issue: report.issues.first?.reason)
        }
        let batch = stagingParent.appending(path: "空间透镜-\(UUID().uuidString)", directoryHint: .isDirectory)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: batch, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        } catch {
            result.failed = count
            return result
        }
        var moved = [CacheFile]()
        var unexpectedChange = false
        var folders = Set<URL>()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        var checked = 0
        let total = count
        let groups = Dictionary(grouping: rows.flatMap(\.files)) { $0.url.deletingLastPathComponent() }
        for (original, files) in groups {
            let source = open(original.path, flags)
            guard source >= 0 else { result.skipped += files.count; continue }
            defer { close(source) }
            let target = batch.appending(path: String(original.path.dropFirst()), directoryHint: .isDirectory)
            do {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                folders.insert(target)
            } catch {
                result.failed += files.count
                continue
            }
            let dest = open(target.path, flags)
            guard dest >= 0 else { result.failed += files.count; continue }
            defer { close(dest) }
            for file in files {
                checked += 1
                if checked.isMultiple(of: 500) { progress?(checked, total) }
                var info = stat()
                let name = file.url.lastPathComponent
                guard !opened.contains(file.id),
                      fstatat(source, name, &info, AT_SYMLINK_NOFOLLOW) == 0, file.unchanged(info) else {
                    result.skipped += 1
                    continue
                }
                guard renameatx_np(source, name, dest, name, UInt32(RENAME_EXCL)) == 0 else {
                    result.failed += 1
                    continue
                }
                moved.append(file)
                // A pathname can change between the last check and the atomic move.
                if fstatat(dest, name, &info, AT_SYMLINK_NOFOLLOW) != 0 || !file.unchanged(info, afterMove: true) {
                    unexpectedChange = true
                }
            }
        }
        if !moved.isEmpty {
            do {
                guard !unexpectedChange else { throw CocoaError(.fileWriteUnknown) }
                try trash(batch)
                result.moved = moved.count
                result.bytes = moved.reduce(0) { $0 + $1.bytes }
                return result
            } catch {
                // Never fall back to permanent deletion. A regenerated file must not be overwritten.
                for file in moved {
                    let staged = batch.appending(path: String(file.url.path.dropFirst()))
                    let original = open(file.url.deletingLastPathComponent().path, flags)
                    defer { if original >= 0 { close(original) } }
                    if original < 0 || renameatx_np(AT_FDCWD, staged.path, original,
                                                    file.url.lastPathComponent, UInt32(RENAME_EXCL)) != 0 {
                        result.recovery = batch
                    }
                }
                result.failed += moved.count
            }
        }
        // Only remove empty staging directories, never source folders or remaining files.
        for folder in folders {
            var current = folder
            while current.path.hasPrefix(batch.path + "/") && rmdir(current.path) == 0 {
                current.deleteLastPathComponent()
            }
        }
        rmdir(batch.path)
        return result
    }
}
