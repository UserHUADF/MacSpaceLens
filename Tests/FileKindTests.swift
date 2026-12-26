import Foundation

func testFileKind() throws {
    for path in ["空 格/工具．1.ApP", "App.app/", ".工具.APP"] {
        precondition(FileKind.classify(path: path, isDirectory: true) == .app)
    }
    for path in ["test.app", "文件.zip", "test.dmg.zip", "sample.pkg.part", ".dmg", "x.pkg/file", "LICENSE"] {
        precondition(FileKind.classify(path: path, isDirectory: false) == .file)
    }
    for path in ["文件夹", "A.dmg", "A.iso", "B.xip", "C.zip", "path/.app", "foo.app/Contents"] {
        precondition(FileKind.classify(path: path, isDirectory: true) == nil)
    }
    for path in ["Setup.Pkg", "安装.MPKG"] {
        precondition(FileKind.classify(path: path, isDirectory: false) == .installer)
        precondition(FileKind.classify(path: path, isDirectory: true) == .installer)
    }
    for path in ["OS.ISO", "安装.dMg", "Tools.xip"] {
        precondition(FileKind.classify(path: path, isDirectory: false) == .installer)
        precondition(!FileKind.installer.label(path: path).contains("安装包"))
    }

    let fm = FileManager.default
    guard let temp = realpath(fm.temporaryDirectory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
    defer { free(temp) }
    let root = URL(filePath: String(cString: temp)).appending(path: UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let app = root.appending(path: "Editor.app")
    let contents = app.appending(path: "Contents")
    let language = contents.appending(path: "Resources/zh-Hans.lproj")
    try fm.createDirectory(at: language, withIntermediateDirectories: true)
    let plist = contents.appending(path: "Info.plist")
    let info = ["CFBundleName": "Editor", "CFBundleDisplayName": "Text Editor",
                "CFBundleShortVersionString": "2.4", "CFBundleVersion": "53",
                "CFBundleIdentifier": "org.example.editor"]
    try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: plist)
    let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
    let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
    let metadata = AppMetadata(path: app.path)
    precondition(getiopolicy_np(policy, IOPOL_SCOPE_THREAD) == previous)
    precondition(metadata.name == "Text Editor" && metadata.version == "2.4")
    precondition(metadata.identifier == "org.example.editor")
    let localized = language.appending(path: "InfoPlist.strings")
    try #""CFBundleDisplayName" = "文本编辑器";"#.write(to: localized, atomically: false, encoding: .utf16)
    precondition(AppMetadata(path: app.path).name == "文本编辑器")

    let fallback = ["CFBundleName": "Editor", "CFBundleVersion": "53"]
    let basic = root.appending(path: "Basic.app")
    try fm.createDirectory(at: basic.appending(path: "Contents"), withIntermediateDirectories: true)
    let basicInfo = basic.appending(path: "Contents/Info.plist")
    try PropertyListSerialization.data(fromPropertyList: fallback, format: .xml, options: 0).write(to: basicInfo)
    let second = AppMetadata(path: basic.path)
    precondition(second.name == "Editor" && second.version == "53" && second.identifier == nil)
    let huge = ["CFBundleName": String(repeating: "A", count: 2 * 1024 * 1024)]
    try PropertyListSerialization.data(fromPropertyList: huge, format: .binary, options: 0).write(to: basicInfo)
    precondition(AppMetadata(path: basic.path).name == nil)
    try Data("invalid".utf8).write(to: basicInfo)
    precondition(AppMetadata(path: basic.path).name == nil)

    let linked = root.appending(path: "Linked.app")
    try fm.createDirectory(at: linked, withIntermediateDirectories: false)
    try fm.createSymbolicLink(at: linked.appending(path: "Contents"), withDestinationURL: contents)
    precondition(AppMetadata(path: linked.path).identifier == nil)
    try fm.linkItem(at: plist, to: root.appending(path: "other.plist"))
    precondition(AppMetadata(path: app.path).identifier == nil)
    print("Passed: file types, system metadata, localized names, size limits and invalid bundles")
}
