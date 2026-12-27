import SwiftUI

struct CatalogBrowser: View {
    let section: SectionID
    @ObservedObject var model: CatalogModel
    let lifetime: CleanupLifetime
    @State private var pending: RemovalPlan?
    @State private var activity: String?
    @State private var errorText: String?
    @State private var keyword = ""
    @State private var location = ""
    @State private var hideEmbedded = false
    @State private var sort = CatalogQuery.Sort.size
    @State private var page = 0
    @State private var selection: String?
    @State private var showScope = false
    @FocusState private var editing: Bool

    private var query: CatalogQuery {
        CatalogQuery(kind: section.kind, text: keyword, folder: location, hideEmbedded: hideEmbedded, sort: sort)
    }
    private var current: CatalogEntry? {
        model.entries.first { $0.id == selection } ?? model.entries.first
    }

    var body: some View {
        VStack(spacing: 16) {
            header
            filters
            if let report = model.report {
                RemovalBanner(report: report) { model.report = nil }
            }
            if let entry = current {
                GeometryReader { proxy in
                    HStack(spacing: 16) {
                        results(selected: entry, wide: proxy.size.width > 890)
                        FileInspector(entry: entry, canCheckResidues: model.phase == .finished, uninstall: { review(app: entry) }).id(entry.id)
                            .frame(width: min(405, max(300, proxy.size.width * 0.35)))
                            .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
                    }
                }
            } else {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if section != .apps { deletionBar }
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LensTheme.canvas)
        .disabled(activity != nil)
        .overlay {
            if let activity {
                ZStack {
                    LensTheme.canvas.opacity(0.68)
                    HStack(spacing: 14) {
                        ProgressView().controlSize(.small)
                        Text(activity).fontWeight(.medium)
                    }.padding(22).background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
                        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
                }
            }
        }
        .onAppear { model.show(query) }
        .onChange(of: query) { _, _ in load(0) }
        .sheet(item: $pending) { plan in
            RemovalReview(plan: plan, cancel: { pending = nil }, confirm: { confirm(plan, included: $0, accepted: $1) })
        }
        .alert("未执行操作", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("知道了") { errorText = nil }
        } message: { Text(errorText ?? "") }
        .sheet(isPresented: $showScope) { CoverageView(progress: model.progress) }
    }

    private var deletionBar: some View {
        let marked = model.marked
        let hidden = marked.count - model.entries.filter { marked[$0.path]?.stamp == $0.stamp }.count
        let bytes = marked.values.reduce(Int64(0)) { $0 + $1.bytes }
        return HStack(spacing: 13) {
            if marked.isEmpty {
                Label("勾选文件或安装包，可跨页批量删除", systemImage: "checkmark.square")
                    .foregroundStyle(LensTheme.muted)
            } else {
                Button("取消勾选") { model.clearMarks() }
                if hidden > 0 {
                    Label("含当前列表外 \(hidden) 项", systemImage: "eye.slash")
                        .font(.callout).foregroundStyle(LensTheme.amber)
                }
            }
            Spacer()
            Text("已勾选 \(marked.count) 项").foregroundStyle(LensTheme.muted)
            Text(capacity(bytes)).font(.system(size: 17, weight: .semibold, design: .rounded))
            Button { review() } label: {
                Label("批量删除", systemImage: "trash").fontWeight(.semibold)
                    .padding(.horizontal, 8).padding(.vertical, 2)
            }.controlSize(.large).buttonStyle(.borderedProminent).tint(.red)
                .disabled(marked.isEmpty).help("核对完整清单，确认后才移入废纸篓")
        }.padding(.horizontal, 18).frame(height: 58)
            .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func running(_ app: CatalogEntry) -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.path == app.path || ($0.bundleIdentifier != nil && $0.bundleIdentifier == app.identifier)
        }
    }

    private func anotherCopy(_ app: CatalogEntry) -> Bool {
        guard let id = app.identifier, id.utf8.count <= 180 else { return true }
        return NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id).contains {
            $0.path != app.path && (ScanPrivacy.excludes($0.path) || FileManager.default.fileExists(atPath: $0.path))
        }
    }

    private func review(app: CatalogEntry? = nil) {
        guard activity == nil, pending == nil, !lifetime.moving, !lifetime.checking else { return }
        let files = app == nil ? model.marked.values.sorted { $0.path < $1.path } : []
        guard app != nil || !files.isEmpty else { return }
        let index = model.completedIndex
        lifetime.checking = true
        activity = app == nil ? "正在核对已选文件与占用状态" : "正在核对应用、运行状态和关联残留"
        Task { @MainActor in
            defer { lifetime.checking = false; activity = nil }
            do {
                let opened = try await Task.detached { try FileID.opened() }.value
                let active = app.map(running) ?? false
                let duplicate = app.map(anotherCopy) ?? false
                pending = await Task.detached {
                    if let app {
                        let unique = duplicate ? false : app.identifier.flatMap { index?.uniqueApplication($0) }
                        return RemovalPlan.uninstall(app, opened: opened, running: active, unique: unique)
                    }
                    return RemovalPlan.files(files, opened: opened)
                }.value
            } catch {
                errorText = "无法确认文件占用情况，未移动任何项目。请稍后重试。"
            }
        }
    }

    private func confirm(_ plan: RemovalPlan, included: Set<String>, accepted: Bool) {
        guard pending?.id == plan.id, !included.isEmpty, activity == nil, !lifetime.moving else { return }
        pending = nil
        lifetime.moving = true
        activity = "正在复核并移到废纸篓"
        Task { @MainActor in
            defer { activity = nil; lifetime.finish() }
            do {
                let opened = try await Task.detached { try FileID.opened() }.value
                if let app = plan.app, included.count > 1, anotherCopy(app) {
                    errorText = "检测到同一应用的其他副本，未移动应用或残留。请重新扫描。"
                    return
                }
                let active = plan.app.map(running) ?? false
                let report = await Task.detached {
                    plan.execute(included: included, opened: opened, running: active, riskAccepted: accepted) { batch in
                        try FileManager.default.trashItem(at: batch, resultingItemURL: nil)
                    }
                }.value
                if !report.moved.isEmpty || report.recovery != nil {
                    page = 0
                    selection = nil
                    NotificationCenter.default.post(name: Notification.Name("SpaceLensCatalogChanged"), object: nil)
                }
                await model.refreshAfterRemoval(report, uninstall: plan.app != nil)
            } catch {
                errorText = "无法复核文件占用情况，未移动任何项目。"
            }
        }
    }

    private func load(_ number: Int) {
        selection = nil
        page = number
        var request = query
        request.page = number
        model.show(request)
    }

    private var status: String {
        let count = model.progress.count(section.kind).formatted()
        switch model.phase {
        case .idle: return "准备查找"
        case .scanning: return "正在扫描启动盘  ·  已找到 \(count) 项"
        case .stopping: return "正在停止扫描"
        case .stopped: return "已停止  ·  仅显示已扫描的 \(count) 项"
        case .finished: return "启动盘  ·  已索引 \(count) 项"
        case .failed: return "扫描中断，请检查可用空间后重试"
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(section.rawValue).font(.system(size: 22, weight: .bold))
                HStack(spacing: 8) {
                    if model.running { ProgressView().controlSize(.small) }
                    Text(status)
                    Button(model.progress.skipped == 0 ? "扫描范围" : "\(model.progress.skipped) 处未读") {
                        showScope = true
                    }.buttonStyle(.link).foregroundStyle(model.progress.skipped > 0 ? LensTheme.amber : LensTheme.accent)
                    if model.outdated {
                        Text("清理已完成，请重新扫描").foregroundStyle(LensTheme.amber)
                    }
                }.font(.callout).lineLimit(1).foregroundStyle(LensTheme.muted)
            }
            Spacer()
            if model.running {
                Button(action: model.stop) { Label("停止扫描", systemImage: "stop.circle") }
                    .controlSize(.large).disabled(model.phase == .stopping)
            } else {
                Button {
                    page = 0
                    selection = nil
                    model.clearMarks()
                    model.start()
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise").fontWeight(.medium)
                }.controlSize(.large).keyboardShortcut("r")
            }
        }
    }

    private var filters: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Button { editing = true } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel("搜索").foregroundStyle(LensTheme.muted)
                TextField(section == .apps ? "搜索应用名称、标识或路径" : "搜索文件名、扩展名或路径", text: $keyword)
                    .textFieldStyle(.plain).focused($editing)
                if !keyword.isEmpty {
                    Button { keyword = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(LensTheme.muted).accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 12).frame(height: 36)
            .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 10))
            if section == .apps {
                Toggle("隐藏内嵌应用", isOn: $hideEmbedded).toggleStyle(.checkbox).controlSize(.regular)
                    .help("隐藏位于其他 .app 包内部的组件")
            }
            Picker("位置", selection: $location) {
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                Text("全部位置").tag("")
                Text("个人目录").tag(home)
                Text("桌面").tag(home + "/Desktop")
                Text("文稿").tag(home + "/Documents")
                Text("下载").tag(home + "/Downloads")
            }.frame(width: 160)
            Picker("排序", selection: $sort) {
                ForEach(CatalogQuery.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.frame(width: 160)
        }.controlSize(.large)
    }

    @ViewBuilder private var empty: some View {
        if model.searchFailed || model.phase == .failed {
            ContentUnavailableView("暂时无法读取结果", systemImage: "externaldrive.badge.exclamationmark",
                                   description: Text("请检查磁盘可用空间，再点右上角重新扫描。"))
        } else if model.running || model.searching || model.phase == .idle {
            VStack(spacing: 12) {
                ProgressView()
                Text(model.running ? "正在查找" + section.rawValue : "正在搜索")
                Text("只读扫描，文件不会被移走或删除").font(.callout).foregroundStyle(LensTheme.muted)
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.largeTitle).foregroundStyle(LensTheme.muted)
                Text("没有匹配的项目").font(.headline)
                Text(model.phase == .stopped ? "扫描已停止，重新扫描可继续查找。" : "可以调整搜索条件，或检查扫描范围和访问权限。")
                    .foregroundStyle(LensTheme.muted)
                if !keyword.isEmpty || !location.isEmpty || hideEmbedded {
                    Button("清除筛选") { keyword = ""; location = ""; hideEmbedded = false }
                }
            }
        }
    }

    private func resultRow(_ item: CatalogEntry, selected: String, wide: Bool) -> some View {
        HStack(spacing: 0) {
            if section != .apps {
                if item.kind == .app {
                    Image(systemName: "square.grid.2x2").foregroundStyle(LensTheme.muted)
                        .frame(width: 28).help("应用需单独卸载")
                } else if let reason = RemovalPolicy.current.blocked(item) {
                    Image(systemName: "lock.fill").foregroundStyle(LensTheme.muted)
                        .frame(width: 28).help(reason).accessibilityLabel("不可勾选，" + reason)
                } else {
                    Toggle(item.name, isOn: Binding(get: {
                        model.marked[item.path]?.stamp == item.stamp
                    }, set: { checked in
                        selection = item.id
                        model.mark(item, checked: checked)
                    })).labelsHidden().toggleStyle(.checkbox).frame(width: 28)
                        .accessibilityLabel("勾选移入废纸篓 " + item.name)
                }
            }
            fileButton(item, selected: selected, wide: wide)
        }
        .padding(.leading, 6)
        .background(item.id == selected ? LensTheme.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 9))
    }

    private func fileButton(_ item: CatalogEntry, selected: String, wide: Bool) -> some View {
        Button { selection = item.id } label: {
            HStack(spacing: 12) {
                FileTile(entry: item, size: 32)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.name).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                        if item.embedded {
                            Text("内嵌").font(.caption).foregroundStyle(LensTheme.muted).fixedSize()
                        }
                    }
                    Text(item.folder).font(.callout).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(LensTheme.muted)
                }.frame(maxWidth: .infinity, alignment: .leading)
                if wide {
                    Text(item.date.formatted(date: .numeric, time: .omitted))
                        .font(.callout).foregroundStyle(LensTheme.muted).frame(width: 88, alignment: .trailing)
                }
                Text(item.sizeText).monospacedDigit().lineLimit(1)
                    .frame(width: 92, alignment: .trailing)
            }
            .padding(.horizontal, 10).frame(height: 54).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(item.path)
        .accessibilityAddTraits(item.id == selected ? .isSelected : [])
    }

    private func results(selected: CatalogEntry, wide: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if section != .apps { Text("勾选").frame(width: 26) }
                Text("名称与位置")
                Spacer()
                if model.searching { ProgressView().controlSize(.mini) }
                if wide { Text("修改日期").frame(width: 88, alignment: .trailing) }
                Text("磁盘占用").frame(width: 92, alignment: .trailing)
            }
            .font(.callout).foregroundStyle(LensTheme.muted)
            .padding(.horizontal, 18).frame(height: 38)
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.entries) { item in
                        resultRow(item, selected: selected.id, wide: wide)
                    }
                }.padding(8)
            }.id(page)
            Divider()
            HStack(spacing: 12) {
                if section == .apps { Text("选中应用查看卸载选项") }
                if page > 0 || model.hasNext {
                    let start = page * CatalogQuery.pageSize + 1
                    Text("显示第 \(start)–\(start + model.entries.count - 1) 项")
                }
                Spacer()
                if page > 0 || model.hasNext {
                    Button { load(page - 1) } label: { Image(systemName: "chevron.left") }
                        .disabled(page == 0).accessibilityLabel("上一页")
                    Text("第 \(page + 1) 页").monospacedDigit()
                    Button { load(page + 1) } label: { Image(systemName: "chevron.right") }
                        .disabled(!model.hasNext).accessibilityLabel("下一页")
                } else {
                    Text("显示 \(model.entries.count) 项")
                }
            }.padding(.horizontal, 16).frame(height: 42).font(.callout).foregroundStyle(LensTheme.muted)
        }.frame(maxWidth: .infinity).background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
    }
}

private extension CatalogEntry {
    var embedded: Bool { kind == .app && path.lowercased().contains(".app/") }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(modified)) }
    var folder: String { ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath }
    var sizeText: String { (partial ? "≥ " : "") + capacity(bytes) }
    var fileType: String {
        if kind == .app && identifier == nil { return "应用包（信息不全）" }
        guard kind == .file else { return kind.label(path: path) }
        let ext = (path as NSString).pathExtension
        return ext.isEmpty || ext.count > 12 ? "文件" : ext.uppercased() + " 文件"
    }
}

private struct FileTile: View {
    let entry: CatalogEntry
    let size: CGFloat
    @State private var appIcon: NSImage?
    private var color: Color {
        switch entry.kind {
        case .file: return LensTheme.blue
        case .app: return LensTheme.accent
        case .installer: return LensTheme.amber
        }
    }

    var body: some View {
        if let appIcon {
            Image(nsImage: appIcon).resizable().scaledToFit().frame(width: size, height: size)
        } else {
            Image(systemName: entry.kind.symbol(path: entry.path))
                .font(.system(size: size * 0.49, weight: .medium))
                .foregroundStyle(color)
                .frame(width: size, height: size)
                .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: size * 0.26))
                .task(id: entry.id) {
                    guard entry.kind == .app, !entry.partial, entry.identifier != nil else { return }
                    let path = entry.path
                    let icon = await Task.detached(priority: .utility) { () -> NSImage? in
                        var info = stat()
                        guard fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                              info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
                        return NSWorkspace.shared.icon(forFile: path)
                    }.value
                    if !Task.isCancelled { appIcon = icon }
                }
        }
    }
}

private struct FileInspector: View {
    let entry: CatalogEntry
    let canCheckResidues: Bool
    let uninstall: () -> Void
    @State private var copied = false
    @State private var missing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: entry.kind == .app ? 10 : 16) {
                HStack(spacing: 12) {
                    FileTile(entry: entry, size: 46)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.name).font(.system(size: 16, weight: .semibold)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(entry.fileType).font(.callout).foregroundStyle(LensTheme.muted)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.partial ? "磁盘占用（未完整统计）" : "磁盘占用").foregroundStyle(LensTheme.muted)
                    Text(entry.sizeText).font(.system(size: 24, weight: .semibold, design: .rounded))
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(LensTheme.canvas, in: RoundedRectangle(cornerRadius: 9))
                if let reason = RemovalPolicy.current.blocked(entry) {
                    Label(reason, systemImage: "lock.fill")
                        .font(.callout).foregroundStyle(LensTheme.muted).fixedSize(horizontal: false, vertical: true)
                } else if entry.kind == .app {
                    VStack(alignment: .leading, spacing: 6) {
                        Button(action: uninstall) {
                            Label("一键卸载", systemImage: "trash").frame(maxWidth: .infinity)
                        }.tint(.red).controlSize(.large)
                        Text(canCheckResidues ? "先列出应用和关联残留，由你确认移入废纸篓。" :
                             "扫描完成后可核对残留，目前只能卸载应用。")
                            .font(.callout).foregroundStyle(LensTheme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                field("修改时间", entry.date.formatted(date: .abbreviated, time: .shortened))
                if let version = entry.version { field("版本", version) }
                if let identifier = entry.identifier { field("应用标识", identifier) }
                if entry.kind == .installer {
                    Text("按扩展名归类。磁盘映像和 XIP 归档不一定包含安装程序。").foregroundStyle(LensTheme.muted)
                }
                Divider()
                field("完整路径", entry.path)
                HStack {
                    Button {
                        let url = URL(filePath: entry.path)
                        missing = !FileManager.default.fileExists(atPath: entry.path)
                        if !missing { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    } label: {
                        Label("在访达中显示", systemImage: "folder").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                    Button {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(entry.path, forType: .string)
                    } label: {
                        Label(copied ? "已复制" : "复制路径", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                }.controlSize(.large)
                if missing {
                    Text("文件已移动或不可访问，请重新扫描。").foregroundStyle(LensTheme.amber)
                }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.callout).foregroundStyle(LensTheme.muted)
            Text(value).lineSpacing(2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}

private struct CoverageView: View {
    let progress: CatalogProgress
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("扫描范围与访问权限").font(.title2.bold())
            Text("查找启动盘内可访问的文件和应用。跳过图片目录、照片图库、常见图片格式、iCloud 与云盘目录，也跳过符号链接、其他挂载卷及重复系统视图。")
                .fixedSize(horizontal: false, vertical: true)
            Text("应用与安装包按扩展名识别。容量按分配的磁盘块统计。包和内部文件会分别显示，大小不能直接相加。临时索引只用于本次查找，不上传。")
                .fixedSize(horizontal: false, vertical: true)
            if progress.skipped > 0 {
                Text(progress.examples.count == progress.skipped ? "未能读取 \(progress.skipped) 处" :
                     "未能读取 \(progress.skipped) 处，列出前 \(progress.examples.count) 处").font(.headline)
                Text("可能是权限不足、云端项目或扫描时已变动。如需扩大范围，可在“系统设置 → 隐私与安全性 → 完全磁盘访问权限”中自行允许空间透镜，重新打开后扫描。")
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(progress.examples.indices, id: \.self) { i in
                            Text(progress.examples[i]).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 158).padding(10).background(LensTheme.canvas, in: RoundedRectangle(cornerRadius: 9))
            }
            HStack {
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.lineSpacing(3).padding(24).frame(width: 520).background(LensTheme.panel)
    }
}
