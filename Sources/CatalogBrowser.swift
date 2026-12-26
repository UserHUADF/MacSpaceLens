import SwiftUI

struct CatalogBrowser: View {
    let section: SectionID
    @ObservedObject var model: CatalogModel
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
            if let entry = current {
                GeometryReader { proxy in
                    HStack(spacing: 16) {
                        results(selected: entry, wide: proxy.size.width > 890)
                        FileInspector(entry: entry).id(entry.id)
                            .frame(width: min(405, max(300, proxy.size.width * 0.35)))
                            .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
                    }
                }
            } else {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LensTheme.canvas)
        .onAppear { model.show(query) }
        .onChange(of: query) { _, _ in load(0) }
        .sheet(isPresented: $showScope) { CoverageView(progress: model.progress) }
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
            .background(item.id == selected ? LensTheme.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain).help(item.path)
        .accessibilityAddTraits(item.id == selected ? .isSelected : [])
    }

    private func results(selected: CatalogEntry, wide: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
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
                Label("只读", systemImage: "lock.shield")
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
    @State private var copied = false
    @State private var missing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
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
                field("修改时间", entry.date.formatted(date: .abbreviated, time: .shortened))
                if let version = entry.version { field("版本", version) }
                if let identifier = entry.identifier { field("应用标识", identifier) }
                if entry.embedded {
                    Text("这是应用包内的组件，建议随所属应用一起管理。").foregroundStyle(LensTheme.muted)
                } else if entry.kind == .installer {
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
            Text("按启动盘可访问的路径查找普通文件、隐藏文件、应用包及包内文件。跳过符号链接、其他挂载卷、重复系统视图和虚拟目录，不主动下载云端内容。")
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
