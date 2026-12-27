import Foundation

func checkCleanup(in root: URL) throws {
    let fm = FileManager.default
    let home = root.appending(path: "home")
    let temp = root.appending(path: "tmp")
    let support = home.appending(path: "Library/Application Support")
    try fm.createDirectory(at: support, withIntermediateDirectories: true)
    let trash = root.appending(path: "mock-trash")
    func seed(_ path: String, old: Bool = true) throws -> URL {
        let file = home.appending(path: path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: 8192).write(to: file)
        if old {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -864000)], ofItemAtPath: file.path)
        }
        return file
    }
    func scan() -> [Finding] {
        Scanner.scan(home: home, temp: temp, systemRoot: root) { _ in }
    }
    func present(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
    let base = "Library/Caches/Google/Chrome/Default/Cache/Cache_Data/"
    let cache = try seed(base + "aaaaaaaaaaaaaaaa_0")
    let changed = try seed(base + "bbbbbbbbbbbbbbbb_1")
    let busy = try seed(base + "cccccccccccccccc_0")
    let becomesBusy = try seed(base + "dddddddddddddddd_0")
    let replaced = try seed(base + "eeeeeeeeeeeeeeee_0")
    let kept = try [
        seed(base + "ffffffffffffffff_1", old: false),
        seed(base + "index"), seed(base + "LOCK"), seed(base + "personal.txt"),
        seed(".codex/sessions/session.jsonl"), seed("Library/Developer/CoreSimulator/Devices/important"),
        seed("Library/Developer/Xcode/iOS DeviceSupport/important"),
        seed("Library/Developer/Xcode/DerivedData/App/SourcePackages/checkouts/lib/file.swift"),
        seed("Library/Caches/JetBrains/IDE/LocalHistory/records"),
        seed("Library/Logs/current.log", old: false)
    ]
    let log = try seed("Library/Logs/example/old.log")
    let py = try seed("Library/Caches/com.apple.python/abc.pyc")
    try fm.createSymbolicLink(at: home.appending(path: base + "1111111111111111_0"), withDestinationURL: kept[4])
    try fm.linkItem(at: kept[4], to: home.appending(path: base + "2222222222222222_0"))

    let rows = scan()
    let chrome = rows.first { $0.name.contains("Chrome") }!
    let logs = rows.first { $0.name == "应用日志" }!
    let python = rows.first { $0.name.contains("Python") }!
    var selection = Selection()
    selection.update(rows)
    precondition(selection.ids == [chrome.id, python.id] && chrome.files.count == 5)
    selection.toggle(python)
    selection.toggle(logs)
    selection.update(rows)
    precondition(selection.ids == [chrome.id, logs.id])
    for row in rows where !row.canClean { selection.toggle(row) }
    precondition(selection.ids == [chrome.id, logs.id])
    let opened = Set(chrome.files.filter { $0.url == busy }.map(\.id))
    let plan = CleanupPlan(rows: selection.items(in: rows), opened: opened)
    precondition(plan.count == 5 && plan.skipped == 1)
    precondition(plan.requiresAcknowledgement && plan.warnings.map(\.id) == [logs.id])
    let rejected = plan.execute(stagingParent: support, opened: []) { _ in preconditionFailure() }
    precondition(rejected.moved == 0 && present(cache) && present(log))
    precondition(!present(trash) && present(cache) && present(log)) // Preview, then cancel.
    let new = try seed(base + "3333333333333333_0")
    try Data([1, 2, 3]).write(to: changed)
    try fm.moveItem(at: replaced, to: root.appending(path: "saved"))
    try fm.createSymbolicLink(at: replaced, withDestinationURL: kept[4])
    let updated = CleanupPlan(rows: selection.items(in: rows), opened: opened)
    precondition(updated.count == 3 && updated.skipped == 3)
    let nowOpen = Set(chrome.files.filter { $0.url == becomesBusy }.map(\.id))
    let result = plan.execute(stagingParent: support, opened: nowOpen, riskAccepted: true) { batch in
        try fm.moveItem(at: batch, to: trash)
    }
    precondition(result.moved == 2 && result.skipped == 4 && result.failed == 0)
    precondition(!present(cache) && !present(log) && present(py))
    precondition(kept.allSatisfy(present) && [changed, busy, new, becomesBusy, replaced].allSatisfy(present))
    let saved = try fm.subpathsOfDirectory(atPath: trash.path)
    precondition(saved.contains { $0.hasSuffix(base + cache.lastPathComponent) })
    precondition(saved.contains { $0.hasSuffix("example/old.log") })

    let rollback = CleanupPlan(rows: [python], opened: []).execute(stagingParent: support, opened: []) { _ in
        throw CocoaError(.fileWriteNoPermission)
    }
    precondition(rollback.moved == 0 && rollback.failed == 1 && present(py))
    let afterRollback = scan().first { $0.id == python.id }!
    let parentPlan = CleanupPlan(rows: [afterRollback], opened: [])
    precondition(parentPlan.count == 1)
    let first = py.deletingLastPathComponent()
    let other = root.appending(path: "saved-parent")
    try fm.moveItem(at: first, to: other)
    try fm.createSymbolicLink(at: first, withDestinationURL: other)
    let stopped = parentPlan.execute(stagingParent: support, opened: []) { _ in
        preconditionFailure("A replaced parent must never be processed")
    }
    precondition(stopped.moved == 0 && stopped.skipped == 1 && present(py))
    let collision = CleanupPlan(rows: [chrome], opened: [busy, becomesBusy].reduce(into: Set<FileID>()) { ids, path in
        ids.insert(chrome.files.first { $0.url == path }!.id)
    })
    precondition(collision.count == 0)
    let onlyOne = CleanupPlan(rows: [logs], opened: [])
    precondition(onlyOne.count == 0)
    let newLog = try seed("Library/Logs/example/log2.log")
    let retry = CleanupPlan(rows: scan().filter { $0.id == logs.id }, opened: [])
    let conflict = retry.execute(stagingParent: support, opened: [], riskAccepted: true) { _ in
        try Data([1]).write(to: newLog)
        throw CocoaError(.fileWriteNoPermission)
    }
    let regenerated = try Data(contentsOf: newLog)
    precondition(regenerated == Data([1]) && conflict.failed == 1 && conflict.recovery != nil)
    let heldFile = conflict.recovery!.appending(path: String(newLog.path.dropFirst()))
    let previous = try Data(contentsOf: heldFile)
    precondition(previous == Data(repeating: 42, count: 8192))
    precondition(scan().contains { $0.name == "未完成的清理暂存" && !$0.canClean })
    let never = CleanupPlan(rows: [], opened: []).execute(stagingParent: support, opened: []) { _ in
        preconditionFailure("Empty plan")
    }
    precondition(never.moved == 0 && never.failed == 0)
    precondition(selection.items(in: [logs]).map(\.id) == [logs.id] && selection.ids.count == 2)
    selection.clear()
    precondition(selection.items(in: rows).isEmpty)
    selection.recommended(rows)
    precondition(selection.ids == [chrome.id, python.id])
    let digest = String(repeating: "3", count: 64)
    let more = try [
        seed("Library/Caches/go-build/33/" + digest + "-d"),
        seed("Library/Caches/JetBrains/IDE/index/test.db"),
        seed(".npm/_cacache/content-v2/sha512/00/01/abcd"),
        seed(".npm/_cacache/index-v5/00/01/abcd"),
        seed("Library/Caches/pnpm/v11/metadata/example.json"),
        seed("Library/Caches/pip/http-v2/a/b/c/d/e/" + String(digest.prefix(56)) + ".body")
    ]
    let manual = try [
        seed("Library/Caches/Homebrew/downloads/" + digest + "--abc.bottle.tar.gz"),
        seed("Library/Developer/Xcode/DerivedData/App/Index.noindex/test.index"),
        seed("Library/Developer/Xcode/DerivedData/App/Build/Intermediates.noindex/abc.o")
    ]
    let denied = try [
        seed("Library/Caches/JetBrains/IDE/index/LOCK"),
        seed("Library/Caches/JetBrains/IDE/caches/active.lock"),
        seed("Library/Developer/Xcode/DerivedData/App/Build/Products/keep.app/data"),
        seed("Library/Caches/go-build/33/notes.txt"),
        seed("Library/Caches/Homebrew/downloads/unfinished.incomplete"),
        seed("Library/Caches/pnpm/v11/metadata/notcache.pdf"),
        seed("Library/Caches/Microsoft Edge/Default/Cache/Cache_Data/index")
    ]
    let extended = scan()
    let recommended = Set(extended.filter { $0.grade == .clean }.flatMap { $0.files.map(\.url) })
    let optional = Set(extended.filter { $0.grade == .review }.flatMap { $0.files.map(\.url) })
    precondition(recommended.isSuperset(of: more) && optional.isSuperset(of: manual))
    precondition(recommended.isDisjoint(with: manual + denied) && optional.isDisjoint(with: more + denied))
    precondition(extended.filter { $0.grade == .clean }.allSatisfy(\.canClean))
    print("Passed: selection, preview, cancellation, protection, confirmation scope, changed files, busy files, symlinks and rollback")
}
