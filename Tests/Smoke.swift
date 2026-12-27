import Foundation

@main struct Smoke {
    static func main() async throws {
        let fm = FileManager.default
        let fixture = URL(filePath: "/private/tmp").appending(path: UUID().uuidString)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: fixture) }
        func seed(_ path: String) throws -> URL {
            let dir = fixture.appending(path: path)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appending(path: "sample")
            try Data(repeating: 73, count: 8192).write(to: file)
            return file
        }
        let chrome = try seed("Library/Caches/Google/Chrome/Default/Cache")
        try fm.linkItem(at: chrome, to: chrome.deletingLastPathComponent().appending(path: "copy"))
        let web = chrome.deletingLastPathComponent().appending(path: "Cache_Data")
        try fm.createDirectory(at: web, withIntermediateDirectories: true)
        let normal = web.appending(path: "1234567890123456_0")
        try Data(repeating: 1, count: 2048).write(to: normal)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: normal.path)
        let session = try seed(".codex/sessions")
        _ = try seed("Library/Developer/Xcode/iOS DeviceSupport")
        _ = try seed("Library/Developer/CoreSimulator/Devices")
        _ = try seed("Library/Developer/Xcode/Archives")
        _ = try seed("Library/Caches/JetBrains/IDE/LocalHistory")
        _ = try seed("Library/Application Support/Claude-3p/vm_bundles")
        _ = try seed("temp/project/target/debug/.fingerprint")
        _ = try seed("temp/unknown/target")
        _ = try seed("System/Volumes/Data/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime")
        try fm.createSymbolicLink(at: fixture.appending(path: "Library/Caches/go-build"),
                                  withDestinationURL: session.deletingLastPathComponent())
        func scan() -> [Finding] {
            Scanner.scan(home: fixture, temp: fixture.appending(path: "temp"), systemRoot: fixture) { _ in }
        }
        let rows = scan()
        let other = scan()
        let safe = rows.filter { $0.grade == .clean }
        var s = stat()
        precondition(lstat(chrome.path, &s) == 0)
        precondition(safe.count == 1 && safe[0].name.contains("Chrome"))
        var regular = stat(), directory = stat()
        precondition(lstat(normal.path, &regular) == 0 && lstat(web.path, &directory) == 0)
        precondition(safe[0].bytes == Int64(s.st_blocks + regular.st_blocks + directory.st_blocks) * 512)
        precondition(safe[0].eligibleBytes == Int64(regular.st_blocks) * 512)
        precondition(rows.count == Set(rows.map(\.id)).count)
        precondition(rows.filter { $0.grade == .keep }.count == 3)
        precondition(rows.filter { $0.grade == .review }.count == 4)
        precondition(rows.allSatisfy { !$0.reason.isEmpty && !$0.action.isEmpty && !$0.paths.isEmpty })
        precondition(rows.first { $0.name.contains("Rust") }?.paths.count == 1)
        precondition(rows.map(\.bytes) == other.map(\.bytes))
        try checkCleanup(in: fixture.appending(path: "cleanup"))
        try testIndividualCleanup(in: fixture.appending(path: "individual"))
        let content = try Data(contentsOf: session)
        precondition(content == Data(repeating: 73, count: 8192))
        try testRemovals(in: fixture.appending(path: "removal"))
        try testUninstall(in: fixture.appending(path: "uninstall"))
        try testDiskWalker()
        try testFileKind()
        try testScanPrivacy(in: fixture.appending(path: "privacy"))
        try testOrphanedResidues(in: fixture.appending(path: "orphans"))
        try await testCatalog(in: fixture.appending(path: "catalog"))
        print("Passed: allocated blocks, hard links, symlinks, protected data, temp markers, repeat scans")
    }
}
