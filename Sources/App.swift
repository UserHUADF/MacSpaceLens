import SwiftUI
import AppKit

extension Grade {
    var tint: Color {
        switch self {
        case .clean: return LensTheme.accent
        case .review: return LensTheme.amber
        case .keep: return LensTheme.muted
        }
    }
    var icon: String {
        switch self {
        case .clean: return "checkmark.circle.fill"
        case .review: return "exclamationmark.circle.fill"
        case .keep: return "lock.fill"
        }
    }
}

func capacity(_ n: Int64) -> String {
    if n == 0 { return "0 B" }
    if n >= 1_000_000_000 { return String(format: "%.2f GB", Double(n) / 1e9) }
    if n >= 1_000_000 { return String(format: "%.1f MB", Double(n) / 1e6) }
    return ByteCountFormatter.string(fromByteCount: n, countStyle: .decimal)
}

extension Finding {
    var lockReason: String {
        if partial { return "统计不完整，已排除。" }
        if !targets.isEmpty { return "仅限单项核验，不能加入一键清理。" }
        if grade == .keep { return "建议保留，请勿直接删除。" }
        return "不适合批量清理，或暂无符合规则的文件。请参考下方建议。"
    }
    var displaySize: String {
        if bytes == 0 && partial { return "未统计" }
        return (partial ? "≥ " : "") + capacity(bytes)
    }
    var icon: String {
        switch category {
        case "应用缓存": return "square.stack.3d.up"
        case "开发工具": return "hammer"
        case "应用数据": return "tray.full"
        case "临时文件": return "clock"
        default: return "internaldrive"
        }
    }
}

struct Disk {
    var total: Int64 = 0
    var available: Int64 = 0
    init() {
        var info = statfs()
        if statfs("/System/Volumes/Data", &info) == 0 {
            total = Int64(info.f_blocks) * Int64(info.f_bsize)
            available = Int64(info.f_bavail) * Int64(info.f_bsize)
        }
    }
}

// Finish the current batch before allowing a normal quit to interrupt staging.
final class CleanupLifetime: NSObject, NSApplicationDelegate, ObservableObject {
    @Published var checking = false
    @Published var moving = false
    private var quitting = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !moving { return .terminateNow }
        quitting = true
        return .terminateLater
    }

    func finish() {
        moving = false
        if quitting { NSApp.reply(toApplicationShouldTerminate: true) }
    }
}

@main struct SpaceLens: App {
    @NSApplicationDelegateAdaptor(CleanupLifetime.self) private var lifetime
    var body: some Scene {
        Window("空间透镜", id: "main") {
            MainWindow(lifetime: lifetime).frame(minWidth: 1066, minHeight: 635)
        }
        .defaultSize(width: 1190, height: 770)
        .windowResizability(.contentMinSize)
        .commands { CommandGroup(replacing: .newItem) { } }
    }
}

struct Dashboard: View {
    let lifetime: CleanupLifetime
    @State private var rows = [Finding]()
    @State private var grade: Grade?
    @State private var selected: String?
    @State private var query = ""
    @State private var selection = Selection()
    @State private var pending: CleanupPlan?
    @State private var activity: String?
    @State private var result: CleanupResult?
    @State private var errorText: String?
    private var running: Bool { activity != nil || pending != nil }
    @State private var message = "准备扫描"
    @State private var scanned: Date?
    @State private var showInfo = false
    @FocusState private var editing: Bool
    @Environment(\.isEnabled) private var active
    private var visible: [Finding] {
        rows.filter { row in
            (grade == nil || row.grade == grade) &&
            (query.isEmpty || [row.name, row.category].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }
    private var current: Finding? {
        visible.first { $0.id == selected } ?? visible.first
    }

    private func refresh() {
        guard !running else { return }
        activity = "正在扫描"
        message = "正在读取目录"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Scanner.scan(home: FileManager.default.homeDirectoryForCurrentUser,
                                      temp: URL(filePath: "/private/tmp")) { status in
                DispatchQueue.main.async { message = status }
            }
            DispatchQueue.main.async {
                rows = result
                selection.update(result)
                scanned = Date()
                activity = nil
                NotificationCenter.default.post(name: Notification.Name("SpaceLensDiskDidRefresh"), object: nil)
            }
        }
    }

    private func previewCleanup(only: Finding? = nil, target: SingleTarget? = nil) {
        let selectedRows = only.map { [$0] } ?? selection.items(in: rows)
        guard !running, !lifetime.checking, !lifetime.moving, !selectedRows.isEmpty else { return }
        result = nil
        lifetime.checking = true
        activity = "正在核对"
        message = "检查占用与文件清单"
        DispatchQueue.global(qos: .userInitiated).async {
            let plan = (try? FileID.opened()).map { opened in
                if let only, let target {
                    return CleanupPlan(single: only, target: target, opened: opened, active: SingleTarget.runningApps)
                }
                return CleanupPlan(rows: selectedRows, opened: opened, single: only != nil)
            }
            DispatchQueue.main.async {
                lifetime.checking = false
                activity = nil
                if let plan {
                    pending = plan
                } else {
                    errorText = "无法检查文件占用，未移动任何文件。请稍后重试。"
                }
            }
        }
    }

    private func confirm(_ plan: CleanupPlan, riskAccepted: Bool) {
        guard pending?.id == plan.id, plan.count > 0, activity == nil, !lifetime.moving,
              !plan.requiresAcknowledgement || riskAccepted else { return }
        pending = nil
        lifetime.moving = true
        activity = "正在清理"
        message = "复查后移到废纸篓"
        DispatchQueue.global(qos: .userInitiated).async {
            guard let opened = try? FileID.opened() else {
                DispatchQueue.main.async {
                    activity = nil
                    lifetime.finish()
                    errorText = "无法复核文件占用，未移动任何文件。请稍后重试。"
                }
                return
            }
            let parent = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
            let report = plan.execute(stagingParent: parent, opened: opened, riskAccepted: riskAccepted,
                                      active: plan.target == nil ? [] : SingleTarget.runningApps, progress: { done, total in
                DispatchQueue.main.async { message = "已核对 \(done) / \(total) 个文件" }
            }) { batch in
                try FileManager.default.trashItem(at: batch, resultingItemURL: nil)
            }
            DispatchQueue.main.async {
                lifetime.finish()
                result = report
                activity = nil
                if !plan.single { selection.clear() }
                if report.moved > 0 {
                    NotificationCenter.default.post(name: Notification.Name("SpaceLensFilesMoved"), object: nil)
                }
                refresh()
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 16) {
                header
                filters
                if let result {
                    ResultBanner(result: result) { self.result = nil }
                        .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 12))
                }
                content
            }
            .padding(.horizontal, 24).padding(.vertical, 20)
            Divider()
            cleanupBar
        }
        .background(LensTheme.canvas)
        .tint(LensTheme.accent)
        .onAppear { if scanned == nil { refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SpaceLensCatalogChanged"))) { _ in
            result = nil
            refresh()
        }
        .sheet(item: $pending) { plan in
            ConfirmCleanup(plan: plan, cancel: { pending = nil }, confirm: { confirm(plan, riskAccepted: $0) })
        }
        .alert("清理未执行", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("知道了") { errorText = nil }
        } message: { Text(errorText ?? "") }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("空间清理").font(.system(size: 22, weight: .bold))
                HStack(spacing: 8) {
                    if let activity {
                        if rows.isEmpty {
                            Text("正在扫描常见目录")
                        } else {
                            ProgressView().controlSize(.small)
                            Text(activity + "  ·  " + message).lineLimit(1)
                        }
                    } else if let scanned {
                        let incomplete = rows.filter(\.partial).count
                        Text("已扫描 \(rows.count) 项")
                        if incomplete > 0 { Text("·  \(incomplete) 项未完整统计") }
                        Text("·  " + scanned.formatted(date: .omitted, time: .standard))
                        Button("统计说明") { showInfo.toggle() }
                            .buttonStyle(.link).foregroundStyle(LensTheme.accent)
                            .popover(isPresented: $showInfo) {
                                Text("仅检查常见目录，范围与系统设置的“系统数据”不完全相同。跳过照片图库、图片目录、常见图片格式和 iCloud。未授权目录、聊天容器和未命中规则的位置可能没有统计。\n\n分类容量和目录占用按已分配的磁盘块计算，跳过符号链接并对硬链接去重。≥ 表示部分位置未统计。底部仅汇总勾选项中符合规则的文件，核对时会排除占用项。\n\n侧栏的可用空间取自系统数据卷。APFS 克隆可共享数据，实际释放量可能更少。")
                                    .frame(width: 320).fixedSize(horizontal: false, vertical: true).padding()
                            }
                    }
                }.font(.callout).foregroundStyle(LensTheme.muted)
            }
            Spacer()
            Button(action: refresh) {
                Label("重新扫描", systemImage: "arrow.clockwise").fontWeight(.medium)
            }.controlSize(.large).keyboardShortcut(active ? KeyboardShortcut("r") : nil).disabled(running)
        }
    }

    private var filters: some View {
        HStack(spacing: 12) {
            Text("目录占用").font(.callout).foregroundStyle(LensTheme.muted)
            HStack(spacing: 2) {
                filter(nil)
                ForEach(Grade.allCases, id: \.self) { filter($0) }
            }.padding(3).background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 10))
                .layoutPriority(1)
            Spacer(minLength: 0)
            HStack(spacing: 7) {
                Button { editing = true } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).keyboardShortcut(active ? KeyboardShortcut("f") : nil)
                    .accessibilityLabel("搜索").foregroundStyle(LensTheme.muted)
                TextField("搜索应用或分类", text: $query).textFieldStyle(.plain).focused($editing)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(LensTheme.muted).accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 11).frame(minWidth: 154, maxWidth: 210, minHeight: 36)
            .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func filter(_ choice: Grade?) -> some View {
        let matches = rows.filter { $0.grade == choice }
        let sum = matches.reduce(Int64(0)) { $0 + $1.bytes }
        let partial = matches.contains(where: \.partial)
        let size = partial && sum == 0 ? "未统计" : (partial ? "≥ " : "") + capacity(sum)
        let isActive = grade == choice
        return Button {
            grade = choice
            selected = nil
        } label: {
            HStack(spacing: 6) {
                if let choice {
                    Circle().fill(choice.tint).frame(width: 7, height: 7)
                    Text(choice.rawValue)
                    Text(scanned == nil ? "—" : size)
                        .font(.callout.monospacedDigit()).minimumScaleFactor(0.8).foregroundStyle(LensTheme.muted)
                } else {
                    Text("全部")
                }
            }
            .lineLimit(1).fontWeight(isActive ? .semibold : .regular)
            .foregroundStyle(isActive ? LensTheme.accent : .primary)
            .padding(.horizontal, 10).frame(height: 30)
            .background(isActive ? LensTheme.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .help(choice.map { $0.rawValue + "分类的目录总占用，包含不可勾选的文件" } ?? "显示全部项目")
    }

    @ViewBuilder private var content: some View {
        if running && rows.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text(message).lineLimit(1)
                Text("仅在本机读取文件大小和目录信息").font(.callout).foregroundStyle(LensTheme.muted)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let item = current {
            GeometryReader { proxy in
                HStack(spacing: 16) {
                    VStack(spacing: 0) {
                        HStack(spacing: 10) {
                            Text("勾选").frame(width: 26)
                            Text("项目（\(visible.count)）")
                            Spacer()
                            Text("目录占用 ↓").frame(width: 96, alignment: .trailing)
                            Text("清理建议").frame(width: 76)
                        }
                        .font(.callout).foregroundStyle(LensTheme.muted)
                        .padding(.horizontal, 18).frame(height: 38)
                        Divider()
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(visible) { row in
                                    findingRow(row, inspected: row.id == item.id)
                                }
                            }.padding(8)
                        }.id((grade?.rawValue ?? "") + query)
                    }
                    .frame(maxWidth: .infinity)
                    .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
                    Inspector(item: item, checked: selection.ids.contains(item.id), busy: running) { target in
                        previewCleanup(only: item, target: target)
                    }.id(item.id)
                        .frame(width: min(405, max(300, proxy.size.width * 0.35)))
                        .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        } else {
            ContentUnavailableView("没有匹配的项目", systemImage: "magnifyingglass",
                                   description: Text("试试其他分类或关键词，也可以重新扫描。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func findingRow(_ row: Finding, inspected: Bool) -> some View {
        HStack(spacing: 10) {
            if row.canClean {
                Toggle(row.name, isOn: Binding(
                    get: { selection.ids.contains(row.id) },
                    set: { checked in
                        if selection.ids.contains(row.id) != checked {
                            selected = row.id
                            selection.toggle(row)
                        }
                    }
                )).toggleStyle(.checkbox).labelsHidden()
                    .frame(width: 26).disabled(running)
                    .accessibilityLabel("勾选清理" + row.name)
                    .help("可勾选 " + capacity(row.eligibleBytes))
            } else if !row.targets.isEmpty {
                Image(systemName: "1.square").foregroundStyle(LensTheme.amber)
                    .frame(width: 26).help(row.lockReason).accessibilityLabel("仅限单项清理")
            } else {
                Image(systemName: "lock.fill").font(.callout).foregroundStyle(LensTheme.muted)
                    .frame(width: 26).help(row.lockReason).accessibilityLabel("不可勾选，" + row.lockReason)
            }
            Button { selected = row.id } label: {
                HStack(spacing: 10) {
                    Image(systemName: row.icon).font(.system(size: 15))
                        .foregroundStyle(inspected ? LensTheme.accent : LensTheme.muted)
                        .frame(width: 30, height: 30)
                        .background((inspected ? LensTheme.accent : LensTheme.muted).opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.name).lineLimit(1).fontWeight(.medium)
                        Text(row.category).font(.callout).foregroundStyle(LensTheme.muted)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text(row.displaySize).monospacedDigit().frame(width: 96, alignment: .trailing)
                    Text(row.grade.rawValue).font(.callout.weight(.medium)).foregroundStyle(row.grade.tint)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(row.grade.tint.opacity(0.09), in: Capsule())
                        .frame(width: 76)
                }.frame(height: 54).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("查看详情 · " + row.name)
            .accessibilityAddTraits(inspected ? .isSelected : [])
        }
        .padding(.horizontal, 10)
        .background(inspected ? LensTheme.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 9))
    }

    private var cleanupBar: some View {
        let chosen = selection.items(in: rows)
        let hidden = chosen.count - selection.items(in: visible).count
        let bytes = chosen.reduce(Int64(0)) { $0 + $1.eligibleBytes }
        return HStack(spacing: 12) {
            Button("仅选建议项") { selection.recommended(rows) }
            Button("取消全选") { selection.clear() }.disabled(chosen.isEmpty)
            if hidden > 0 {
                Label("含筛选外 \(hidden) 项", systemImage: "eye.slash")
                    .font(.callout).foregroundStyle(LensTheme.amber)
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("已勾选 \(chosen.count) 项")
                    Text(capacity(bytes)).font(.system(size: 18, weight: .semibold, design: .rounded))
                }
                Text("确认后移到废纸篓，不会自动清空").font(.callout).foregroundStyle(LensTheme.muted)
            }
            Button { previewCleanup() } label: {
                Label("一键清理", systemImage: "trash").fontWeight(.semibold)
                    .padding(.horizontal, 12).padding(.vertical, 3)
            }
            .controlSize(.large).buttonStyle(.borderedProminent)
            .disabled(chosen.isEmpty).help("预览清单，确认后移到废纸篓")
        }
        .disabled(running)
        .padding(.horizontal, 24).frame(height: 74)
        .background(LensTheme.panel)
    }
}

struct Inspector: View {
    let item: Finding
    let checked: Bool
    let busy: Bool
    let preview: (SingleTarget?) -> Void
    @State private var selected: SingleTarget?
    @State private var showTargets = false
    @State private var keyword = ""

    private var target: SingleTarget? {
        if item.targets.count == 1 { return item.targets.first }
        if let selected, item.targets.contains(selected) { return selected }
        return nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(item.grade.rawValue, systemImage: item.grade == .keep && !item.targets.isEmpty ? "shield" : item.grade.icon)
                            .foregroundStyle(item.grade.tint).fontWeight(.semibold)
                        Spacer()
                        Text(item.canClean ? (checked ? "已勾选" : "未勾选") : (item.targets.isEmpty ? "仅供查看" : "仅限单项"))
                            .font(.callout).foregroundStyle(LensTheme.muted)
                    }
                    Text(item.name).font(.system(size: 17, weight: .semibold)).textSelection(.enabled)
                }
                HStack(spacing: 12) {
                    metric(item.partial ? "目录占用（不完整）" : "目录占用", item.displaySize, .primary)
                    Divider()
                    if item.targets.isEmpty {
                        metric("可勾选容量", item.canClean ? capacity(item.eligibleBytes) : "不可勾选",
                               item.canClean ? LensTheme.accent : LensTheme.muted)
                    } else {
                        metric("可单独核验", "\(item.targets.count) 项", LensTheme.amber)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(12).background(LensTheme.canvas, in: RoundedRectangle(cornerRadius: 9))
                if item.canClean {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.grade.permission).fontWeight(.medium)
                        Text("\(item.files.count) 个候选文件，核对时排除正在使用的文件。")
                            .font(.callout).foregroundStyle(LensTheme.muted)
                    }
                } else if item.targets.isEmpty {
                    section("锁定原因", item.lockReason)
                }
                section("清理影响", item.reason)
                if item.canClean || !item.targets.isEmpty {
                    individualAction
                }
                section("建议操作", item.action)
                Divider()
                Text("在访达中显示  ·  \(item.paths.count) 个位置").font(.callout).foregroundStyle(LensTheme.muted)
                ForEach(item.paths, id: \.self) { url in
                    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "folder")
                            Text((url.path as NSString).abbreviatingWithTildeInPath)
                                .font(.system(size: 12, design: .monospaced))
                                .multilineTextAlignment(.leading).lineLimit(4)
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.right")
                        }.frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle()).foregroundStyle(LensTheme.accent)
                    }.buttonStyle(.plain).help("在访达中显示  " + url.path)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
    }

    private var individualAction: some View {
        VStack(alignment: .leading, spacing: 8) {
            if item.targets.count > 1 {
                Button { keyword = ""; showTargets = true } label: {
                    HStack {
                        Text(target?.name ?? "选择一个清理对象").lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                    }
                }.controlSize(.large).popover(isPresented: $showTargets) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("仅选择一个对象").font(.headline)
                        TextField("搜索名称、日期或路径", text: $keyword)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(item.targets.filter { keyword.isEmpty || $0.path.localizedCaseInsensitiveContains(keyword) }) { option in
                                    Button { selected = option; showTargets = false } label: {
                                        Text((option.path as NSString).abbreviatingWithTildeInPath)
                                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    Divider()
                                }
                            }
                        }
                    }.frame(width: 395, height: 285).padding(16)
                }
            }
            Button { preview(target) } label: {
                Label("确认清理", systemImage: "trash").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .tint(item.grade == .clean ? LensTheme.accent : LensTheme.amber)
            .disabled(!item.canClean && target == nil)
            Text("只核对此项，不包含其他勾选。下一步可取消。")
                .font(.callout).foregroundStyle(LensTheme.muted).fixedSize(horizontal: false, vertical: true)
        }.disabled(busy)
    }

    private func metric(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout).foregroundStyle(LensTheme.muted)
            Text(value).font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.72)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout).foregroundStyle(LensTheme.muted)
            Text(text).lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}
