import Foundation

// Decide by directory entry name, before stat, enumeration, indexing or measuring.
// Skip the whole subtree even if its contents are already downloaded.
enum ScanPrivacy {
    private static let protectedNames: Set<String> = [
        "pictures", "photos", "iphoto", "photos.app", "iphoto.app", "photo booth library",
        "photos library", "iphoto library", "photo library", "aperture library", "dcim",
        "图片", "照片", "相片", "相册", "我的照片", "照片图库", "移动文稿", "mobile documents",
        "clouddocs", "cloudkit", "cloudstorage", "fileprovider", "cloudphotosd", "photolibraryd", "photoanalysisd"
    ]
    private static let libraries: Set<Substring> = [
        "photoslibrary", "photolibrary", "aplibrary", "migratedphotolibrary", "migratedaplibrary"
    ]
    private static let images: Set<Substring> = [
        "jpg", "jpeg", "jpe", "jfif", "jxl", "jp2", "png", "heic", "heif", "hif", "avif",
        "webp", "tif", "tiff", "bmp", "gif", "dng", "raw", "arw", "cr2", "cr3", "crw",
        "nef", "nrw", "orf", "raf", "rw2", "pef", "srw", "3fr", "iiq", "rwl", "x3f"
    ]

    enum Kind { case visible, image, protected }

    static func kind(_ name: String) -> Kind {
        let lower = name.lowercased()
        if protectedNames.contains(lower) || lower.contains("icloud") || lower.hasPrefix("mobile documents.") ||
            lower.hasPrefix("com.apple.photo") || lower.hasPrefix("com.apple.iphoto") ||
            lower.hasPrefix("com.apple.cloud") || lower.hasPrefix("com.apple.bird") ||
            lower.hasPrefix("com.apple.fileprovider") || lower.hasPrefix("group.com.apple.photo") ||
            lower.hasPrefix("group.com.apple.cloud") || lower.hasPrefix("com.apple.sharedphoto") ||
            lower.hasPrefix("com~apple~cloud") { return .protected }
        if let dot = lower.lastIndex(of: ".") {
            let ext = lower[lower.index(after: dot)...]
            if libraries.contains(ext) { return .protected }
            if images.contains(ext) { return .image }
        }
        return .visible
    }

    // Desktop and Documents can point at iCloud without "iCloud" in their displayed path.
    static func syncedHomeFolder(_ path: String) -> Bool {
        guard path.hasPrefix("/Users/"), path.hasSuffix("/Desktop") || path.hasSuffix("/Documents"),
              path.split(separator: "/").count == 3 else { return false }
        var info = stat()
        guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { return true }
        let directory = URL(filePath: path, directoryHint: .isDirectory)
        guard let values = try? directory.resourceValues(forKeys: [.isUbiquitousItemKey]) else { return true }
        return values.isUbiquitousItem == true
    }

    static func excludes(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        if parts.contains(where: { kind(String($0)) != .visible }) { return true }
        if parts.count >= 3, parts[0] == "Users", parts[2] == "Desktop" || parts[2] == "Documents" {
            return syncedHomeFolder("/" + parts.prefix(3).joined(separator: "/"))
        }
        return false
    }
}
