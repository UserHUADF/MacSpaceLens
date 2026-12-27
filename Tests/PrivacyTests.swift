import Foundation

func testScanPrivacy(in home: URL) throws {
    let fm = FileManager.default
    @discardableResult func seed(_ path: String) throws -> URL {
        let url = home.appending(path: path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2048).write(to: url)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -12 * 86400)], ofItemAtPath: url.path)
        return url
    }

    let local = try seed("Downloads/wanted.log")
    let log = try seed("Library/Logs/wanted.log")
    let packaged = try seed("Applications/Local.app/Contents/Resources/icon.png")
    let forbidden = [
        "Pictures/hidden.dmg", "图库/Private.PhotosLibrary/Library/hidden.sqlite",
        "Private.aplibrary/hidden.pkg", "照片/hidden.txt", "Downloads/portrait.HeIc",
        "Downloads/negative.CR3", "Downloads/thumbnail.JPG", "Downloads/secret.PNG",
        "Library/Photos/private.db", "Library/Containers/com.apple.Photos/Data/private.db",
        "Library/Mobile Documents/com~apple~CloudDocs/Downloaded.app/Contents/Info.plist",
        "Library/CloudStorage/local/hidden.txt", "Library/Application Support/CloudDocs/private.db",
        "Library/Logs/iCloud Drive/hidden.log", "Library/Logs/Photos/hidden.log",
        "Library/Logs/private.photolibrary/hidden.log", "Library/Logs/com.apple.cloudd/hidden.log",
        "Library/Logs/com.apple.photolibraryd/hidden.log", "Library/Logs/Pictures/hidden.log",
        "iCloud云盘/hidden.pkg", "Downloads/.file.PDF.iCloud", "Library/CloudKit/private.db",
        "DCIM/100Camera/index", "Library/Application Support/FileProvider/hidden",
        "Library/Preferences/com.apple.bird.plist", "Library/Caches/com.apple.CloudKit.SomeAgent/hidden"
    ]
    for name in forbidden { try seed(name) }
    try fm.createSymbolicLink(at: home.appending(path: "Desktop"), withDestinationURL: home.appending(path: "Library/Mobile Documents"))
    let store = try CatalogIndex()
    let progress = try store.scan(roots: [home.path]) { _ in }
    let listed = try store.page(CatalogQuery())
    precondition(Set(listed.map(\.path)) == [local.path, log.path, home.path + "/Applications/Local.app"],
                 "Private items reached the index")
    precondition(progress.skipped == 0 && !listed.contains { $0.partial })
    let rows = Scanner.scan(home: home, temp: home.appending(path: "temp"), systemRoot: home) { _ in }
    precondition(rows.flatMap(\.files).map(\.url.path) == [log.path])
    let rules = RemovalPolicy(home: home.path)
    for name in forbidden + [String(packaged.path.dropFirst(home.path.count + 1))] {
        let path = home.path + "/" + name
        var info = stat()
        precondition(lstat(path, &info) == 0)
        let entry = CatalogEntry(path: path, kind: .file, bytes: 0, modified: 0, partial: false, stamp: DiskStamp(info))
        precondition(rules.blocked(entry) != nil)
        DiskWalker.walk(roots: [path], cancelled: { false }, visit: { _, _, _, _ in
            preconditionFailure("Explicit root bypassed privacy exclusion")
        }, issue: { _ in preconditionFailure("A protected path must not be reported") })
    }
    print("Passed: photo libraries, personal images, iCloud paths and placeholders excluded before indexing and cleanup")
}
