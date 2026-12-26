import SwiftUI

struct ConfirmCleanup: View {
    let plan: CleanupPlan
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Image(systemName: "trash").font(.title2).foregroundStyle(LensTheme.accent)
                Text(plan.count > 0 ? "确认移到废纸篓？" : "暂无可处理的文件")
                    .font(.title2.bold())
                Spacer()
                Text(capacity(plan.bytes)).font(.title2.monospacedDigit())
            }
            if plan.count > 0 {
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
                    ForEach(plan.rows) { row in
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
                                if row.grade == .review { Text("手动勾选").font(.caption).foregroundStyle(LensTheme.amber) }
                                Spacer()
                                Text(row.files.isEmpty ? "已跳过" : "\(row.files.count) 个 · " + capacity(row.eligibleBytes))
                                    .monospacedDigit().foregroundStyle(LensTheme.muted)
                            }
                        }.disabled(row.files.isEmpty)
                        Text(row.reason).font(.callout).foregroundStyle(LensTheme.muted)
                            .fixedSize(horizontal: false, vertical: true).padding(.leading, 16)
                        Divider()
                    }
                }.padding(.trailing, 10)
            }
            Text(plan.count > 0
                 ? "请先保存工作并退出相关应用。确认后，文件将按原路径归入废纸篓里的一个文件夹。清空废纸篓后才会释放空间。"
                 : "请先保存工作并退出相关应用，再重新扫描。")
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button("确认移到废纸篓", role: .destructive, action: confirm)
                    .buttonStyle(.borderedProminent).tint(.red).disabled(plan.count == 0)
            }.controlSize(.large)
        }.padding(24).frame(width: 580, height: 486)
            .background(LensTheme.panel)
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
                Text("已移到废纸篓 \(result.moved) 个文件（\(capacity(result.bytes))） · 跳过 \(result.skipped) 个 · 失败 \(result.failed) 个")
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
        if result.failed > 0 { return "未能移动的文件保留在原处。请检查权限和文件占用后重试。" }
        if result.moved == 0 { return "文件已变化或正被使用。请退出相关应用后重新扫描。" }
        return "如需恢复，可在废纸篓中找回文件。清空废纸篓后才会释放空间。"
    }
}
