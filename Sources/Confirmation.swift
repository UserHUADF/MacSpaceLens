import SwiftUI

struct RiskAcknowledgement: View {
    @Binding var accepted: Bool

    var body: some View {
        Toggle("我已了解上述风险，仍要清理", isOn: $accepted)
            .toggleStyle(.checkbox).fontWeight(.medium)
    }
}

struct ConfirmCleanup: View {
    let plan: CleanupPlan
    let cancel: () -> Void
    let confirm: (Bool) -> Void
    @State private var accepted = false

    private var title: String {
        if plan.count == 0 { return "暂无可处理的项目" }
        if plan.requiresAcknowledgement {
            return plan.rows.count == 1 ? "该项目不建议清理" : "有 \(plan.warnings.count) 项不建议清理"
        }
        return "确认移到废纸篓？"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label(title, systemImage: plan.requiresAcknowledgement ? "exclamationmark.triangle.fill" : "trash")
                    .font(.title2.bold()).foregroundStyle(plan.requiresAcknowledgement ? LensTheme.amber : LensTheme.accent)
                Spacer()
                Text(capacity(plan.bytes)).font(.title2.monospacedDigit())
            }
            if let reason = plan.blocked {
                Label(reason, systemImage: "lock.fill").foregroundStyle(LensTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let target = plan.target {
                Text(target.kind == .session ? "仅移动下面这份会话记录，保留其他勾选。" : "将移动下列整个目录及其内容，保留其他勾选。")
                    .foregroundStyle(LensTheme.muted)
            } else if plan.count > 0 {
                Text("已核对 \(plan.rows.count) 项，共 \(plan.count) 个待处理文件。点击箭头可查看完整路径。")
                    .foregroundStyle(LensTheme.muted)
            } else {
                Text("已核对 \(plan.rows.count) 项，未移动任何文件。").foregroundStyle(LensTheme.muted)
            }
            if plan.skipped > 0 {
                Label("已排除 \(plan.skipped) 个正在使用或已变化的文件。", systemImage: "info.circle")
                    .foregroundStyle(LensTheme.amber)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let target = plan.target, let row = plan.rows.first {
                        Text(row.name).font(.headline)
                        Text(target.path).font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        warning(row)
                    } else {
                        ForEach(plan.warnings + plan.rows.filter { $0.grade == .clean || $0.files.isEmpty }) { row in
                            files(row)
                            if row.grade == .review && !row.files.isEmpty {
                                warning(row)
                            } else {
                                Text(row.reason).font(.callout).foregroundStyle(LensTheme.muted)
                                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 16)
                            }
                            Divider()
                        }
                    }
                }.padding(.trailing, 10).frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(plan.count > 0
                 ? "请先保存工作并退出相关应用。确认后移入废纸篓，清空前可按原路径移回。清空后，未备份的数据可能无法恢复。"
                 : "未移动任何项目。请核对状态后重新扫描。")
                .font(.callout).foregroundStyle(LensTheme.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                if plan.requiresAcknowledgement { RiskAcknowledgement(accepted: $accepted) }
                Spacer()
                Button(plan.count == 0 ? "知道了" : "取消", action: cancel).keyboardShortcut(.cancelAction)
                if plan.count > 0 {
                    Button("确认清理", role: .destructive) { confirm(accepted) }
                        .buttonStyle(.borderedProminent).tint(.red)
                        .disabled(plan.requiresAcknowledgement && !accepted)
                }
            }.controlSize(.large)
        }.padding(24).frame(width: 610, height: plan.target == nil ? 500 : 425)
            .background(LensTheme.panel).tint(LensTheme.accent)
    }

    private func warning(_ row: Finding) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("清理可能造成的影响").fontWeight(.semibold).foregroundStyle(LensTheme.amber)
            Text(row.reason).fixedSize(horizontal: false, vertical: true)
            Text(row.action).font(.callout).foregroundStyle(LensTheme.muted).fixedSize(horizontal: false, vertical: true)
        }.lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading).padding(13)
            .background(LensTheme.amber.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
    }

    private func files(_ row: Finding) -> some View {
        DisclosureGroup {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(row.files, id: \.url) { file in
                    Text((file.url.path as NSString).abbreviatingWithTildeInPath)
                        .font(.system(size: 11, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
        } label: {
            HStack {
                Text(row.name).fontWeight(.semibold)
                if row.grade == .review && !row.files.isEmpty {
                    Text("不建议清理").font(.caption).foregroundStyle(LensTheme.amber)
                }
                Spacer()
                Text(row.files.isEmpty ? "已跳过" : "\(row.files.count) 个 · " + capacity(row.eligibleBytes))
                    .monospacedDigit().foregroundStyle(LensTheme.muted)
            }
        }.disabled(row.files.isEmpty)
    }
}

struct ResultBanner: View {
    let result: CleanupResult
    let dismiss: () -> Void

    var body: some View {
        let success = result.failed == 0 && result.moved > 0
        HStack(spacing: 12) {
            Image(systemName: success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(success ? LensTheme.accent : LensTheme.amber)
            VStack(alignment: .leading, spacing: 4) {
                Text("已移到废纸篓 \(result.moved) 项（\(capacity(result.bytes))） · 跳过 \(result.skipped) 项 · 失败 \(result.failed) 项")
                    .fontWeight(.medium)
                Text(explanation).font(.callout).foregroundStyle(LensTheme.muted)
            }
            Spacer()
            if let folder = result.recovery {
                Button("查看暂存文件") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            }
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).help("关闭清理结果")
        }.padding(.horizontal, 20).padding(.vertical, 10)
    }

    private var explanation: String {
        if result.recovery != nil { return "未能移到废纸篓，部分文件无法放回。请检查暂存文件夹，原路径已有的文件未被覆盖。" }
        if let issue = result.issue { return issue }
        if result.failed > 0 { return "未能移动的文件保留在原处。请检查权限和文件占用后重试。" }
        if result.moved == 0 { return "文件已变化或正被使用。请退出相关应用后重新扫描。" }
        return "如需恢复，可在废纸篓中找回文件。清空废纸篓后才会释放空间。"
    }
}
