import Foundation

func testRemovals(in home: URL) throws {
    let fm = FileManager.default
    let rules = RemovalPolicy(home: home.path)
    let staging = home.appending(path: "Library/Application Support")
    let fakeTrash = home.appending(path: "TrashFixture")
    let downloads = home.appending(path: "Downloads")
    for url in [staging, fakeTrash, downloads] {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }
    @discardableResult func seed(_ relative: String, _ text: String = "sample") throws -> URL {
        let file = home.appending(path: relative)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }
    func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
    func scan(_ root: URL) throws -> [CatalogEntry] {
        let db = try CatalogIndex()
        _ = try db.scan(roots: [root.path]) { _ in }
        return try db.page(CatalogQuery())
    }
    func simulateTrash(_ url: URL) throws {
        try fm.moveItem(at: url, to: fakeTrash.appending(path: url.lastPathComponent))
    }
    let doc = try seed("Downloads/报告 100%.pdf")
    let dmg = try seed("Downloads/工具.DMG")
    let pkg = try seed("Downloads/Driver.mpkg/data.pkg")
    let unchanged = try seed("Downloads/保留.txt")
    let items = try scan(downloads)
    func find(_ name: String) -> CatalogEntry { items.first { $0.name == name }! }
    let a = find("报告 100%.pdf"), b = find("工具.DMG"), c = find("Driver.mpkg")
    precondition(rules.blocked(find("data.pkg")) != nil)
    let ready = RemovalPlan.files([a, b, c, b, find("data.pkg")], policy: rules, opened: [])
    precondition(ready.items.count == 3 && ready.issues.count == 1)
    precondition(exists(doc) && exists(dmg) && exists(pkg))
    let canceled = ready.execute(included: [], opened: [], running: false) { _ in preconditionFailure() }
    precondition(canceled.moved.isEmpty && exists(doc))
    let result = ready.execute(included: [b.path, c.path, unchanged.path], opened: [], running: false, trash: simulateTrash)
    precondition(result.moved.count == 2 && !exists(dmg) && !exists(pkg) && exists(doc) && exists(unchanged))
    let plan = RemovalPlan.files([a], policy: rules, opened: [])
    let busy = plan.execute(included: [a.path], opened: [a.stamp.id], running: false) { _ in preconditionFailure() }
    precondition(busy.moved.isEmpty && !busy.issues.isEmpty && exists(doc))
    let failed = plan.execute(included: [a.path], opened: [], running: false) { _ in throw CocoaError(.fileWriteUnknown) }
    precondition(failed.moved.isEmpty && failed.recovery == nil && exists(doc))
    let fresh = try scan(downloads).first { $0.path == doc.path }!
    let replaced = RemovalPlan.files([fresh], policy: rules, opened: [])
    try fm.moveItem(at: doc, to: downloads.appending(path: "old"))
    try Data("sample".utf8).write(to: doc)
    let skipped = replaced.execute(included: [fresh.path], opened: [], running: false) { _ in preconditionFailure() }
    precondition(skipped.moved.isEmpty && exists(doc))
    precondition(RemovalPlan.files([fresh], policy: rules, opened: []).items.isEmpty)
    print("Passed: empty confirmation, mixed selection, directory installers, busy items, stale paths, rollback")
}

func testUninstall(in home: URL) throws {
    let fm = FileManager.default
    let policy = RemovalPolicy(home: home.path)
    let id = "org.example.Draw"
    let apps = home.appending(path: "Applications")
    let program = apps.appending(path: "Draw.app")
    let library = home.appending(path: "Library")
    func file(_ url: URL, value: String = "original") throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: url)
    }
    func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
    func install(_ url: URL, identifier: String) throws {
        let plist = ["CFBundleName": "Draw", "CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL"]
        let contents = url.appending(path: "Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        try file(contents.appending(path: "MacOS/Draw"))
    }
    func indexed() throws -> (CatalogIndex, CatalogEntry) {
        let store = try CatalogIndex()
        _ = try store.scan(roots: [apps.path]) { _ in }
        let page = try store.page(CatalogQuery(kind: .app))
        return (store, page.first { $0.path == program.path }!)
    }
    func preview(_ app: CatalogEntry, opened: Set<FileID> = [], running: Bool = false, unique: Bool = true) -> RemovalPlan {
        RemovalPlan.uninstall(app, policy: policy, opened: opened, running: running, unique: unique)
    }
    let doc = library.appending(path: "Application Support/\(id)/local-notebook")
    let safe = library.appending(path: "Caches/\(id)/data")
    let logs = library.appending(path: "Logs/\(id)/report")
    let settings = library.appending(path: "Preferences/\(id).plist")
    let similar = library.appending(path: "Caches/\(id).pro/saved")
    let shared = library.appending(path: "Group Containers/\(id)/personal")
    let byName = library.appending(path: "Application Support/Draw/notes")
    let container = library.appending(path: "Containers/\(id)/Data/Documents/record")
    let embedded = program.appending(path: "Contents/Helpers/Draw Helper.app")
    for url in [doc, safe, logs, settings, similar, shared, byName, container] { try file(url) }
    try install(program, identifier: id)
    try install(embedded, identifier: "org.example.Draw.Helper")
    try fm.createSymbolicLink(at: program.appending(path: "Contents/alias"), withDestinationURL: shared)
    let link = library.appending(path: "WebKit/\(id)")
    try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: link, withDestinationURL: shared.deletingLastPathComponent())
    let (db, app) = try indexed()
    precondition(db.uniqueApplication(id) && !db.uniqueApplication("org.example.Nothing"))
    let nested = try db.page(CatalogQuery(kind: .app)).first { $0.path == embedded.path }!
    precondition(preview(nested).items.isEmpty)
    precondition(RemovalPlan.files([app], policy: policy, opened: []).items.isEmpty)
    precondition(preview(app, running: true).items.isEmpty && preview(app, unique: false).items.count == 1)
    let exe = try db.page(CatalogQuery(text: "MacOS/Draw")).first!
    precondition(preview(app, opened: [exe.stamp.id]).items.isEmpty)
    let plan = preview(app)
    precondition(plan.items.map(\.role) == [.program, .cache, .logs, .preferences, .support])
    precondition(!plan.issues.isEmpty && plan.issues.allSatisfy { $0.path == link.path })
    let all = Set(plan.items.map(\.path))
    let onlyCache = plan.execute(included: [safe.deletingLastPathComponent().path], opened: [], running: false) { _ in preconditionFailure() }
    precondition(onlyCache.moved.isEmpty && exists(safe))
    let noConsent = plan.execute(included: all, opened: [], running: false) { _ in preconditionFailure() }
    precondition(noConsent.moved.isEmpty && exists(program) && exists(doc))
    let busy = plan.execute(included: all, opened: [], running: true, riskAccepted: true) { _ in preconditionFailure() }
    precondition(busy.moved.isEmpty && exists(program) && exists(doc))
    let newFile = program.appending(path: "Contents/Helpers/new data")
    try file(newFile)
    let stale = plan.execute(included: all, opened: [], running: false, riskAccepted: true) { _ in preconditionFailure() }
    precondition(stale.moved.isEmpty && exists(safe) && exists(settings) && exists(newFile))
    let updated = try indexed().1
    let failure = preview(updated).execute(included: all, opened: [], running: false, riskAccepted: true) { _ in throw CocoaError(.fileWriteUnknown) }
    precondition(failure.moved.isEmpty && failure.recovery == nil && [program, safe, logs, settings, doc].allSatisfy(exists))
    let next = try indexed().1
    let confirmed = preview(next)
    let paths = Set(confirmed.items.filter { !$0.role.optionalData || $0.role == .preferences }.map(\.path))
    let afterPreview = library.appending(path: "HTTPStorages/\(id)/new")
    try file(afterPreview)
    let trash = home.appending(path: "Simulated Trash")
    let report = confirmed.execute(included: paths, opened: [], running: false, riskAccepted: true) { try fm.moveItem(at: $0, to: trash) }
    precondition(report.moved.count == 4 && !exists(program) && !exists(safe) && !exists(logs) && !exists(settings))
    precondition([doc, similar, shared, byName, container, afterPreview].allSatisfy(exists))
    precondition(exists(trash.appending(path: String(program.path.dropFirst()))))
    try install(program, identifier: id)
    try file(safe)
    let appOnly = preview(try indexed().1)
    let bodyOnly = appOnly.execute(included: [program.path], opened: [], running: false) { batch in
        try fm.moveItem(at: batch, to: home.appending(path: "Application Only"))
    }
    precondition(bodyOnly.moved == [program.path] && !exists(program) && exists(safe) && exists(doc))
    try install(program, identifier: "io.github.userhuadf.MacSpaceLens")
    let selfApp = try indexed().1
    precondition(preview(selfApp).items.isEmpty)
    try install(program, identifier: "../../unsafe")
    let invalid = try indexed().1
    precondition(preview(invalid).items.count == 1)
    try install(program, identifier: id)
    try install(apps.appending(path: "Another.app"), identifier: id.uppercased())
    let duplicates = try indexed()
    precondition(!duplicates.0.uniqueApplication(id))
    let justApp = preview(duplicates.1, unique: false)
    precondition(justApp.items.count == 1 && justApp.note != nil)
    let blocked = justApp.execute(included: [program.path], opened: [], running: false) { _ in
        try install(program, identifier: "org.example.Replacement")
        throw CocoaError(.fileWriteUnknown)
    }
    precondition(blocked.moved.isEmpty && blocked.recovery != nil)
    precondition(AppMetadata(path: program.path).identifier == "org.example.Replacement")
    precondition(exists(blocked.recovery!.appending(path: String(program.path.dropFirst()))))
    print("Passed: app identity, internal apps, exact remnants, shared data, changed trees, busy apps and restore collisions")
}
