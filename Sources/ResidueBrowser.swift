import SwiftUI

struct ResidueSession {
    var scan: ResidueScan?
    var marked = Set<String>()
    var report: RemovalReport?
}

struct ResidueBrowser: View {
    @Binding var session: ResidueSession
    let lifetime: CleanupLifetime
    let catalog: CatalogModel
    @State private var revision = 0
    @State private var failed = false
    @State private var query = ""
    @State private var selected: String?
    @State private var activity: String?
    @State private var pending: RemovalPlan?
    @State private var errorText: String?
    @State private var explain = false
    @FocusState private var searching: Bool

    var body: some View {
        let groups = session.scan?.groups ?? []
        let visible = query.isEmpty ? groups : groups.filter { $0.id.localizedCaseInsensitiveContains(query) }
        return VStack(spacing: 16) {
            header(count: groups.count)
            if let report = session.report {
                RemovalBanner(report: report) { session.report = nil }
            }
            if let scan = session.scan, !groups.isEmpty {
                HStack(alignment: .top, spacing: 16) {
                    groupList(visible).frame(minWidth: 310, idealWidth: 360, maxWidth: 410)
                    if let current = visible.first(where: { $0.id == selected }) ?? visible.first {
                        ResidueInspector(group: current, marked: $session.marked) { review(only: $0) }.id(current.id)
                    } else {
                        ContentUnavailableView("没有匹配的应用标识", systemImage: "magnifyingglass")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                selectionBar(scan, visible: visible)
            } else {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LensTheme.canvas)
        .disabled(activity != nil)
        .overlay {
            if let activity {
                ZStack {
                    LensTheme.canvas.opacity(0.76)
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text(activity).fontWeight(.medium)
                    }.padding(22).background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .task(id: revision) {
            guard session.scan == nil else { return }
            let scanner = catalog.residueScanner
            let task = Task.detached(priority: .userInitiated) { try scanner.scan() }
            let result = await withTaskCancellationHandler(operation: { try? await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            session.scan = result
            failed = result == nil
        }
        .sheet(item: $pending) { plan in
            RemovalReview(plan: plan, cancel: { pending = nil }, confirm: { confirm(plan, included: $0, accepted: $1) })
        }
        .alert("未执行清理", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("知道了") { errorText = nil }
        } message: { Text(errorText ?? "") }
    }

    private func reload(report: RemovalReport? = nil) {
        query = ""
        selected = nil
        failed = false
        session = ResidueSession(report: report)
        revision += 1
    }

    private func review(only: Residue? = nil) {
        guard let scan = session.scan, pending == nil, activity == nil, !lifetime.moving, !lifetime.checking else { return }
        let choices = scan.entries.filter { entry in
            if let only { return entry.id == only.id && entry.item.stamp == only.item.stamp }
            return session.marked.contains(entry.id)
        }.sorted { $0.id < $1.id }
        guard !choices.isEmpty else { return }
        let scanner = catalog.residueScanner
        lifetime.checking = true
        activity = "正在核对关联应用和文件占用"
        Task { @MainActor in
            defer { activity = nil; lifetime.checking = false }
            do {
                pending = try await Task.detached {
                    try RemovalPlan.residues(choices, scanner: scanner, opened: FileID.opened())
                }.value
            } catch {
                errorText = "无法核对已安装应用或文件占用，未移动任何项目。请重新扫描。"
            }
        }
    }

    private func confirm(_ plan: RemovalPlan, included: Set<String>, accepted: Bool) {
        guard plan.isResidue, pending?.id == plan.id, !included.isEmpty, activity == nil, !lifetime.moving else { return }
        pending = nil
        lifetime.moving = true
        activity = "正在复核并移到废纸篓"
        Task { @MainActor in
            defer { activity = nil; lifetime.finish() }
            do {
                let report = try await Task.detached {
                    plan.execute(included: included, opened: try FileID.opened(), running: false, riskAccepted: accepted) { batch in
                        try FileManager.default.trashItem(at: batch, resultingItemURL: nil)
                    }
                }.value
                if !report.moved.isEmpty || report.recovery != nil {
                    NotificationCenter.default.post(name: Notification.Name("SpaceLensCatalogChanged"), object: nil)
                    await catalog.updateIndex(after: report, external: true)
                }
                reload(report: report)
            } catch {
                errorText = "无法复核文件占用，未移动任何项目。"
            }
        }
    }

    private func header(count: Int) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 12) {
                    Text("卸载残留").font(.system(size: 22, weight: .bold))
                    if let scan = session.scan {
                        Text("疑似 \(count) 组 · \(scan.entries.count) 项 · " + capacity(scan.entries.reduce(0) { $0 + $1.item.bytes }))
                            .font(.callout.monospacedDigit()).foregroundStyle(LensTheme.muted)
                    }
                }
                HStack(spacing: 10) {
                    Label("已排除照片和 iCloud", systemImage: "checkmark.shield").foregroundStyle(LensTheme.accent)
                    Text(count == 0 ? "仅检查本机应用和当前用户资源库" : "未找到对应应用，请确认已卸载再清理。")
                        .foregroundStyle(LensTheme.muted)
                    let skipped = session.scan?.skipped ?? 0
                    Button(skipped > 0 ? "已跳过 \(skipped) 处" : "扫描范围") { explain.toggle() }
                        .buttonStyle(.link).foregroundStyle(skipped > 0 ? LensTheme.amber : LensTheme.accent)
                        .popover(isPresented: $explain) {
                            Text("只检查本机常用应用目录、系统登记和运行中的应用，按应用标识匹配当前用户资源库。未登记的便携版或外接盘中的应用仍可能使用这些文件。\n\n不扫描照片、iCloud、个人文稿和共享容器。含排除内容、链接或无法完整读取的候选项会整体跳过。单独的偏好设置、网页存储和应用支持数据不列出。")
                                .lineSpacing(3).frame(width: 330).fixedSize(horizontal: false, vertical: true).padding()
                        }
                }.font(.callout)
            }
            Spacer()
            Button { reload() } label: { Label("重新扫描", systemImage: "arrow.clockwise") }
                .controlSize(.large).keyboardShortcut("r").disabled(session.scan == nil && !failed)
        }
    }

    @ViewBuilder private var empty: some View {
        if failed {
            ContentUnavailableView("无法核对本机应用", systemImage: "exclamationmark.shield",
                                   description: Text("为保护仍在使用的数据，已停止扫描。请检查应用目录访问权限后重试。"))
        } else if session.scan != nil {
            ContentUnavailableView("未发现可列出的卸载残留", systemImage: "checkmark.circle",
                                   description: Text("仅展示可访问且能按应用标识匹配的候选项。"))
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在比对应用与本机资源库")
                Text("只读扫描，不会移动文件").font(.callout).foregroundStyle(LensTheme.muted)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func groupList(_ groups: [ResidueGroup]) -> some View {
        let focused = groups.first { $0.id == selected }?.id ?? groups.first?.id
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel("搜索应用标识")
                TextField("搜索应用标识", text: $query).textFieldStyle(.plain).focused($searching)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清除搜索")
                }
            }.padding(.horizontal, 12).frame(height: 34)
                .background(LensTheme.canvas, in: RoundedRectangle(cornerRadius: 9)).padding(12)
            HStack {
                Text("应用标识 · \(groups.count) 组")
                Spacer()
                Label("按占用排序", systemImage: "arrow.down")
            }.font(.callout).foregroundStyle(LensTheme.muted).padding(.horizontal, 16).padding(.bottom, 10)
            Divider()
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(groups) { group in
                        let count = group.entries.filter { session.marked.contains($0.id) }.count
                        Button { selected = group.id } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Text(group.id).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 6)
                                    Text(capacity(group.bytes)).monospacedDigit().fixedSize()
                                }
                                HStack(spacing: 6) {
                                    Text("\(group.entries.count) 项")
                                    if count > 0 {
                                        Label("已选 \(count) 项", systemImage: "checkmark.circle.fill").foregroundStyle(LensTheme.accent)
                                    }
                                }.font(.callout).foregroundStyle(LensTheme.muted)
                            }
                            .padding(.horizontal, 11).frame(height: 60)
                            .background(group.id == focused ? LensTheme.accent.opacity(0.11) : .clear,
                                        in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(group.id).accessibilityAddTraits(group.id == focused ? .isSelected : [])
                    }
                }.padding(8)
            }
        }.background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func selectionBar(_ scan: ResidueScan, visible: [ResidueGroup]) -> some View {
        let selected = scan.entries.filter { session.marked.contains($0.id) }
        let hidden = selected.count - visible.flatMap(\.entries).filter { session.marked.contains($0.id) }.count
        let quick = Set(visible.flatMap(\.quickPicks))
        return HStack(spacing: 12) {
            Button(query.isEmpty ? "勾选缓存和日志" : "勾选筛选内缓存和日志") { session.marked.formUnion(quick) }
                .disabled(quick.isSubset(of: session.marked))
                .help("仅添加左侧列表中的缓存和日志，其他项目请逐项勾选")
            Button("取消勾选") { session.marked.removeAll() }.disabled(selected.isEmpty)
            if hidden > 0 {
                Text("含筛选外 \(hidden) 项").font(.callout).foregroundStyle(LensTheme.amber)
            }
            Spacer()
            Text("已勾选 \(selected.count) 项").foregroundStyle(LensTheme.muted)
            Text(capacity(selected.reduce(0) { $0 + $1.item.bytes }))
                .font(.system(size: 17, weight: .semibold, design: .rounded))
            Button { review() } label: {
                Label("批量清理", systemImage: "trash").fontWeight(.semibold).padding(.horizontal, 8).padding(.vertical, 2)
            }.controlSize(.large).buttonStyle(.borderedProminent).tint(.red)
                .disabled(selected.isEmpty).help("先核对清单，确认后移入废纸篓")
        }.padding(.horizontal, 18).frame(height: 58)
            .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct ResidueInspector: View {
    let group: ResidueGroup
    @Binding var marked: Set<String>
    let preview: (Residue) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "shippingbox").font(.system(size: 20, weight: .medium))
                        .foregroundStyle(LensTheme.accent).frame(width: 42, height: 42)
                        .background(LensTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(group.id).font(.system(size: 16, weight: .semibold)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("按标识匹配 \(group.entries.count) 项  ·  " + capacity(group.bytes))
                            .font(.callout).foregroundStyle(LensTheme.muted)
                    }
                }
                ForEach([false, true], id: \.self) { personal in
                    let matches = group.entries.filter { $0.item.role.optionalData == personal }
                    if !matches.isEmpty {
                        Label(personal ? "可能含个人数据 · 请逐项确认" : "缓存和日志",
                              systemImage: personal ? "exclamationmark.triangle" : "tray")
                            .fontWeight(.medium).foregroundStyle(personal ? LensTheme.amber : LensTheme.accent)
                            .padding(.top, 3)
                        VStack(spacing: 0) {
                            ForEach(matches) { entry in
                                itemRow(entry)
                                if entry.id != matches.last?.id { Divider() }
                            }
                        }.padding(.horizontal, 14).background(LensTheme.canvas, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LensTheme.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func itemRow(_ entry: Residue) -> some View {
        let item = entry.item
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Toggle(item.role.rawValue, isOn: Binding(get: { marked.contains(item.path) }, set: { checked in
                    if checked { marked.insert(item.path) } else { marked.remove(item.path) }
                })).toggleStyle(.checkbox).fontWeight(.medium)
                Spacer()
                Text(capacity(item.bytes)).monospacedDigit()
                Button("确认清理") { preview(entry) }
                    .help("仅核对这一个位置，不包含其他勾选")
                    .accessibilityLabel("确认清理" + item.role.rawValue + " " + item.path)
            }
            Text(item.role.residueAdvice).font(.callout).foregroundStyle(LensTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: item.path)])
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                    Text((item.path as NSString).abbreviatingWithTildeInPath).lineLimit(2).truncationMode(.middle)
                        .multilineTextAlignment(.leading)
                    Image(systemName: "arrow.up.right")
                }.font(.callout).foregroundStyle(LensTheme.accent)
            }.buttonStyle(.plain).help("在访达中显示  " + item.path)
        }.padding(.vertical, 13)
    }
}

extension RemovalRole {
    var residueAdvice: String {
        switch self {
        case .cache: return "离线资源可能不可用，再次使用时需要重新下载。"
        case .logs: return "旧报错和运行记录可能无法找回，影响故障排查。"
        case .preferences: return "自定义设置和快捷键可能丢失，重新安装也未必能恢复。"
        case .state: return "原窗口和会话可能无法继续，未保存的编辑内容可能丢失。"
        case .support: return "本地文档、项目数据库及未同步的修改可能丢失，重新安装无法保证找回。"
        case .website: return "可能退出已登录的账号，丢失网页离线数据和本地草稿。"
        default: return ""
        }
    }
}
