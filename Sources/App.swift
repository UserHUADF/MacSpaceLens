import SwiftUI
import AppKit

extension Grade {
    var tint: Color {
        switch self {
        case .clean: return Color(nsColor: .systemTeal)
        case .review: return .orange
        case .keep: return .secondary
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
final class CleanupLifetime: NSObject, NSApplicationDelegate {
    var moving = false
    private var quitting = false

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
            Dashboard(lifetime: lifetime).frame(minWidth: 910, minHeight: 590)
        }
        .defaultSize(width: 1060, height: 706)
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
    @State private var disk = Disk()
    @State private var selection = Selection()
    @State private var pending: CleanupPlan?
    @State private var activity: String?
    @State private var result: CleanupResult?
    @State private var errorText: String?
    private var running: Bool { activity != nil || pending != nil }
    @State private var message = "准备扫描"
    @State private var scanned: Date?
    @State private var showInfo = false
    private let ink = Color(red: 0.055, green: 0.155, blue: 0.208)
    private let mint = Color(red: 0.38, green: 0.94, blue: 0.81)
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
                disk = Disk()
                scanned = Date()
                activity = nil
            }
        }
    }

    private func previewCleanup() {
        let selectedRows = selection.items(in: rows)
        guard !running, !selectedRows.isEmpty else { return }
        result = nil
        activity = "正在核对"
        message = "检查占用与文件清单"
        DispatchQueue.global(qos: .userInitiated).async {
            let plan = try? CleanupPlan(rows: selectedRows, opened: FileID.opened())
            DispatchQueue.main.async {
                activity = nil
                if let plan {
                    pending = plan
                } else {
                    errorText = "无法检查文件占用，未移动任何文件。请稍后重试。"
                }
            }
        }
    }

    private func confirm(_ plan: CleanupPlan) {
        guard pending?.id == plan.id, plan.count > 0, activity == nil else { return }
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
            let report = plan.execute(stagingParent: parent, opened: opened, progress: { done, total in
                DispatchQueue.main.async { message = "已核对 \(done) / \(total) 个文件" }
            }) { batch in
                try FileManager.default.trashItem(at: batch, resultingItemURL: nil)
            }
            DispatchQueue.main.async {
                lifetime.finish()
                result = report
                activity = nil
                selection.clear()
                refresh()
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text("磁盘占用").font(.system(size: 22, weight: .bold))
                    if let activity {
                        Text(activity + "  ·  " + message).lineLimit(1).foregroundStyle(mint)
                    } else if let scanned {
                        Text("已检查 \(rows.count) 项  ·  " + scanned.formatted(date: .omitted, time: .standard))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 7) {
                    if disk.total > 0 {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("可用").foregroundStyle(.white.opacity(0.75))
                            Text(capacity(disk.available)).font(.system(size: 18, weight: .semibold, design: .rounded))
                            Text("/  " + capacity(disk.total)).foregroundStyle(.white.opacity(0.75))
                        }
                        GeometryReader { proxy in
                            Capsule().fill(mint).overlay(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.36)).background(ink)
                                    .frame(width: proxy.size.width * (1 - Double(disk.available) / Double(disk.total)))
                            }.clipShape(Capsule())
                        }.frame(width: 215, height: 6)
                    }
                }.padding(.trailing, 12)
                Button(action: refresh) {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                        .fontWeight(.medium).padding(.horizontal, 13).padding(.vertical, 9)
                        .foregroundStyle(ink).background(mint, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).disabled(running).keyboardShortcut("r")
            }.foregroundStyle(.white).padding(.horizontal, 22).frame(height: 87).background(ink)

            HStack(spacing: 8) {
                filter(nil)
                ForEach(Grade.allCases, id: \.self) { filter($0) }
                Spacer(minLength: 6)
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索应用或分类", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }.padding(9).frame(maxWidth: 205).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }.padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            if let result {
                ResultBanner(result: result) { self.result = nil }
                Divider()
            }
            if running && rows.isEmpty {
                VStack(spacing: 18) {
                    ProgressView()
                    Text("正在统计 " + message).foregroundStyle(.secondary)
                    Text("仅在本机读取文件大小和目录信息").font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let item = current {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        HStack {
                            Text("选择    来源  ·  \(visible.count)")
                            Spacer()
                            Text("占用 ↓").frame(width: 96, alignment: .trailing)
                            Text("清理建议").frame(width: 100)
                        }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 22).frame(height: 32)
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(visible) { row in
                                    HStack(spacing: 8) {
                                        if row.canClean {
                                            Toggle(row.name, isOn: Binding(
                                                get: { selection.ids.contains(row.id) },
                                                set: { checked in
                                                    if selection.ids.contains(row.id) != checked { selection.toggle(row) }
                                                }
                                            )).toggleStyle(.checkbox).labelsHidden().tint(.teal)
                                                .accessibilityLabel("选择" + row.name)
                                                .help("可处理 " + capacity(row.eligibleBytes))
                                                .disabled(running)
                                        } else {
                                            Image(systemName: "lock.fill").font(.caption).foregroundStyle(.tertiary)
                                                .frame(width: 15).help(row.lockReason)
                                        }
                                        Button { selected = row.id } label: {
                                            HStack(spacing: 9) {
                                                Image(systemName: row.icon).font(.system(size: 16))
                                                    .foregroundStyle(Color.teal).frame(width: 24)
                                                VStack(alignment: .leading, spacing: 4) {
                                                    Text(row.name).lineLimit(1).fontWeight(.medium)
                                                    Text(row.category).font(.caption).foregroundStyle(.secondary)
                                                }
                                                Spacer(minLength: 0)
                                                Text(row.displaySize).monospacedDigit().frame(width: 96, alignment: .trailing)
                                                Label(row.grade.rawValue, systemImage: row.grade.icon)
                                                    .font(.callout).foregroundStyle(row.grade.tint).frame(width: 92)
                                            }.frame(height: 53).contentShape(Rectangle())
                                        }.buttonStyle(.plain).help(row.name)
                                    }.padding(.horizontal, 12)
                                        .background(row.id == item.id ? Color.teal.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 8))
                                }
                            }.padding(.horizontal, 10).padding(.bottom, 8)
                        }.id((grade?.rawValue ?? "") + query)
                    }.frame(maxWidth: .infinity)
                    Divider()
                    Inspector(item: item).id(item.id)
                        .frame(minWidth: 338, idealWidth: 360, maxWidth: 405)
                        .background(Color(nsColor: .controlBackgroundColor))
                }
            } else {
                ContentUnavailableView("没有匹配的项目", systemImage: "magnifyingglass",
                                       description: Text("试试其他分类或关键词，也可以重新扫描。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            cleanupBar
            Divider()
            HStack {
                Label("确认后移至废纸篓，不会自动清空", systemImage: "lock.shield")
                Spacer()
                Text("仅统计常见目录  ·  \(rows.filter(\.partial).count) 项未完整统计")
                Button("统计说明") { showInfo.toggle() }.buttonStyle(.link)
                    .popover(isPresented: $showInfo) {
                        Text("上方可用空间取自系统数据卷。明细按已分配的磁盘块计算，跳过符号链接并对硬链接去重。APFS 克隆可共享数据，清理后实际释放量可能更少。\n\n只检查常见的磁盘占用，范围与系统设置的“系统数据”不完全相同。扫描只读取文件元数据。未授权目录、聊天容器和未命中规则的位置可能没有统计。顶部分类显示目录总占用。底部已选容量只统计符合规则的文件，核对时会排除正在使用的文件。")
                            .frame(width: 320).fixedSize(horizontal: false, vertical: true).padding()
                    }
            }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 37)
        }.background(Color(nsColor: .windowBackgroundColor))
            .onAppear { if scanned == nil { refresh() } }
            .sheet(item: $pending) { plan in
                ConfirmCleanup(plan: plan, cancel: { pending = nil }, confirm: { confirm(plan) })
            }
            .alert("清理未执行", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("知道了") { errorText = nil }
            } message: { Text(errorText ?? "") }
    }

    private var cleanupBar: some View {
        let chosen = selection.items(in: rows)
        let hidden = chosen.count - selection.items(in: visible).count
        let bytes = chosen.reduce(Int64(0)) { $0 + $1.eligibleBytes }
        return HStack(spacing: 15) {
            Button("仅选建议项") { selection.recommended(rows) }
            Button("取消全选") { selection.clear() }.disabled(chosen.isEmpty)
            if hidden > 0 {
                Text("含筛选外 \(hidden) 项").foregroundStyle(.orange).font(.callout)
            }
            Spacer(minLength: 0)
            if activity != nil { ProgressView().controlSize(.small) }
            Text("已选 \(chosen.count) 项").foregroundStyle(.secondary)
            Text(capacity(bytes)).font(.system(size: 17, weight: .semibold, design: .rounded))
            Button(action: previewCleanup) {
                Label("一键清理", systemImage: "trash").fontWeight(.semibold)
                    .padding(.horizontal, 12).padding(.vertical, 3)
            }.controlSize(.large).buttonStyle(.borderedProminent)
                .tint(Color(red: 0.02, green: 0.47, blue: 0.44))
                .disabled(chosen.isEmpty).help("预览清单，确认后移至废纸篓")
        }.disabled(running).padding(.horizontal, 20).frame(height: 62)
    }

    private func filter(_ choice: Grade?) -> some View {
        let sum = rows.filter { $0.grade == choice }.reduce(Int64(0)) { $0 + $1.bytes }
        return Button {
            grade = choice
            selected = nil
        } label: {
            HStack(spacing: 6) {
                if let choice {
                    Circle().fill(choice.tint).frame(width: 7, height: 7)
                    Text(choice.rawValue)
                    Text(capacity(sum)).foregroundStyle(.secondary).font(.callout)
                } else {
                    Text("全部")
                }
            }.fontWeight(grade == choice ? .semibold : .regular)
                .padding(.horizontal, 10).frame(height: 34)
                .background(grade == choice ? Color.teal.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct Inspector: View {
    let item: Finding
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Label(item.grade.rawValue, systemImage: item.grade.icon)
                    .foregroundStyle(item.grade.tint).fontWeight(.semibold)
                Text(item.name).font(.title3.bold()).textSelection(.enabled)
                Text(item.displaySize).font(.system(size: 30, weight: .medium, design: .rounded))
                if item.partial {
                    Label("未完整统计", systemImage: "info.circle").foregroundStyle(.secondary)
                }
                Divider()
                if item.canClean {
                    section("能否删除", item.grade.permission)
                    section("可勾选范围", "\(item.files.count) 个候选文件，约 \(capacity(item.eligibleBytes))。核对时排除占用项。")
                } else {
                    section("为何未开放勾选", item.lockReason)
                }
                section("清理影响", item.reason)
                section("建议操作", item.action)
                Divider()
                Text("在访达中显示  ·  \(item.paths.count) 个位置").font(.callout).foregroundStyle(.secondary)
                ForEach(item.paths, id: \.self) { url in
                    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "folder")
                            Text((url.path as NSString).abbreviatingWithTildeInPath)
                                .font(.system(size: 12, design: .monospaced))
                                .multilineTextAlignment(.leading).lineLimit(4)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                        }.frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle()).foregroundStyle(Color.accentColor)
                    }.buttonStyle(.plain).help("在访达中显示  " + url.path)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(23)
        }
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(text).lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}
