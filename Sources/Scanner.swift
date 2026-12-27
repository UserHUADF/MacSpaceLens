import Foundation
import Darwin

enum Scanner {
    // Open only directories. O_NOFOLLOW_ANY rejects symlinks in every path component.
    private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    final class Meter {
        var links = Set<FileID>()
        var partial = false
        var skipped = [URL]()

        func openDirectory(_ url: URL) -> Int32 {
            guard !ScanPrivacy.excludes(url.path) else { return -1 }
            var info = stat()
            if fstatat(AT_FDCWD, url.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
               info.st_flags & UInt32(SF_DATALESS) != 0 { return -1 }
            let fd = open(url.path, flags)
            if fd < 0 && errno != ENOENT && errno != ENOTDIR && errno != ELOOP {
                partial = true
            }
            return fd
        }

        // fdopendir takes ownership of the descriptor on success.
        func entries(_ fd: Int32, _ visit: (UnsafePointer<CChar>) -> Void) {
            guard let stream = fdopendir(fd) else {
                close(fd)
                partial = true
                return
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { partial = true }
                    break
                }
                withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { name in
                        if name[0] == 46 && (name[1] == 0 || (name[1] == 46 && name[2] == 0)) { return }
                        guard let entry = String(validatingUTF8: name), ScanPrivacy.kind(entry) == .visible else { return }
                        visit(name)
                    }
                }
            }
        }

        func names(_ folder: URL, ownedDirectoriesOnly: Bool = false) -> [String] {
            partial = false
            defer { if partial { skipped.append(folder) } }
            let fd = openDirectory(folder)
            guard fd >= 0 else { return [] }
            var result = [String]()
            entries(fd) { name in
                if ownedDirectoriesOnly {
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                          info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR else { return }
                }
                if let value = String(validatingUTF8: name) { result.append(value) }
            }
            return result.sorted()
        }

        // st_blocks reports allocated 512-byte blocks, including sparse files.
        // APFS clones may still share physical blocks across distinct inodes.
        func measure(_ fd: Int32, device: dev_t, prefix: String = "",
                     visit: ((String, stat) -> Void)?) -> Int64 {
            var total: Int64 = 0
            entries(fd) { name in
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno != ENOENT { self.partial = true }
                    return
                }
                guard info.st_dev == device, info.st_flags & UInt32(SF_DATALESS) == 0 else { return }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    let child = openat(fd, name, flags)
                    if child >= 0 {
                        let path = visit == nil ? "" : prefix + String(cString: name) + "/"
                        total += self.measure(child, device: device, prefix: path, visit: visit)
                    } else if errno != ENOENT { self.partial = true }
                case S_IFREG:
                    if info.st_nlink > 1 {
                        let key = FileID(device: info.st_dev, inode: info.st_ino)
                        if !self.links.insert(key).inserted { return }
                    }
                    visit?(prefix + String(cString: name), info)
                default:
                    return
                }
                total += Int64(info.st_blocks) * 512
            }
            return total
        }
    }

    static func scan(home: URL, temp: URL, systemRoot: URL = URL(filePath: "/"),
                     progress: @escaping (String) -> Void) -> [Finding] {
        var findings = [Finding]()
        let meter = Meter()
        let library = home.appending(path: "Library")
        let caches = library.appending(path: "Caches")
        let support = library.appending(path: "Application Support")
        let developer = library.appending(path: "Developer")

        func add(_ title: String, _ category: String, _ grade: Grade, _ urls: [URL],
                 _ reason: String, _ action: String, minimum: Int64 = 0, rule: CleanupRule? = nil,
                 individual: SingleTarget.Kind? = nil) {
            let matches = rule?.matcher()
            var files = [CacheFile]()
            var incomplete = false
            var paths = [URL]()
            var size: Int64 = 0
            for url in urls {
                meter.partial = false
                defer { if meter.partial { incomplete = true } }
                let fd = meter.openDirectory(url)
                guard fd >= 0 else {
                    if meter.partial { paths.append(url) }
                    continue
                }
                if paths.isEmpty { progress(title) }
                paths.append(url)
                var info = stat()
                guard fstat(fd, &info) == 0 else {
                    close(fd)
                    meter.partial = true
                    continue
                }
                if let matches, info.st_uid == getuid() {
                    size += meter.measure(fd, device: info.st_dev) { relative, file in
                        if matches(relative, file) {
                            files.append(CacheFile(url: url.appending(path: relative, directoryHint: .notDirectory), info: file))
                        }
                    }
                } else {
                    size += meter.measure(fd, device: info.st_dev, visit: nil)
                }
            }
            guard size > minimum || incomplete else { return }
            let noCandidates = grade == .clean && files.isEmpty && !incomplete
            let status: Grade = grade == .clean && (incomplete || noCandidates) ? .review : grade
            let targets = !incomplete && rule == nil && grade != .clean
                ? individual.map { SingleTarget.list($0, roots: paths, home: home.path) } ?? [] : []
            findings.append(Finding(id: category + "/" + title, name: title, category: category,
                                    grade: status, bytes: size, paths: paths, reason: reason,
                                    action: noCandidates ? "暂无符合条件的缓存，建议保留并稍后重新扫描。" : action,
                                    partial: incomplete, files: incomplete ? [] : files, targets: targets))
        }

        for (name, path) in [("Chrome", "Google/Chrome"), ("Microsoft Edge", "Microsoft Edge"),
                             ("Brave", "BraveSoftware/Brave-Browser"), ("Chromium", "Chromium")] {
            let browser = caches.appending(path: path)
            let profiles = meter.names(browser).filter { $0 == "Default" || $0.hasPrefix("Profile ") }
            let dirs = profiles.flatMap { profile in
                ["Cache", "Code Cache"].map { browser.appending(path: profile + "/" + $0) }
            }
            add(name + " 网页缓存", "应用缓存", .clean, dirs,
                "网页资源会重新下载，首次加载稍慢。", "在浏览器中仅清除缓存的图片和文件，保留 Cookie、密码和历史。", rule: .web)
        }

        let jetBrains = caches.appending(path: "JetBrains")
        let indexes = meter.names(jetBrains).flatMap { version in
            ["index", "caches"].map { jetBrains.appending(path: version + "/" + $0) }
        }
        add("JetBrains 索引与缓存", "开发工具", .clean, indexes,
            "重建索引会短暂影响代码补全。", "在 IDE 的 File → Invalidate Caches 中操作，保留 Local History。", rule: .indexes)
        add("Go 编译缓存", "开发工具", .clean, [caches.appending(path: "go-build")],
            "下次编译需要重新构建。", "等待编译结束后用 Go 自带的缓存管理命令处理。", rule: .go)
        add("Python 字节码", "开发工具", .clean, ["Python", "com.apple.python"].map { caches.appending(path: $0) },
            "Python 会重新编译有源文件的模块。", "退出 Python 后仅处理可由源码生成的字节码，保留虚拟环境。", rule: .python)
        add("npm 下载缓存", "开发工具", .clean, [home.appending(path: ".npm/_cacache")],
            "下次安装依赖可能需要联网。", "结束安装任务后用 npm 自带的缓存管理命令处理。", rule: .npm)
        add("pip 下载缓存", "开发工具", .clean, ["http", "http-v2"].map { caches.appending(path: "pip/" + $0) },
            "再次安装时会重新下载。", "确认能联网并能访问原软件源后，用 pip 管理缓存。", rule: .pip)
        add("pnpm 元数据缓存", "开发工具", .clean,
            ["pnpm/v11/metadata", "pnpm/v11/metadata-full", "pnpm/metadata-v1.3"].map { caches.appending(path: $0) },
            "再次安装软件包时会重新请求版本信息。", "确认没有安装任务，保留 pnpm 的 store 依赖仓库。", rule: .pnpm)
        add("Homebrew 下载包", "开发工具", .review, [caches.appending(path: "Homebrew/downloads")],
            "清理后安装或回退版本需要重新下载。旧版安装包若已下架，可能无法恢复该版本。", "确认无需离线安装，另存仍需使用的安装包。", rule: .homebrew)

        for name in ["Notion", "Orca", "Antigravity", "Code", "Cursor", "Claude", "Codex", "Steam"] {
            var roots = [support.appending(path: name)]
            if name == "Notion" {
                roots.append(support.appending(path: "Notion/Partitions/notion"))
            } else if name == "Codex" {
                roots.append(caches.appending(path: "Codex/Default"))
                for path in ["Codex/Partitions", "Codex/Default/Partitions"] {
                    let partitions = caches.appending(path: path)
                    roots += meter.names(partitions).map { partitions.appending(path: $0) }
                }
            } else if name == "Steam" {
                roots = [caches.appending(path: "Steam/config/htmlcache/Default")]
            }
            let dirs = roots.flatMap { root in
                ["Cache", "Code Cache", "GPUCache"].map { root.appending(path: $0) }
            }
            add(name + " 界面缓存", "应用缓存", .clean, dirs,
                "界面资源会重新生成。", "先保存工作并完全退出应用，只处理列出的缓存目录。", minimum: 5_000_000, rule: .web)
        }

        // These roots were split above. Never count the parent alongside its children.
        let split: Set<String> = ["google", "microsoft edge", "bravesoftware", "chromium",
                                  "jetbrains", "go-build", "python", "pip", "homebrew", "codex", "steam", "pnpm"]
        for name in meter.names(caches) {
            let lower = name.lowercased()
            if split.contains(lower) || lower.hasPrefix("com.apple.") { continue }
            let updater = ["com.google.antigravity", "com.google.geminimacos"].contains(lower) || lower.hasSuffix(".shipit") || lower.hasSuffix("-updater") || lower.hasSuffix(".updater")
            let label = ["orca", "notion", "antigravity", "gemini"].first { lower.contains($0) }
            let app = label?.capitalized ?? name
            add(updater ? app + " 更新缓存（" + name + "）" : name + " 缓存", "应用缓存", .review,
                [caches.appending(path: name)],
                updater ? "清理可能中断待安装的更新，下次升级需要重新下载，离线时可能无法完成安装。" : "整个缓存目录会被移走。离线资源和未同步的临时内容可能丢失，应用下次启动可能需要重新下载。",
                updater ? "确认更新已完成并退出应用，再检查旧安装包。" : "优先在应用设置中清理，保留离线内容和用户数据。",
                minimum: 20_000_000, individual: .appCache)
        }

        add("Xcode 构建目录", "开发工具", .review, [developer.appending(path: "Xcode/DerivedData")],
            "正在进行的构建可能失败。下次编译和索引需要重建，代码补全可能暂时不可用。", "退出 Xcode 并停止构建。仅处理索引、模块缓存及编译中间文件，保留包依赖和产品。", rule: .xcode)
        add("真机调试支持文件", "开发工具", .review,
            ["iOS", "watchOS", "tvOS"].map { developer.appending(path: "Xcode/" + $0 + " DeviceSupport") },
            "对应版本的真机调试可能暂时不可用，崩溃堆栈也可能无法还原。重新连接设备后可能需要重新准备调试符号。", "退出 Xcode，只选择不再使用的系统版本。", individual: .device)
        add("模拟器设备数据", "开发工具", .review, [developer.appending(path: "CoreSimulator/Devices")],
            "直接删除设备目录可能使模拟器无法启动，测试应用及其本地数据也可能丢失。", "在 Xcode → Window → Devices and Simulators 中逐台核实。")
        add("Xcode 发布归档", "开发工具", .keep, [developer.appending(path: "Xcode/Archives")],
            "该版本的构建产物和调试符号将被移走。若没有备份，可能无法重新导出原安装包，也无法还原线上崩溃堆栈。", "先备份完整归档与调试符号，并退出 Xcode。", individual: .archive)
        add("pnpm 依赖仓库", "开发工具", .keep, [library.appending(path: "pnpm/store")],
            "多个项目可能共用这个版本的依赖仓库。清理后可能需要重新下载依赖，离线安装或构建可能失败。", "停止所有安装和构建，确认旧版依赖仍可获取。优先使用 pnpm 管理。", individual: .store)
        add("本地运行时与工具资源", "开发工具", .keep, [home.appending(path: ".cache")],
            "选中工具的模型、浏览器组件或离线依赖可能丢失。依赖它们的任务可能中断，恢复需要重新下载或安装。", "退出相关工具并备份本地模型和依赖。每次仅处理一个已识别的子目录。", individual: .tool)
        let pending = meter.names(support).filter {
            $0.hasPrefix("空间透镜-") && UUID(uuidString: String($0.dropFirst("空间透镜-".count))) != nil
        }
        add("未完成的清理暂存", "应用数据", .keep, pending.map { support.appending(path: $0) },
            "这些文件可能来自一次中断或未能完成的清理。", "在访达中检查暂存文件，按目录结构找回需要的文件。")
        add("Codex 会话记录", "应用数据", .keep, [home.appending(path: ".codex/sessions")],
            "移走这一份本地会话后，可能无法继续原对话、查看工具输出或追溯任务过程。清空废纸篓后，没有备份的记录可能无法找回。", "核对会话日期和标识，先备份记录，再退出 Codex 和相关命令行任务。", individual: .session)
        add("Claude 虚拟机资源", "应用数据", .keep,
            ["Claude-3p/vm_bundles", "Claude/vm_bundles"].map { support.appending(path: $0) },
            "整个虚拟机包会被移走，包括虚拟磁盘中的本地会话、文件与未同步的工作进度。重建虚拟机不会找回这些数据。", "先导出重要文件并备份虚拟机包，停止任务并完全退出 Claude。", individual: .vm)
        add("Steam 游戏库", "应用数据", .review, [support.appending(path: "Steam/steamapps")],
            "直接移走游戏库可能导致游戏无法启动，丢失本地模组、未同步存档或下载进度。", "通过 Steam 的储存空间设置迁移或卸载不再使用的游戏。")
        add("Notion 离线缓存", "应用数据", .review, [support.appending(path: "Notion/Partitions/notion/Service Worker/CacheStorage")],
            "离线页面和附件可能无法打开，未同步的修改可能丢失。需要联网后重新下载内容。", "确认文档和附件均已同步，并完全退出 Notion。", individual: .notion)
        add("应用日志", "应用数据", .review, [library.appending(path: "Logs")],
            "旧日志将无法用于追溯故障时间和报错细节，可能影响崩溃排查或售后诊断。", "先备份排查所需的日志。仅处理七天前的旧日志，保留近期与正在使用的日志。", rule: .logs)

        let assets = systemRoot.appending(path: "System/Volumes/Data/System/Library/AssetsV2")
        let resources = meter.names(assets)
        add("iOS 模拟器运行时", "系统资源", .review,
            resources.filter { $0.contains("iOSSimulatorRuntime") }.map { assets.appending(path: $0) },
            "对应版本的模拟器将无法启动，之后可重新下载。", "在 Xcode → Settings → Components 中核对版本和可回收空间。")
        add("Apple 开发者文档", "系统资源", .keep,
            resources.filter { $0.contains("AppleDeveloperDocumentation") }.map { assets.appending(path: $0) },
            "系统管理的开发者文档资源。", "通过 Xcode 管理，保留系统资源目录。")
        add("Siri 语言理解资源", "系统资源", .keep,
            resources.filter { $0.contains("UAF_Siri_Understanding") }.map { assets.appending(path: $0) },
            "Siri 用于理解语言指令的系统资源。", "由 macOS 管理，保留系统资源目录。")
        add("命令行开发工具", "系统资源", .keep, [systemRoot.appending(path: "Library/Developer/CommandLineTools")],
            "编译器和系统开发工具可能由 Homebrew 等工具依赖。", "通过系统软件更新管理。")

        progress("临时构建目录")
        var go = [URL](), swift = [URL](), rust = [URL]()
        for directory in meter.names(temp, ownedDirectoriesOnly: true) {
            let project = temp.appending(path: directory)
            let cache = project.appending(path: "go-cache")
            let markers = Set(meter.names(cache))
            if markers.isSuperset(of: ["00", "01", "ff"]) { go.append(cache) }
            for name in ["modules", "swift-cache", "swiftcache", "swcache", "ModuleCache.noindex"] {
                let modules = project.appending(path: name)
                if meter.names(modules).contains(where: {
                    $0 == "modules.timestamp" || $0.hasSuffix(".pcm") || $0.hasSuffix(".swiftmodule")
                }) { swift.append(modules) }
            }
            let target = project.appending(path: "target")
            if ["debug", "release"].contains(where: {
                meter.names(target.appending(path: $0)).contains(".fingerprint")
            }) { rust.append(target) }
        }
        add("临时 Go 编译缓存", "临时文件", .clean, go,
            "已识别 Go 编译缓存分片。", "确认编译任务已结束，仅核查列出的缓存目录，保留上级项目。", rule: .go)
        add("临时 Swift 模块", "临时文件", .review, swift,
            "清理可能使当前的 Swift 构建失败。若缺少源码或对应工具链，模块可能无法重新生成。", "确认任务已结束，并核实模块能从源码重新生成。", rule: .swift)
        add("临时 Rust 构建产物", "临时文件", .review, rust,
            "清理可能中断 Cargo 的增量构建。下次调试可能需要重新编译，耗时会增加。", "停止构建。只处理调试版增量编译缓存，保留可执行文件、源码和发布产物。", rule: .cargo)

        // Other apps' protected containers may trigger a macOS privacy prompt on access.
        let containers = library.appending(path: "Containers")
        let existing = Set(meter.names(containers, ownedDirectoriesOnly: true))
        for (title, key) in [("微信", "com.tencent.xinWeChat"), ("企业微信", "com.tencent.WeWorkMac")] where existing.contains(key) {
            findings.append(Finding(id: key, name: title + " 聊天数据", category: "应用数据", grade: .keep,
                                    bytes: 0, paths: [containers.appending(path: key)],
                                    reason: "为保护隐私，仅识别到应用容器，未统计内容。",
                                    action: "在" + title + "的存储管理中查看，保留聊天记录和重要附件。", partial: true))
        }
        if !meter.skipped.isEmpty {
            findings.append(Finding(id: "skipped", name: "访问受限的目录", category: "系统资源", grade: .keep,
                                    bytes: 0, paths: meter.skipped, reason: "部分位置无法列出，未计入占用。",
                                    action: "可通过相应应用核对，无需更改隐私权限。", partial: true))
        }
        return findings.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
}
