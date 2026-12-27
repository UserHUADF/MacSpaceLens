import Darwin
import Foundation

enum DiskWalker {
    static let localRoots = ["/"]
    private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
    private static let excluded: Set<String> = ["/Volumes", "/System/Volumes", "/dev", "/net", "/home", "/Network", "/.vol"]

    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    // Use an explicit stack. Deep package trees can exhaust a background thread's call stack.
    private struct Folder {
        let stream: UnsafeMutablePointer<DIR>
        let path: String
        let prefix: String
        let info: stat
        var bytes: Int64
        var partial = false
    }

    static func walk(roots: [String], strict: Bool = false, archive: Bool = false, cancelled: () -> Bool,
                     visit: (_ path: String, _ allocated: Int64, _ info: stat, _ partial: Bool) -> Void,
                     issue: (_ path: String) -> Void) {
        // A dispatch worker may be reused by another task. Restore its original policy.
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let original = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        let changed = original >= 0 && setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        defer {
            if changed { setiopolicy_np(policy, IOPOL_SCOPE_THREAD, original) }
        }

        typealias Usage = (bytes: Int64, partial: Bool)
        var links = Set<Identity>()
        var priority = [Identity: Usage]()
        var dataDevice: dev_t?

        func scan(_ root: String, _ rootInfo: stat, _ device: dev_t) -> Usage {
            var stack = [Folder]()
            defer { for folder in stack { closedir(folder.stream) } }

            // Leave a directory on the stack until all its children have been reported.
            func enter(_ parent: Int32, _ name: String, _ path: String, _ info: stat) -> Usage? {
                let bytes = Int64(info.st_blocks) * 512
                switch info.st_mode & S_IFMT {
                case S_IFREG:
                    // Every hard link is searchable, but only charge its blocks once.
                    visit(path, bytes, info, false)
                    if info.st_nlink > 1 && !links.insert(Identity(info)).inserted { return (0, false) }
                    return (bytes, false)
                case S_IFDIR:
                    if let cached = priority[Identity(info)] { return cached }
                default:
                    return (0, false)
                }

                func unreadable() -> Usage {
                    issue(path)
                    visit(path, bytes, info, true)
                    return (bytes, true)
                }

                guard info.st_flags & UInt32(SF_DATALESS) == 0 else { return unreadable() }
                let fd = openat(parent, name, flags)
                guard fd >= 0 else { return unreadable() }
                var opened = stat()
                guard fstat(fd, &opened) == 0, Identity(opened) == Identity(info), let stream = fdopendir(fd) else {
                    close(fd)
                    return unreadable()
                }
                stack.append(Folder(stream: stream, path: path, prefix: path == "/" ? "/" : path + "/",
                                    info: info, bytes: bytes))
                return nil
            }

            if let result = enter(AT_FDCWD, root, root, rootInfo) { return result }
            while !cancelled() {
                let index = stack.count - 1
                let folder = stack[index]
                errno = 0
                guard let entry = readdir(folder.stream) else {
                    let failed = errno != 0
                    if failed { issue(folder.path) }
                    let partial = failed || folder.partial
                    closedir(folder.stream)
                    stack.removeLast()
                    visit(folder.path, folder.bytes, folder.info, partial)
                    if stack.isEmpty { return (folder.bytes, partial) }
                    stack[index - 1].bytes += folder.bytes
                    if partial { stack[index - 1].partial = true }
                    continue
                }
                let childName = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(validatingUTF8: $0) }
                }
                guard let childName else {
                    issue(folder.path)
                    stack[index].partial = true
                    continue
                }
                if childName == "." || childName == ".." { continue }
                let childPath = folder.prefix + childName
                if (folder.path == "/" || folder.path == "/System") && excluded.contains(childPath) { continue }
                let privacy = ScanPrivacy.kind(childName)
                if privacy != .visible || ScanPrivacy.syncedHomeFolder(childPath) {
                    // Artwork inside an app is omitted from the index. The user can still
                    // uninstall the application as a unit, never an enclosing residue folder.
                    if strict || privacy != .image || !folder.prefix.lowercased().contains(".app/contents/") {
                        stack[index].partial = true
                    }
                    continue
                }
                let fd = dirfd(folder.stream)
                var child = stat()
                guard fstatat(fd, childName, &child, AT_SYMLINK_NOFOLLOW) == 0 else {
                    issue(childPath)
                    stack[index].partial = true
                    continue
                }
                guard child.st_dev == device || child.st_dev == dataDevice else {
                    if strict { stack[index].partial = true }
                    continue
                }
                let type = child.st_mode & S_IFMT
                let blockedApp = strict && childName.lowercased().hasSuffix(".app") &&
                    !(archive && folder.prefix.hasPrefix(root + "/Products/Applications/"))
                if child.st_flags & UInt32(SF_DATALESS) != 0 || blockedApp ||
                    (strict && (DiskStamp(child).restricted || (type != S_IFREG && type != S_IFDIR))) {
                    stack[index].partial = true
                    continue
                }
                if let result = enter(fd, childName, childPath, child) {
                    stack[index].bytes += result.bytes
                    if result.partial { stack[index].partial = true }
                }
            }
            return (0, true)
        }

        for root in roots {
            if cancelled() { return }
            if ScanPrivacy.excludes(root) { continue }
            var info = stat()
            guard fstatat(AT_FDCWD, root, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
                issue(root)
                continue
            }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { continue }
            if root == "/" {
                // Enter Data through the unified startup namespace, never via its duplicate mount.
                var data = stat()
                if fstatat(AT_FDCWD, "/System/Volumes/Data", &data, AT_SYMLINK_NOFOLLOW_ANY) == 0 {
                    dataDevice = data.st_dev
                }
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                var first = ["/Applications", "/System/Applications"]
                if home.hasPrefix("/Users/") {
                    first.insert(home + "/Downloads", at: 0)
                    first += ["Applications", "Desktop", "Documents"].map { home + "/" + $0 }
                }
                for path in first {
                    if cancelled() { return }
                    if ScanPrivacy.excludes(path) { continue }
                    var folder = stat()
                    guard fstatat(AT_FDCWD, path, &folder, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                          folder.st_mode & S_IFMT == S_IFDIR,
                          folder.st_dev == info.st_dev || folder.st_dev == dataDevice else { continue }
                    priority[Identity(folder)] = scan(path, folder, info.st_dev)
                }
            }
            if cancelled() { return }
            _ = scan(root, info, info.st_dev)
        }
    }
}
