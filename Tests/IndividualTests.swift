import Foundation

func testIndividualCleanup(in home: URL) throws {
    let fm = FileManager.default
    let support = home.appending(path: "Library/Application Support")
    let policy = RemovalPolicy(home: home.path)
    func seed(_ relative: String) throws -> URL {
        let file = home.appending(path: relative)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8192).write(to: file)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -172800)], ofItemAtPath: file.path)
        return file
    }
    let first = try seed("Library/Application Support/Claude-3p/vm_bundles/claudevm.bundle/sessiondata.img")
    let second = try seed("Library/Application Support/Claude/vm_bundles/other.bundle/store")
    let record = try seed(".codex/sessions/2025/04/13/rollout-2025-04-13T09-10-04-01234567-89ab-cdef-0123-456789abcdef.jsonl")
    let recent = try seed(".codex/sessions/2025/04/13/rollout-2025-04-13T09-10-05-01234567-89ab-cdef-0123-456789abcdef.jsonl")
    try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: recent.path)
    let untouched = try [
        recent,
        seed(".codex/sessions/2025/04/13/rollout-2025-04-13T09-10-04-0123456789abcdef0123456789abcdef0123.jsonl"),
        seed(".codex/sessions/2025/04/13/rollout-2025-04-14T09-10-04-01234567-89ab-cdef-0123-456789abcdef.jsonl"),
        seed(".codex/sessions/2025/04/13/private.jsonl"),
        seed(".codex/sessions/unrecognised"),
        seed("Library/Application Support/Claude-3p/vm_bundles/notes/private"),
        seed("Library/Application Support/空间透镜-" + UUID().uuidString + "/recovery"),
        seed("Library/Developer/CoreSimulator/Devices/important"),
        seed("Library/Developer/Xcode/iOS DeviceSupport/notes 17.4/private"),
        seed("Library/Application Support/Steam/steamapps/important"),
        seed(".cache/Photos/hidden"), seed(".cache/iCloud/hidden"),
        seed("Library/Developer/Xcode/Archives/2024-02-03/unfinished/important")
    ]
    let archive = try seed("Library/Developer/Xcode/Archives/2024-02-03/Example.xcarchive/Products/Applications/Example.app/Contents/Info.plist")
    let dev = try seed("Library/Developer/Xcode/iOS DeviceSupport/17.4 (21E219)/Symbols/record")
    let store = try seed("Library/pnpm/store/v10/files/a")
    let tool = try seed(".cache/uv/package.dat")
    let protected = try seed(".cache/pip/portrait.heic")
    let cloud = try seed(".cache/torch/Mobile Documents/local")
    func scan() -> [Finding] {
        Scanner.scan(home: home, temp: home.appending(path: "tmp"), systemRoot: home) { _ in }
    }
    let rows = scan()
    func row(_ name: String) -> Finding { rows.first { $0.name == name }! }
    func exists(_ file: URL) -> Bool { fm.fileExists(atPath: file.path) }
    func plan(_ finding: Finding, _ target: SingleTarget, active: Set<String> = [], opened: Set<FileID> = []) -> CleanupPlan {
        CleanupPlan(single: finding, target: target, policy: policy, opened: opened, active: active)
    }
    let vm = row("Claude 虚拟机资源")
    let sessions = row("Codex 会话记录")
    let target = vm.targets.first { $0.path == first.deletingLastPathComponent().path }!
    precondition(vm.targets.count == 2 && sessions.targets.map(\.path) == [record.path])
    precondition(!vm.canClean && !sessions.canClean)
    var selection = Selection()
    for item in rows { selection.toggle(item) }
    precondition(selection.ids.isEmpty && CleanupPlan(rows: rows, opened: []).count == 0)
    for name in ["未完成的清理暂存", "模拟器设备数据", "Steam 游戏库"] {
        precondition(row(name).targets.isEmpty)
    }
    for name in ["Xcode 发布归档", "真机调试支持文件", "pnpm 依赖仓库", "Codex 会话记录"] {
        let finding = row(name)
        precondition(finding.targets.count == 1)
        let preview = plan(finding, finding.targets[0])
        precondition(preview.count == 1 && preview.requiresAcknowledgement && preview.bytes > 0)
    }
    precondition(plan(sessions, target).count == 0)
    precondition(plan(vm, target, active: ["com.anthropic.claudefordesktop"]).count == 0)
    precondition(plan(sessions, sessions.targets[0], active: ["com.openai.codex"]).count == 0)
    let resources = row("本地运行时与工具资源")
    precondition(resources.targets.count == 3)
    for choice in resources.targets {
        let preview = plan(resources, choice)
        precondition(preview.count == (choice.path.hasSuffix("/uv") ? 1 : 0))
    }
    let outside = try seed("Library/Developer/Xcode/Archives/2024-02-03/Extra.xcarchive/Products/ApplicationsOther/Example.app/Contents/Info.plist")
    let archives = scan().first { $0.name == "Xcode 发布归档" }!
    let unexpected = archives.targets.first { $0.name == "Extra.xcarchive" }!
    precondition(plan(archives, unexpected).count == 0 && exists(outside))
    var info = stat()
    precondition(lstat(first.path, &info) == 0)
    let used = Set([DiskStamp(info).id])
    precondition(plan(vm, target, opened: used).count == 0)
    let original = plan(vm, target)
    precondition(original.count == 1 && original.warnings.map(\.name) == [vm.name])
    precondition(original.execute(stagingParent: support, opened: []) { _ in preconditionFailure() }.moved == 0)
    let busy = original.execute(stagingParent: support, opened: used, riskAccepted: true) { _ in preconditionFailure() }
    precondition(busy.moved == 0 && exists(first))
    let active = original.execute(stagingParent: support, opened: [], riskAccepted: true,
                                  active: ["com.anthropic.claudefordesktop"]) { _ in preconditionFailure() }
    precondition(active.moved == 0 && exists(first))
    let change = try seed("Library/Application Support/Claude-3p/vm_bundles/claudevm.bundle/new")
    let stale = original.execute(stagingParent: support, opened: [], riskAccepted: true) { _ in preconditionFailure() }
    precondition(stale.moved == 0 && exists(first) && exists(change))
    let refreshed = scan().first { $0.id == vm.id }!
    let ready = plan(refreshed, refreshed.targets.first { $0.path == target.path }!)
    let destination = home.appending(path: "Fake Trash")
    let result = ready.execute(stagingParent: support, opened: [], riskAccepted: true) {
        try fm.moveItem(at: $0, to: destination)
    }
    precondition(result.moved == 1 && !exists(first) && !exists(change))
    precondition(exists(destination.appending(path: String(first.path.dropFirst()))))
    precondition((untouched + [archive, dev, store, tool, protected, cloud, second, record]).allSatisfy(exists))
    print("Passed: explicit risk consent, single verified item, protected roots, app activity, stale snapshots and other selections")
}
