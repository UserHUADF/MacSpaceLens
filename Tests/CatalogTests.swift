import Foundation

@MainActor
func testCatalog(in folder: URL) async throws {
    let fm = FileManager.default
    let docs = folder.appending(path: "文稿")
    let similar = folder.appending(path: "文稿2")
    let app = folder.appending(path: ".hidden/Sketch.app/Contents")
    let package = folder.appending(path: "Nested/Tool.MPKG")
    for url in [docs, similar, app, package] {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }
    let plist = ["CFBundleDisplayName": "画图工具", "CFBundleShortVersionString": "3.2", "CFBundleIdentifier": "test.local.editor"]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: app.appending(path: "Info.plist"))
    let strange = "50%_100\\'a.dmg"
    try Data(repeating: 8, count: 130_000).write(to: similar.appending(path: strange))
    for i in 0..<207 {
        let url = docs.appending(path: String(format: "notes_%03d.TXT", i))
        try Data([42]).write(to: url)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1600000000 + i))],
                             ofItemAtPath: url.path)
    }
    try fm.createSymbolicLink(at: docs.appending(path: "ignore.pkg"), withDestinationURL: package)
    let store = try CatalogIndex()
    let status = try store.scan(roots: [folder.path, folder.path + "/missing"]) { _ in }
    precondition(status.total == 211 && status.installers == 2 && status.applications == 1)
    precondition(status.skipped == 1 && status.examples == [folder.path + "/missing"])
    let all = try store.page(CatalogQuery())
    precondition(all.first?.name == strange && all.count == 101)
    let apps = try store.page(CatalogQuery(kind: .app, text: "画图"))
    precondition(apps.count == 1 && apps.first?.version == "3.2" && apps.first?.name == "画图工具")
    for term in ["TEST.local", "sketch", "hidden/Sketch.APp"] {
        let byMetadata = try store.page(CatalogQuery(kind: .app, text: term))
        precondition(byMetadata == apps)
    }
    let special = try store.page(CatalogQuery(text: "%_100\\'a"))
    precondition(special.count == 1 && special[0].name == strange)
    let noWildcard = try store.page(CatalogQuery(text: "notes_%"))
    precondition(noWildcard.isEmpty)
    let packages = try store.page(CatalogQuery(kind: .installer, text: "nested"))
    precondition(packages.count == 1 && packages[0].name == "Tool.MPKG")
    let nested = try store.page(CatalogQuery(text: "Sketch.app/Contents/Info"))
    precondition(nested.count == 1 && nested[0].kind == .file)
    let withoutInternals = try store.page(CatalogQuery(text: "Sketch.app/Contents/Info", hideEmbedded: true))
    precondition(withoutInternals.isEmpty)
    let installed = try store.page(CatalogQuery(kind: .app, hideEmbedded: true))
    precondition(installed == apps)
    let recent = try store.page(CatalogQuery(folder: docs.path, sort: .recent))
    precondition(recent[0].name == "notes_206.TXT")
    var matches = [CatalogEntry]()
    for page in 0...2 {
        let q = CatalogQuery(text: ".tXt", folder: docs.path, sort: .name, page: page)
        matches += try store.page(q).prefix(CatalogQuery.pageSize)
    }
    precondition(matches.count == 207 && Set(matches.map(\.path)).count == 207)
    precondition(matches.first?.name == "notes_000.TXT" && matches.last?.name == "notes_206.TXT")
    let relocated = try store.page(CatalogQuery(folder: docs.path + "/", page: 2))
    precondition(relocated.count == 7 && relocated.allSatisfy { $0.path.hasPrefix(docs.path + "/") })

    let model = CatalogModel()
    await model.updateIndex(after: RemovalReport(moved: ["/mock/residue"]), external: true)
    precondition(model.phase == .idle && !model.running && !model.outdated && model.report == nil)
    func until(_ ready: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(10)
        while !ready() {
            precondition(ContinuousClock.now < limit, "Timed out waiting for catalog")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    model.start(roots: [folder.path])
    model.stop()
    try await until { !model.running && !model.searching }
    precondition(model.phase == .stopped)
    model.start(roots: [folder.path])
    try await until { !model.running && !model.searching }
    precondition(model.phase == .finished && model.progress.total == 211)
    precondition(model.entries.count == 100 && model.hasNext)
    let policy = RemovalPolicy(home: folder.path)
    model.mark(apps[0], checked: true, policy: policy)
    precondition(model.marked.isEmpty)
    model.mark(matches[0], checked: true, policy: policy)
    model.show(CatalogQuery(text: "notes", page: 2))
    try await until { !model.searching }
    precondition(model.entries.count == 7)
    model.mark(model.entries[0], checked: true, policy: policy)
    precondition(model.marked.count == 2)
    model.show(CatalogQuery(text: "temporary query"))
    model.show(CatalogQuery(kind: .installer, text: "mpkg"))
    try await until { !model.searching }
    precondition(model.entries == packages && !model.hasNext)
    model.mark(packages[0], checked: true, policy: policy)
    model.mark(packages[0], checked: true, policy: policy)
    precondition(model.marked.count == 3)
    model.mark(matches[0], checked: false, policy: policy)
    precondition(model.marked.count == 2)
    model.show(CatalogQuery(text: "no such file"))
    try await until { !model.searching }
    precondition(model.entries.isEmpty && !model.searchFailed)
    precondition(model.marked.count == 2)
    await model.refreshAfterRemoval(RemovalReport(moved: ["/mock/application.app"]), uninstall: true)
    try await until { !model.running && !model.searching }
    precondition(model.marked.count == 2 && model.progress.total == 211)
    await model.refreshAfterRemoval(RemovalReport(moved: [packages[0].path]), uninstall: false)
    try await until { !model.running && !model.searching }
    precondition(model.marked.isEmpty && model.progress.total == 210 && model.progress.installers == 1)
    model.show(CatalogQuery(kind: .installer))
    try await until { !model.searching }
    precondition(model.entries.map(\.name) == [strange])
    try fm.createDirectory(at: app.appending(path: "LoginItems/Helper.app"), withIntermediateDirectories: true)
    model.show(CatalogQuery(kind: .app))
    model.start(roots: [folder.path])
    try await until { !model.running && !model.searching }
    precondition(model.entries.count == 2 && model.progress.applications == 2)
    model.show(CatalogQuery(kind: .app, hideEmbedded: true))
    try await until { !model.searching }
    precondition(model.entries.count == 1 && model.entries.first?.identifier == "test.local.editor")
    model.mark(matches[0], checked: true, policy: policy)
    await model.updateIndex(after: RemovalReport(moved: [matches[0].path]), external: true)
    try await until { !model.searching }
    precondition(model.marked.isEmpty && model.progress.total == 211 && model.entries.count == 1)
    let path = apps[0].path
    await model.refreshAfterRemoval(RemovalReport(moved: [path], directories: [path]), uninstall: true)
    try await until { !model.running && !model.searching }
    precondition(model.entries.isEmpty && model.progress.applications == 0 && model.progress.total == 208)
    precondition(fm.fileExists(atPath: path))
    let old = try store.discard([docs.path], directories: [docs.path])
    precondition(old.total == 4 && old.installers == 2 && old.applications == 1)
    let remaining = try store.page(CatalogQuery())
    precondition(remaining.contains { $0.name == strange } && remaining.allSatisfy { !$0.path.hasPrefix(docs.path + "/") })
    print("Passed: cross-page picks, repeated index updates and handling nested paths")
    print("Passed: bundle metadata, literal path search, filters, sorting, paging, cancellation and refreshed results")
}
