import Foundation

func testOrphanedResidues(in home: URL) throws {
    let fm = FileManager.default
    let apps = home.appending(path: "Applications")
    let library = home.appending(path: "Library")
    let policy = RemovalPolicy(home: home.path)
    let old = "org.example.Retired"
    let other = "net.example.Toolbox"
    var active = ["co.example.Active"]
    let scanner = ResidueScanner(policy: policy, appRoots: [apps.path], running: { active },
                                 registered: { $0.lowercased() == "us.example.portable" })
    func write(_ url: URL, _ data: Data = Data("sample".utf8)) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    func install(_ id: String) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
        try write(apps.appending(path: "Tools/\(id).app/Contents/Info.plist"), data)
    }
    func seed(_ relative: String) throws { try write(library.appending(path: relative)) }
    func exists(_ path: String) -> Bool { fm.fileExists(atPath: path) }
    try install("Org.Example.Alive")
    let cache = library.path + "/Caches/\(old)"
    let logs = library.path + "/Logs/\(old)"
    let prefs = library.path + "/Preferences/\(old).plist"
    let support = library.path + "/Application Support/\(old)"
    let state = library.path + "/Saved Application State/\(old).savedState"
    let second = library.path + "/Caches/\(other)"
    for path in ["Caches/\(old)/nested/cache", "Logs/\(old)/app.log", "Preferences/\(old).plist",
                 "Application Support/\(old)/database", "Saved Application State/\(old).savedState/session",
                 "Caches/\(other)/asset", "Caches/org.example.alive/keep", "Caches/org.example.alive.Plugin/keep",
                 "Logs/org.example.alive.log", "Caches/org.example.Standalone.app/Contents/other",
                 "Logs/co.example.Active/log", "Logs/us.example.Portable/log", "Caches/com.apple.Unused/file",
                 "Caches/io.github.userhuadf.MacSpaceLens/file", "Caches/org.example.Beta.helper/data",
                 "Preferences/group.example.settings.plist", "Preferences/org.example.OnlyPrefs.plist",
                 "Caches/DisplayName/keep", "Caches/org..invalid/data",
                 "CloudStorage/Caches/org.example.Hidden/data", "Mobile Documents/Logs/org.example.Sync/log",
                 "Caches/org.example.ICloudDrive/file", "Caches/org.example.WithPhotos/image.jpg",
                 "Caches/org.example.WithLibrary/holiday.photoslibrary/private",
                 "Caches/org.example.WithCloud/Mobile Documents/secret", "Caches/org.example.WithApp/Helper.app/info",
                 "Application Support/org.example.Unrelated/local", "Containers/\(old)/Data/Documents/untouched",
                 "Group Containers/\(old)/shared", "Cookies/\(old).binarycookies", "Caches/org.example.Linked/a"] {
        try seed(path)
    }
    try fm.linkItem(atPath: library.path + "/Caches/org.example.Linked/a", toPath: home.path + "/hard-link")
    try fm.createSymbolicLink(atPath: library.path + "/Caches/org.example.Shortcut", withDestinationPath: second)
    try fm.createDirectory(atPath: library.path + "/Logs/net.example.LinkInside", withIntermediateDirectories: false)
    try fm.createSymbolicLink(atPath: library.path + "/Logs/net.example.LinkInside/link", withDestinationPath: second)
    let result = try scanner.scan()
    let paths: Set<String> = [cache, logs, prefs, support, state, second]
    precondition(Set(result.entries.map(\.id)) == paths && result.entries.count == paths.count)
    precondition(Set(result.groups.flatMap(\.quickPicks)) == [cache, logs, second])
    precondition(result.groups.count == 2 && result.groups.first?.id == old)
    let selected = result.entries.filter { [cache, logs, second, prefs].contains($0.id) }
    let plan = try RemovalPlan.residues(selected + selected, scanner: scanner, opened: [])
    precondition(plan.isResidue && plan.items.count == 4 && plan.issues.isEmpty)
    precondition(paths.allSatisfy(exists))
    let portable = home.appending(path: "Portable")
    try write(portable.appending(path: "Other.app/Contents/Info.plist"),
              PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": old.uppercased()], format: .binary, options: 0))
    let index = try CatalogIndex()
    _ = try index.scan(roots: [portable.path]) { _ in }
    var withCatalog = scanner
    withCatalog.catalog = index
    let protected = try withCatalog.scan()
    precondition(protected.entries.map(\.id) == [second])
    let rechecked = try RemovalPlan.residues(selected, scanner: withCatalog, opened: [])
    precondition(rechecked.items.map(\.path) == [second])
    let cancelled = plan.execute(included: [], opened: [], running: false) { _ in preconditionFailure() }
    precondition(cancelled.moved.isEmpty && paths.allSatisfy(exists))
    let noConsent = plan.execute(included: [cache, prefs], opened: [], running: false) { _ in preconditionFailure() }
    precondition(noConsent.moved.isEmpty && noConsent.issues.count == 2 && paths.allSatisfy(exists))
    let oldStamp = result.entries.first { $0.id == prefs }!.item.stamp
    let busy = try RemovalPlan.residues(selected, scanner: scanner, opened: [oldStamp.id])
    precondition(busy.items.count == 3 && busy.issues.map(\.path) == [prefs])
    active.append(old.uppercased())
    let guarded = try RemovalPlan.residues(selected, scanner: scanner, opened: [])
    precondition(guarded.items.map(\.path) == [second] && guarded.issues.count == 3)
    active.removeLast()
    try install(other.uppercased())
    try seed("Caches/\(old)/nested/added-after-preview")
    let trash = home.appending(path: "Mock Trash")
    let report = plan.execute(included: [cache, logs, second, support], opened: [], running: false, riskAccepted: true) {
        try fm.moveItem(at: $0, to: trash)
    }
    precondition(report.moved == [logs] && Set(report.issues.map(\.path)) == [second, cache])
    precondition(exists(trash.path + logs + "/app.log") && !exists(logs))
    precondition(paths.subtracting([logs]).allSatisfy(exists))
    let changed = try RemovalPlan.residues(selected, scanner: scanner, opened: [])
    precondition(changed.items.map(\.path) == [prefs])
    let failed = changed.execute(included: [prefs], opened: [], running: false, riskAccepted: true) { _ in throw CocoaError(.fileWriteUnknown) }
    precondition(failed.moved.isEmpty && failed.recovery == nil && exists(prefs))
    try install(old)
    let after = try scanner.scan()
    precondition(after.entries.isEmpty)
    try seed("Logs/io.third.Tool.log")
    try seed("Caches/io.third.Tool/active")
    try seed("Logs/io.sample.Drawing/history")
    let files = try scanner.scan()
    precondition(files.entries.count == 3 && files.groups.count == 2)
    let batch = try RemovalPlan.residues(files.entries, scanner: scanner, opened: [])
    let confirm = batch.execute(included: Set(files.entries.map(\.id)), opened: [], running: false, riskAccepted: true) { folder in
        try fm.moveItem(at: folder, to: home.appending(path: "Batch Trash"))
    }
    precondition(confirm.issues.isEmpty && confirm.moved.count == 3)
    precondition(confirm.moved.allSatisfy { !exists($0) && exists(home.path + "/Batch Trash" + $0) })
    precondition(paths.subtracting([logs]).allSatisfy(exists))
    print("Passed: orphan IDs, active/installed/registered apps, privacy, links, duplicate and hidden selections, reinstallation and rollback")
}
