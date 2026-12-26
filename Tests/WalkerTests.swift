import Darwin
import Foundation

func testDiskWalker() throws {
    let fm = FileManager.default
    guard let temporary = realpath(fm.temporaryDirectory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
    defer { free(temporary) }
    let root = URL(filePath: String(cString: temporary)).appending(path: UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }

    let app = root.appending(path: ".hidden/示例.app")
    let contents = app.appending(path: "Contents")
    let package = root.appending(path: "Install.pkg")
    for directory in [contents, package] {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let file = contents.appending(path: ".data")
    let alias = contents.appending(path: "hard-link")
    let image = package.appending(path: "image.dmg")
    try Data(repeating: 42, count: 8192).write(to: file)
    try fm.linkItem(at: file, to: alias)
    try Data().write(to: image)
    let timestamp: Int64 = 1_700_000_000
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(timestamp))],
                         ofItemAtPath: file.path)
    try fm.createSymbolicLink(at: root.appending(path: "cycle"), withDestinationURL: root)
    try fm.createSymbolicLink(at: root.appending(path: "link.dmg"), withDestinationURL: file)

    func blocks(_ url: URL) -> Int64 {
        var info = stat()
        precondition(lstat(url.path, &info) == 0)
        return Int64(info.st_blocks) * 512
    }
    let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
    let before = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
    var order = [String]()
    var sizes = [String: Int64]()
    var issues = [String]()
    DiskWalker.walk(roots: [root.path], cancelled: { false }, visit: { path, bytes, info, partial in
        let directory = info.st_mode & S_IFMT == S_IFDIR
        let modified = Int64(info.st_mtimespec.tv_sec)
        precondition(!partial)
        precondition(getiopolicy_np(policy, IOPOL_SCOPE_THREAD) & IOPOL_MATERIALIZE_DATALESS_FILES_BASIC_MASK
                     == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        order.append(path)
        sizes[path] = bytes
        if path == file.path || path == alias.path {
            precondition(!directory && bytes == blocks(file) && modified == timestamp)
        } else {
            precondition(directory == (path != image.path))
        }
    }, issue: { issues.append($0) })
    precondition(issues.isEmpty && order.last == root.path && order.count == 8, "order=\(order) issues=\(issues)")
    precondition(Set(order) == Set([file, alias, image, contents, app, app.deletingLastPathComponent(), package, root].map(\.path)))
    precondition(order.firstIndex(of: file.path)! < order.firstIndex(of: contents.path)!)
    precondition(order.firstIndex(of: contents.path)! < order.firstIndex(of: app.path)!)
    precondition(sizes[app.path] == blocks(file) + blocks(contents) + blocks(app))
    precondition(sizes[package.path] == blocks(image) + blocks(package))
    precondition(getiopolicy_np(policy, IOPOL_SCOPE_THREAD) == before)

    var visits = 0
    DiskWalker.walk(roots: [root.path, root.path + "/missing"], cancelled: { visits > 0 },
                    visit: { _, _, _, _ in visits += 1 }, issue: { issues.append($0) })
    precondition(visits == 1 && issues.isEmpty && getiopolicy_np(policy, IOPOL_SCOPE_THREAD) == before)
    let missing = root.path + "/missing"
    DiskWalker.walk(roots: [missing], cancelled: { false },
                    visit: { _, _, _, _ in preconditionFailure("Missing root was visited") },
                    issue: { issues.append($0) })
    precondition(issues == [missing])

    // A symlink in an intermediate component must also block entry.
    let linkedRoot = root.path + "/cycle/.hidden"
    DiskWalker.walk(roots: [linkedRoot], cancelled: { false },
                    visit: { _, _, _, _ in preconditionFailure("Followed a symbolic link") },
                    issue: { issues.append($0) })
    precondition(issues == [missing, linkedRoot])

    if geteuid() != 0 {
        precondition(chmod(contents.path, 0) == 0)
        defer { _ = chmod(contents.path, 0o700) }
        var partials = Set<String>()
        issues.removeAll()
        DiskWalker.walk(roots: [root.path], cancelled: { false }, visit: { path, _, _, partial in
            if partial { partials.insert(path) }
        }, issue: { issues.append($0) })
        precondition(issues == [contents.path])
        precondition(partials == Set([contents.path, app.path, app.deletingLastPathComponent().path, root.path]))
    }
    print("Passed: hidden files, bundles, postorder, links, allocated blocks, cancellation and read failures")
}
