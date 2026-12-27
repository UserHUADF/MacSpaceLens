import Foundation
import Darwin

struct RemovalPolicy {
    static let current = RemovalPolicy(home: FileManager.default.homeDirectoryForCurrentUser.path)
    let home: String
    var stagingParent: URL { URL(filePath: home + "/Library/Application Support", directoryHint: .isDirectory) }

    func blocked(_ entry: CatalogEntry) -> String? {
        let path = entry.path
        let directory = (path as NSString).deletingLastPathComponent.lowercased()
        let components = directory.split(separator: "/")
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return "路径无效。" }
        if ScanPrivacy.excludes(path) { return "照片和 iCloud 不在扫描或清理范围内。" }
        if entry.partial { return "没有完整读取这个项目，请检查权限后重新扫描。" }
        if entry.stamp.restricted { return "受保护、仅在云端或存在多个硬链接，无法安全移走。" }
        if entry.identifier?.lowercased() == "io.github.userhuadf.macspacelens" ||
            path == Bundle.main.bundleURL.path { return "不能卸载正在使用的空间透镜。" }
        if components.contains(where: { part in
            [".app", ".appex", ".framework", ".bundle", ".plugin", ".xpc", ".pkg", ".mpkg",
             ".photoslibrary", ".photolibrary"].contains(where: { part.hasSuffix($0) })
        }) { return "这是其他软件包或资料库的内部文件，请通过所属应用管理。" }
        guard path.hasPrefix(home + "/") || path.hasPrefix("/Users/Shared/") ||
              (path.hasPrefix("/Applications/") && entry.kind != .file) else {
            return "系统目录和其他用户的文件仅供查看。"
        }
        if path.hasPrefix(home + "/") {
            let relative = String(path.dropFirst(home.count + 1)).lowercased()
            let protected = [".trash/", ".ssh/", ".gnupg/", ".aws/", ".codex/sessions/", "library/keychains/",
                             "library/group containers/", "library/containers/", "library/mail/", "library/messages/",
                             "library/developer/coresimulator/", "library/application support/空间透镜-"]
            if protected.contains(where: { relative.hasPrefix($0) }) {
                return "此处可能包含凭据、会话、共享数据或恢复文件，仅供查看。"
            }
            if entry.kind == .app && relative.hasPrefix("library/") {
                return "资源库内的组件请通过所属应用管理。"
            }
        }
        if entry.kind == .app && entry.identifier == nil { return "应用标识不完整，无法核对卸载范围。" }
        return nil
    }
}

enum RemovalRole: String {
    case file = "文件", installer = "安装包或映像", program = "应用程序"
    case cache = "缓存", logs = "日志", preferences = "偏好设置", state = "窗口与会话状态"
    case support = "应用支持数据", website = "网页与登录数据", archive = "发布归档"

    var optionalData: Bool {
        switch self {
        case .preferences, .state, .support, .website: return true
        default: return false
        }
    }
}

struct RemovalIssue: Identifiable {
    let path: String
    let reason: String
    var id: String { path }
}

struct RemovalReport {
    var moved = [String]()
    var directories = [String]()
    var bytes: Int64 = 0
    var issues = [RemovalIssue]()
    var recovery: URL?
}

private enum Verification: String, Error {
    case changed = "路径、文件身份或内容已变化，请重新扫描。"
    case access = "权限不足，或包含照片、云端内容、链接等受保护项目，已跳过。"
    case busy = "正在使用，请退出相关应用后重试。"
    case failed = "无法移动，请检查访问权限和磁盘空间。"
}

struct RemovalItem: Identifiable {
    let path: String
    let role: RemovalRole
    let bytes: Int64
    let stamp: DiskStamp
    let modified: Int64
    // Bundles move as units. Never follow a symlink inside a bundle.
    private let contents: Set<DiskStamp>?
    private let strict: Bool
    var isDirectory: Bool { contents != nil }
    var id: String { path }

    init(path: String, role: RemovalRole, expected: DiskStamp?, opened: Set<FileID>,
         staged: Bool = false, strict: Bool = false) throws {
        self.strict = strict
        let info = try Self.inspect(path, role: role, staged: staged)
        let stamp = DiskStamp(info)
        if let expected, stamp != expected { throw Verification.changed }
        guard !opened.contains(stamp.id) else { throw Verification.busy }
        self.stamp = stamp
        self.path = path
        self.role = role
        modified = Int64(info.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_mtimespec.tv_nsec)
        if info.st_mode & S_IFMT == S_IFDIR {
            var records = Set<DiskStamp>()
            var total: Int64?
            var failure: Verification?
            DiskWalker.walk(roots: [path], strict: strict, archive: role == .archive,
                            cancelled: { failure != nil || Task.isCancelled }, visit: { current, size, data, partial in
                let key = DiskStamp(data)
                if partial || data.st_flags & UInt32(SF_DATALESS) != 0 ||
                    (role != .program && data.st_uid != getuid()) { failure = .access }
                if opened.contains(key.id) { failure = .busy }
                if current == path {
                    if key != stamp { failure = .changed }
                    total = size
                } else {
                    records.insert(key)
                }
            }, issue: { _ in failure = .access })
            if let failure { throw failure }
            guard let total else { throw Verification.changed }
            contents = records
            bytes = total
        } else {
            contents = nil
            bytes = Int64(info.st_blocks) * 512
        }
    }

    private static func inspect(_ path: String, role: RemovalRole, staged: Bool) throws -> stat {
        guard !ScanPrivacy.excludes(path) else { throw Verification.access }
        var info = stat()
        guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { throw Verification.changed }
        let directory = info.st_mode & S_IFMT == S_IFDIR
        guard (directory || info.st_mode & S_IFMT == S_IFREG), !DiskStamp(info).restricted,
              info.st_uid == getuid() || (role == .program && (staged || path.hasPrefix("/Applications/"))),
              (!directory || role != .file), (directory || role != .program) else { throw Verification.access }
        return info
    }

    fileprivate func verify(at location: String, opened: Set<FileID>, staged: Bool) throws {
        let now = try RemovalItem(path: location, role: role, expected: staged ? nil : stamp, opened: opened,
                                  staged: staged, strict: strict)
        // Renaming changes the root ctime. Its identity, mtime and children must still match.
        guard now.stamp.id == stamp.id, now.modified == modified, now.contents == contents,
              now.bytes == bytes else { throw Verification.changed }
    }
}

struct RemovalPlan: Identifiable {
    let id = UUID()
    let app: CatalogEntry?
    private let policy: RemovalPolicy
    private(set) var items = [RemovalItem]()
    private(set) var issues = [RemovalIssue]()
    private(set) var note: String?
    private var residueScanner: ResidueScanner?
    private var residueIDs = [String: String]()
    var isResidue: Bool { residueScanner != nil }

    private init(app: CatalogEntry?, policy: RemovalPolicy) {
        self.app = app
        self.policy = policy
    }

    private mutating func reject(_ path: String, _ reason: String) {
        issues.append(RemovalIssue(path: path, reason: reason))
    }

    private mutating func add(_ path: String, role: RemovalRole, expected: DiskStamp?, opened: Set<FileID>) {
        do {
            items.append(try RemovalItem(path: path, role: role, expected: expected, opened: opened))
        } catch {
            reject(path, (error as? Verification ?? .access).rawValue)
        }
    }

    static func individual(_ target: SingleTarget, policy: RemovalPolicy, opened: Set<FileID>) -> Self {
        var plan = Self(app: nil, policy: policy)
        guard target.home == policy.home else { plan.reject(target.path, Verification.access.rawValue); return plan }
        do {
            let role: RemovalRole = target.kind == .archive ? .archive : .support
            let item = try RemovalItem(path: target.path, role: role, expected: target.stamp, opened: opened, strict: true)
            guard item.isDirectory == (target.kind != .session) else { throw Verification.changed }
            plan.items = [item]
        } catch {
            plan.reject(target.path, (error as? Verification ?? .access).rawValue)
        }
        return plan
    }

    static func files(_ entries: [CatalogEntry], policy: RemovalPolicy = .current, opened: Set<FileID>) -> Self {
        var plan = Self(app: nil, policy: policy)
        var seen = Set<String>()
        for entry in entries where seen.insert(entry.path).inserted {
            if let reason = policy.blocked(entry) {
                plan.reject(entry.path, reason)
            } else if entry.kind == .app {
                plan.reject(entry.path, "应用必须单独确认卸载。")
            } else {
                plan.add(entry.path, role: entry.kind == .installer ? .installer : .file,
                         expected: entry.stamp, opened: opened)
            }
        }
        return plan
    }

    static func residues(_ selected: [Residue], scanner: ResidueScanner = .local, opened: Set<FileID>) throws -> Self {
        var plan = Self(app: nil, policy: scanner.policy)
        plan.residueScanner = scanner
        let protected = try scanner.protectedIDs(Set(selected.map(\.identifier)))
        var seen = Set<String>()
        for entry in selected where seen.insert(entry.id).inserted {
            let item = entry.item
            guard !protected.contains(entry.identifier), item.path.hasPrefix(scanner.policy.home + "/Library/") else {
                plan.reject(item.path, "检测到关联应用，已保留。")
                continue
            }
            do {
                try item.verify(at: item.path, opened: opened, staged: false)
                plan.items.append(item)
                plan.residueIDs[item.path] = entry.identifier
            } catch {
                plan.reject(item.path, (error as? Verification ?? .access).rawValue)
            }
        }
        return plan
    }

    static func uninstall(_ entry: CatalogEntry, policy: RemovalPolicy = .current, opened: Set<FileID>,
                          running: Bool, unique: Bool?) -> Self {
        var plan = Self(app: entry, policy: policy)
        if let reason = policy.blocked(entry) { plan.reject(entry.path, reason); return plan }
        if running { plan.reject(entry.path, Verification.busy.rawValue); return plan }
        guard entry.kind == .app, let identifier = entry.identifier,
              AppMetadata(path: entry.path).identifier == identifier else {
            plan.reject(entry.path, Verification.changed.rawValue)
            return plan
        }
        plan.add(entry.path, role: .program, expected: entry.stamp, opened: opened)
        guard !plan.items.isEmpty else { return plan }
        guard unique == true else {
            plan.note = unique == nil
                ? "需完成扫描才能检查其他副本。本次只能卸载应用，如需清理残留，请等扫描完成后再试。"
                : "发现同一标识的其他应用副本，为保护共用数据，本次只能卸载所选应用。"
            return plan
        }
        guard identifier.utf8.count <= 180, !identifier.lowercased().hasPrefix("com.apple."),
              identifier.range(of: #"\A[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+\z"#, options: .regularExpression) != nil else {
            plan.note = "该标识不适合自动匹配残留，本次仅卸载应用。"
            return plan
        }

        // Exact bundle IDs only. Never infer ownership from an app's display name or a prefix.
        let paths: [(String, RemovalRole)] = [
            ("Caches/\(identifier)", .cache), ("Logs/\(identifier)", .logs),
            ("Containers/\(identifier)/Data/Library/Caches", .cache),
            ("Containers/\(identifier)/Data/Library/Logs", .logs),
            ("Containers/\(identifier)/Data/Library/Preferences/\(identifier).plist", .preferences),
            ("Containers/\(identifier)/Data/Library/Application Support/\(identifier)", .support),
            ("Preferences/\(identifier).plist", .preferences),
            ("Saved Application State/\(identifier).savedState", .state),
            ("Application Support/\(identifier)", .support),
            ("WebKit/\(identifier)", .website), ("HTTPStorages/\(identifier)", .website),
            ("HTTPStorages/\(identifier).binarycookies", .website), ("Cookies/\(identifier).binarycookies", .website)
        ]
        for (relative, role) in paths {
            let path = policy.home + "/Library/" + relative
            if ScanPrivacy.excludes(path) { continue }
            var info = stat()
            if fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) != 0 {
                if errno != ENOENT { plan.reject(path, Verification.access.rawValue) }
                continue
            }
            plan.add(path, role: role, expected: DiskStamp(info), opened: opened)
        }
        if plan.items.count == 1 {
            plan.note = "没有找到可安全移走的匹配残留，本次仅卸载应用。"
        }
        return plan
    }
}

extension RemovalPlan {
    // Only paths frozen in this preview can enter the batch. The UI calls this
    // after an explicit confirmation and a second check of running/open files.
    func execute(included: Set<String>, opened: Set<FileID>, running: Bool, riskAccepted: Bool = false,
                 trash: (URL) throws -> Void) -> RemovalReport {
        var report = RemovalReport(issues: issues)
        var request = items.filter { included.contains($0.path) }
        guard !request.isEmpty else { return report }
        if !riskAccepted && (isResidue || request.contains(where: { $0.role.optionalData || $0.role == .archive })) {
            report.issues += request.map { RemovalIssue(path: $0.path, reason: "未确认清理风险，已保留。") }
            return report
        }
        if let scanner = residueScanner {
            let identifiers = Set(request.compactMap { residueIDs[$0.path] })
            let protected = try? scanner.protectedIDs(identifiers)
            request.removeAll { item in
                if let id = residueIDs[item.path], let protected, !protected.contains(id) { return false }
                let reason = protected == nil ? "无法复核应用安装状态，已保留。" : "检测到关联应用，已保留。"
                report.issues.append(RemovalIssue(path: item.path, reason: reason))
                return true
            }
            guard !request.isEmpty else { return report }
        }
        if let app {
            guard request.first?.path == app.path, !running else {
                report.issues.append(RemovalIssue(path: app.path, reason: running ? Verification.busy.rawValue : "未确认卸载应用。"))
                return report
            }
        }
        let fm = FileManager.default
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let parent = policy.stagingParent
        let name = "空间透镜-" + UUID().uuidString
        let batch = parent.appending(path: name, directoryHint: .isDirectory)
        let container = open(parent.path, flags)
        defer { if container >= 0 { close(container) } }
        guard container >= 0, mkdirat(container, name, 0o700) == 0 else {
            report.issues.append(RemovalIssue(path: parent.path, reason: "无法建立暂存目录，未移动任何项目。"))
            return report
        }

        var staged = [(item: RemovalItem, location: URL)]()
        var folders = Set<URL>()
        defer {
            // rmdir can only remove empty, newly created staging directories.
            for folder in folders {
                var current = folder
                while current.path.hasPrefix(batch.path + "/") && rmdir(current.path) == 0 {
                    current.deleteLastPathComponent()
                }
            }
            rmdir(batch.path)
        }

        func move(_ item: RemovalItem) throws -> URL {
            let original = URL(filePath: item.path, directoryHint: .notDirectory)
            let target = batch.appending(path: String(item.path.dropFirst()), directoryHint: .notDirectory)
            let folder = target.deletingLastPathComponent()
            try item.verify(at: item.path, opened: opened, staged: false)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            folders.insert(folder)
            let source = open(original.deletingLastPathComponent().path, flags)
            let dest = open(folder.path, flags)
            defer {
                if source >= 0 { close(source) }
                if dest >= 0 { close(dest) }
            }
            let file = original.lastPathComponent
            var info = stat()
            guard source >= 0, dest >= 0, fstatat(source, file, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  DiskStamp(info) == item.stamp else { throw Verification.changed }
            guard renameatx_np(source, file, dest, file, UInt32(RENAME_EXCL)) == 0 else { throw Verification.failed }
            return target
        }

        for item in request {
            do {
                let location = try move(item)
                staged.append((item, location))
            } catch {
                report.issues.append(RemovalIssue(path: item.path, reason: (error as? Verification ?? .failed).rawValue))
                // No residue may move if the application itself could not be moved.
                if item.role == .program { return report }
            }
        }
        guard !staged.isEmpty else { return report }
        do {
            for (item, location) in staged {
                try item.verify(at: location.path, opened: opened, staged: true)
            }
            try trash(batch)
            report.moved = staged.map { $0.item.path }
            report.directories = staged.compactMap { $0.item.isDirectory ? $0.item.path : nil }
            report.bytes = staged.reduce(0) { $0 + $1.item.bytes }
        } catch {
            for (item, location) in staged.reversed() {
                let original = URL(filePath: item.path, directoryHint: .notDirectory)
                let source = open(location.deletingLastPathComponent().path, flags)
                let dest = open(original.deletingLastPathComponent().path, flags)
                defer {
                    if source >= 0 { close(source) }
                    if dest >= 0 { close(dest) }
                }
                let restored = source >= 0 && dest >= 0 &&
                    renameatx_np(source, location.lastPathComponent, dest, original.lastPathComponent, UInt32(RENAME_EXCL)) == 0
                if !restored { report.recovery = batch }
                let message = restored ? "未能移入废纸篓，已退回原处。" : "无法自动退回，请检查暂存文件。"
                report.issues.append(RemovalIssue(path: item.path, reason: message))
            }
        }
        return report
    }
}
