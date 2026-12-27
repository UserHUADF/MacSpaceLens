import SwiftUI

struct RemovalReview: View {
    let plan: RemovalPlan
    let cancel: () -> Void
    let confirm: (Set<String>, Bool) -> Void
    @State private var changed = Set<String>()
    @State private var accepted = false

    private func included(_ item: RemovalItem) -> Bool {
        if item.role.optionalData && !plan.isResidue { return changed.contains(item.path) }
        return !changed.contains(item.path)
    }

    private func toggle(_ path: String) {
        accepted = false
        if !changed.insert(path).inserted { changed.remove(path) }
    }

    private var height: CGFloat {
        if plan.items.isEmpty && plan.issues.count == 1 { return 260 }
        if plan.items.count == 1 && plan.issues.isEmpty { return plan.isResidue ? 462 : 350 }
        return plan.isResidue || plan.items.contains(where: \.role.optionalData) ? 565 : 526
    }

    private var title: String {
        if plan.items.isEmpty { return plan.app == nil ? "没有可移动的项目" : "暂时无法卸载" }
        if plan.isResidue { return plan.items.count == 1 ? "该项目不建议清理" : "不建议直接清理这些残留" }
        return plan.app == nil ? "确认批量删除？" : "确认卸载应用？"
    }

    private var explanation: String {
        if plan.isResidue { return "未找到对应应用，仍可能有其他软件在使用这些数据。请核对所选路径，取消不确定的项目。" }
        if plan.app != nil { return "按应用标识精确匹配。缓存和日志可随应用清理，包含个人数据的项目需另行勾选。" }
        return "请核对全部路径，包括其他页和筛选外的勾选。可在此取消不想删除的项目。"
    }

    var body: some View {
        let chosen = plan.items.filter(included)
        let bytes = chosen.reduce(Int64(0)) { $0 + $1.bytes }
        let personal = chosen.filter(\.role.optionalData).count
        let needsConsent = !chosen.isEmpty && (plan.isResidue || personal > 0)
        let combined = plan.app != nil && chosen.count > 1
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(title, systemImage: needsConsent ? "exclamationmark.triangle.fill" : "trash")
                    .font(.title2.bold()).foregroundStyle(needsConsent ? LensTheme.amber : .primary)
                Spacer()
                if !chosen.isEmpty {
                    Text("\(chosen.count) 项  ·  " + capacity(bytes)).font(.headline.monospacedDigit())
                }
            }
            if !plan.items.isEmpty {
                Text(explanation)
                    .foregroundStyle(LensTheme.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let note = plan.note {
                Label(note, systemImage: "info.circle").foregroundStyle(LensTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(plan.items.filter { !$0.role.optionalData }) { item in itemRow(item) }
                    if plan.items.contains(where: { $0.role.optionalData }) {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("个人数据 · 不建议清理", systemImage: "exclamationmark.triangle")
                                .fontWeight(.semibold)
                            Text("可能含设置、会话、登录状态或本地文档。请先备份需要的内容。")
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                        }.padding(.vertical, 12).foregroundStyle(LensTheme.amber)
                        ForEach(plan.items.filter(\.role.optionalData)) { item in itemRow(item) }
                    }
                    RemovalIssues(issues: plan.issues)
                }.padding(.horizontal, 14)
            }
            .background(LensTheme.canvas, in: RoundedRectangle(cornerRadius: 10))
            if !plan.items.isEmpty {
                Text(plan.isResidue ? "确认后移入废纸篓，清空前可按原路径恢复。清空后，未备份的数据可能无法找回。" :
                     "确认后移入废纸篓，不会自动清空。同步目录的删除可能影响其他设备。清空前可按原路径恢复。")
                    .font(.callout).foregroundStyle(LensTheme.muted).fixedSize(horizontal: false, vertical: true)
            }
            if needsConsent {
                HStack {
                    RiskAcknowledgement(accepted: $accepted)
                    Spacer()
                    if personal > 0 {
                        Text("含 \(personal) 项可能的个人数据").font(.callout.weight(.medium)).foregroundStyle(LensTheme.amber)
                    }
                }
            }
            HStack(spacing: 12) {
                Button(plan.items.isEmpty ? "知道了" : "取消", action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                if combined, let app = plan.app {
                    Button("仅卸载应用", role: .destructive) { confirm([app.path], false) }
                        .help("只移动应用包，保留全部残留和个人数据")
                }
                if !plan.items.isEmpty {
                    let action = plan.app == nil ? "确认移到废纸篓" : (combined ? "确认卸载并清理" : "确认卸载应用")
                    Button(plan.isResidue ? "确认清理" : action, role: .destructive) { confirm(Set(chosen.map(\.path)), accepted) }
                        .buttonStyle(.borderedProminent).tint(.red).disabled(chosen.isEmpty || (needsConsent && !accepted))
                }
            }.controlSize(.large)
        }
        .lineSpacing(2).padding(24).frame(width: 620, height: height)
        .background(LensTheme.panel).tint(LensTheme.accent)
    }

    private func itemRow(_ item: RemovalItem) -> some View {
        let active = included(item)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                if plan.app == nil || item.role.optionalData {
                    Toggle(item.path, isOn: Binding(get: { included(item) }, set: { value in
                        if value != included(item) { toggle(item.path) }
                    }))
                        .labelsHidden().toggleStyle(.checkbox).accessibilityLabel(item.role.rawValue + " " + item.path)
                } else {
                    Image(systemName: item.role == .program ? "square.grid.2x2" : "tray")
                        .foregroundStyle(LensTheme.accent)
                }
                let name = plan.app == nil ? (item.path as NSString).lastPathComponent :
                    (item.role == .program ? plan.app?.name ?? item.role.rawValue : item.role.rawValue)
                Text(plan.isResidue ? item.role.rawValue + " · " + name : name)
                    .fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Spacer()
                if plan.app != nil && (item.role == .cache || item.role == .logs) {
                    Button(active ? "保留此项" : "加入清理") { toggle(item.path) }.buttonStyle(.link).foregroundStyle(LensTheme.accent)
                }
                Text(active ? capacity(item.bytes) : "保留  ·  " + capacity(item.bytes))
                    .monospacedDigit().foregroundStyle(active ? .primary : LensTheme.muted)
            }
            Text(item.path).font(.system(size: 12, design: .monospaced)).foregroundStyle(LensTheme.muted)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if plan.isResidue || item.role.optionalData {
                Text(item.role.residueAdvice).font(.callout)
                    .foregroundStyle(active ? LensTheme.amber : LensTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 12).overlay(alignment: .bottom) { Divider() }
    }
}

private struct RemovalIssues: View {
    let issues: [RemovalIssue]
    var body: some View {
        if !issues.isEmpty {
            Text("未处理 \(issues.count) 项").font(.headline).foregroundStyle(LensTheme.amber).padding(.top, 12)
            ForEach(issues) { issue in
                VStack(alignment: .leading, spacing: 4) {
                    Text(issue.reason).fixedSize(horizontal: false, vertical: true)
                    Text(issue.path).font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(LensTheme.muted).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 9)
                Divider()
            }
        }
    }
}

struct RemovalBanner: View {
    let report: RemovalReport
    let dismiss: () -> Void
    @State private var showDetails = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: report.issues.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(report.issues.isEmpty ? LensTheme.accent : LensTheme.amber)
            if let recovery = report.recovery {
                Text("有项目无法退回原处，请检查暂存文件。")
                Button("查看暂存文件") { NSWorkspace.shared.activateFileViewerSelecting([recovery]) }
            } else if report.moved.isEmpty {
                Text("未移动任何项目，请查看详情。")
            } else {
                Text("已移到废纸篓 \(report.moved.count) 项（\(capacity(report.bytes))） · 未处理 \(report.issues.count) 项")
            }
            Spacer()
            Button("查看详情") { showDetails = true }
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("关闭结果")
        }
        .padding(.horizontal, 16).frame(height: 46)
        .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 10))
        .sheet(isPresented: $showDetails) {
            VStack(alignment: .leading, spacing: 12) {
                Text("处理结果").font(.title2.bold())
                Text("移入废纸篓的项目保存在同一个“空间透镜-”开头的文件夹内，按原路径分层存放。")
                    .foregroundStyle(LensTheme.muted)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        RemovalIssues(issues: report.issues)
                        if !report.moved.isEmpty {
                            Text("已移到废纸篓 \(report.moved.count) 项").font(.headline)
                            ForEach(report.moved, id: \.self) { path in
                                Text(path).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("完成") { showDetails = false }.keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 570, height: 450).background(LensTheme.panel)
        }
    }
}
