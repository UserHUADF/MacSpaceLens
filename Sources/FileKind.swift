import Foundation
import Darwin

enum FileKind: Int {
    case file = 0, app = 1, installer = 2

    // Inspect just the suffix, keeping the scan independent of the full path length.
    private static func suffix(_ path: String) -> String {
        var tail = path.utf8.suffix(7) // One basename byte, dot, up to four letters, optional slash.
        if tail.last == UInt8(ascii: "/") { tail = tail.dropLast() }
        guard let dot = tail.lastIndex(of: UInt8(ascii: ".")), dot != tail.startIndex,
              tail[tail.index(before: dot)] != UInt8(ascii: "/") else { return "" }
        return String(decoding: tail[tail.index(after: dot)...], as: UTF8.self).lowercased()
    }

    static func classify(path: String, isDirectory: Bool) -> FileKind? {
        switch suffix(path) {
        case "app" where isDirectory: return .app
        case "pkg", "mpkg": return .installer
        case "dmg", "iso", "xip": return isDirectory ? nil : .installer
        default: return isDirectory ? nil : .file
        }
    }

    func label(path: String) -> String {
        switch self {
        case .file: return "文件"
        case .app: return "应用程序"
        case .installer:
            let ext = Self.suffix(path).uppercased()
            switch ext {
            case "DMG", "ISO": return ext + " 磁盘映像"
            case "XIP": return "XIP 归档"
            default: return ext + " 安装包"
            }
        }
    }

    func symbol(path: String) -> String {
        switch self {
        case .file:
            switch (path as NSString).pathExtension.lowercased() {
            case "mp4", "m4v", "mov", "avi", "mkv", "webm": return "film"
            case "jpg", "jpeg", "png", "heic", "gif", "tiff", "webp": return "photo"
            case "mp3", "aac", "wav", "flac", "m4a": return "waveform"
            case "zip", "7z", "rar", "tar", "gz", "bz2", "xz": return "doc.zipper"
            case "xlsx", "numbers", "csv": return "tablecells"
            case "pptx", "key": return "rectangle.on.rectangle"
            case "pdf", "doc", "docx", "pages", "txt", "md": return "doc.text"
            default: return "doc"
            }
        case .app: return "square.grid.2x2.fill"
        case .installer:
            switch Self.suffix(path) {
            case "dmg", "iso": return "opticaldisc"
            case "xip": return "doc.zipper"
            default: return "shippingbox"
            }
        }
    }
}

struct AppMetadata {
    let name: String?
    let version: String?
    let identifier: String?

    init(path: String) {
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard FileKind.classify(path: path, isDirectory: true) == .app, !path.utf8.contains(0), !ScanPrivacy.excludes(path),
              previous >= 0, setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            name = nil
            version = nil
            identifier = nil
            return
        }
        defer { setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }

        func text(_ value: Any?) -> String? {
            guard let string = value as? String else { return nil }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func displayName(_ info: [String: Any]) -> String? {
            text(info["CFBundleDisplayName"]) ?? text(info["CFBundleName"])
        }
        let contents = path + "/Contents/"
        let info = Self.readPlist(contents + "Info.plist") ?? [:]
        let localized = ["zh-Hans", "zh_CN", "zh-CN", "zh"].lazy.compactMap { language in
            Self.readPlist(contents + "Resources/" + language + ".lproj/InfoPlist.strings").flatMap(displayName)
        }.first
        name = localized ?? displayName(info)
        version = text(info["CFBundleShortVersionString"]) ?? text(info["CFBundleVersion"])
        identifier = text(info["CFBundleIdentifier"])
    }

    // Read only bounded, local bundle metadata. Never load a bundle or follow links into other files.
    private static func readPlist(_ path: String) -> [String: Any]? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_NOCTTY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size > 0, info.st_size <= 2 * 1024 * 1024,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(info.st_size))
        else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}
